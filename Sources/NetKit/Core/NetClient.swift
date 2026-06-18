import Foundation

public struct NetClientConfiguration: Sendable {
    public var baseURL: URL?
    public var transport: any NetworkTransport
    public var interceptors: [any Interceptor]
    public var deduper: RequestDeduper
    public var scheduler: RequestScheduler
    public var cache: CacheLayer?
    public var offlineQueue: OfflineQueue?
    public var circuitBreaker: CircuitBreaker?
    public var jsonDecoder: @Sendable () -> JSONDecoder
    public var logger: any NetworkLogger
    public var metrics: any NetworkMetrics
    public var maxAttempts: Int

    public init(
        baseURL: URL? = nil,
        transport: any NetworkTransport,
        interceptors: [any Interceptor] = [],
        deduper: RequestDeduper = RequestDeduper(),
        scheduler: RequestScheduler = RequestScheduler(),
        cache: CacheLayer? = nil,
        offlineQueue: OfflineQueue? = nil,
        circuitBreaker: CircuitBreaker? = nil,
        jsonDecoder: @Sendable @escaping () -> JSONDecoder = { JSONDecoder() },
        logger: any NetworkLogger = OSNetworkLogger(),
        metrics: any NetworkMetrics = NoopNetworkMetrics(),
        maxAttempts: Int = 6
    ) {
        self.baseURL = baseURL
        self.transport = transport
        self.interceptors = interceptors
        self.deduper = deduper
        self.scheduler = scheduler
        self.cache = cache
        self.offlineQueue = offlineQueue
        self.circuitBreaker = circuitBreaker
        self.jsonDecoder = jsonDecoder
        self.logger = logger
        self.metrics = metrics
        self.maxAttempts = maxAttempts
    }
}

/// A user-facing handle to a running request. Cancellation propagates structured-concurrency-style.
public struct NetTask<Value: Sendable>: Sendable {
    public let id: UUID
    private let task: Task<Value, Error>

    public init(id: UUID, task: Task<Value, Error>) {
        self.id = id
        self.task = task
    }

    public var value: Value {
        get async throws { try await task.value }
    }

    public func cancel() { task.cancel() }
}

public actor NetClient {
    private let config: NetClientConfiguration
    private var isShutdown = false
    private var inflightTasks: [UUID: () -> Void] = [:]

    public init(configuration: NetClientConfiguration) {
        self.config = configuration
    }

    /// Whether `shutdown()` has been called. New requests are rejected with `.cancelled`.
    public var hasShutdown: Bool { isShutdown }

    // MARK: - Public API

    /// Fire-and-await: throws on failure, returns decoded `E.Response` on success.
    public func send<E: Endpoint>(_ endpoint: E) async throws -> E.Response {
        try ensureActive()
        let request = try buildRequest(from: endpoint)
        let response = try await execute(request)
        return try endpoint.decode(response, decoder: config.jsonDecoder())
    }

    /// Returns a cancellable task. Useful for views/lists that need to abort on disappear.
    public func enqueue<E: Endpoint>(_ endpoint: E) -> NetTask<E.Response> {
        let id = UUID()
        let task = Task { [self] in
            try await self.ensureActive()
            let request = try buildRequest(from: endpoint, id: id)
            let response = try await execute(request)
            return try endpoint.decode(response, decoder: config.jsonDecoder())
        }
        inflightTasks[id] = { task.cancel() }
        Task { [self] in
            _ = try? await task.value
            await unregisterTask(id: id)
        }
        return NetTask(id: id, task: task)
    }

    /// Cancels all `enqueue`d tasks and rejects subsequent `send` / `enqueue` / `raw` calls.
    /// In-flight `send` operations observe cancellation at the next pipeline checkpoint.
    public func shutdown() async {
        isShutdown = true
        for (_, cancel) in inflightTasks {
            cancel()
        }
        inflightTasks.removeAll()
    }

    /// Wires a `NetworkMonitor` to this client: starts monitoring and replays the offline
    /// queue whenever connectivity is restored. Returns a background task the host app should
    /// keep alive (e.g. store in `AppDelegate` / `SceneDelegate`).
    @discardableResult
    public func bindNetworkMonitor(
        _ monitor: NetworkMonitor,
        replayOnReconnect: Bool = true
    ) -> Task<Void, Never> {
        monitor.start()
        return Task { [self] in
            for await status in monitor.events() {
                guard replayOnReconnect else { continue }
                if status != .offline && status != .unknown {
                    await self.replayOfflineQueue()
                }
            }
        }
    }

    /// Raw send for callers that need full response (status, headers, bytes).
    public func raw(_ request: NetRequest) async throws -> NetResponse {
        try ensureActive()
        return try await execute(request)
    }

    /// Streaming upload. The body is written to a temp file (so large attachments don't
    /// blow up memory), then sent via `UploadingTransport`. Caller iterates the stream
    /// for progress; the terminal `.completed` event carries the decoded `NetResponse`.
    ///
    /// Auth/Retry/Logging interceptors still run via `adapt`, but auto-retry/refresh on
    /// upload is intentionally limited: upload streams are single-shot, so 401 here will
    /// be reported as an error and the caller decides whether to retry.
    public func upload<E: Endpoint>(
        _ endpoint: E,
        payload: MultipartPayload
    ) -> AsyncThrowingStream<UploadEvent, Error> where E.Response: Decodable {
        AsyncThrowingStream<UploadEvent, Error> { continuation in
            let task = Task { [self] in
                do {
                    let request = try buildRequest(from: endpoint).setHeader(
                        "Content-Type",
                        "multipart/form-data; boundary=\(payload.boundary)"
                    )
                    var context = RequestContext()
                    let adapted = try await runAdapt(request, context: context)
                    context.bumpAttempt()

                    let tempFile = try MultipartBodyBuilder.writeToTemporaryFile(payload)
                    defer { try? FileManager.default.removeItem(at: tempFile) }

                    guard let uploadingTransport = config.transport as? any UploadingTransport else {
                        throw NetError.invalidRequest(reason: "Transport does not support streaming uploads")
                    }
                    let urlRequest = try adapted.toURLRequest()
                    let host = adapted.url.host ?? "_unknown"
                    try await reserveCircuitBreaker(host: host)
                    try await config.scheduler.acquire(host: host, priority: adapted.priority)

                    let reporter = UploadProgressReporter()
                    let forwarder = Task {
                        for try await event in reporter.stream {
                            if case .progress = event { continuation.yield(event) }
                        }
                    }

                    let start = Date()
                    let result: (Data, HTTPURLResponse)
                    do {
                        result = try await uploadingTransport.upload(
                            urlRequest,
                            from: tempFile,
                            progress: reporter
                        )
                    } catch {
                        await config.scheduler.release(host: host)
                        await recordCircuitBreakerTransportFailure(host: host, error: error)
                        reporter.fail(with: error)
                        forwarder.cancel()
                        throw error
                    }
                    await config.scheduler.release(host: host)
                    await recordCircuitBreakerHTTPOutcome(host: host, statusCode: result.1.statusCode)

                    var headers: [String: String] = [:]
                    for (k, v) in result.1.allHeaderFields {
                        if let key = k as? String, let value = v as? String { headers[key] = value }
                    }
                    let response = NetResponse(
                        statusCode: result.1.statusCode,
                        headers: headers,
                        data: result.0,
                        url: result.1.url,
                        metrics: ResponseMetrics(
                            startedAt: start,
                            finishedAt: Date(),
                            bytesSent: 0,
                            bytesReceived: Int64(result.0.count),
                            retryCount: context.attempt,
                            fromCache: false,
                            fromDedup: false
                        )
                    )
                    reporter.finish(with: response)
                    forwarder.cancel()

                    if !(200..<300).contains(response.statusCode) {
                        throw NetError.http(HTTPError(
                            statusCode: response.statusCode,
                            data: response.data,
                            headers: response.headers
                        ))
                    }
                    continuation.yield(.completed(response))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: NetError.cancelled(.init(reason: .userInitiated)))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Pipeline

    private func execute(_ request: NetRequest) async throws -> NetResponse {
        try ensureActive()
        if let cached = try await readCacheIfApplicable(request) {
            return cached
        }
        do {
            if let key = await config.deduper.key(for: request) {
                let result = try await config.deduper.join(key: key) { [self] in
                    try await runOnce(request)
                }
                if result.joined {
                    config.logger.log(level: .debug, event: .dedupJoined(traceID: request.id.uuidString, key: key))
                }
                await writeCacheIfApplicable(request, response: result.response)
                return result.response
            }
            let response = try await runOnce(request)
            await writeCacheIfApplicable(request, response: response)
            return response
        } catch let netError as NetError {
            // Interceptors (e.g. IdempotencyKeyInterceptor) run inside runOnce; the raw request
            // does not carry their mutations. Re-run adapt so offline persistence sees the same
            // headers the transport would have used.
            let adapted = await adaptedRequestForOffline(from: request)
            try await maybeEnqueueOffline(request: adapted, error: netError)
            throw netError
        }
    }

    private func ensureActive() throws {
        if isShutdown {
            throw NetError.cancelled(.init(reason: .parentCancelled))
        }
    }

    private func unregisterTask(id: UUID) {
        inflightTasks.removeValue(forKey: id)
    }

    private func adaptedRequestForOffline(from request: NetRequest) async -> NetRequest {
        (try? await runAdapt(request, context: RequestContext())) ?? request
    }

    private func maybeEnqueueOffline(request: NetRequest, error: NetError) async throws {
        guard case .enqueue(let maxAge) = request.offlinePolicy,
              let queue = config.offlineQueue,
              shouldEnqueue(for: error) else { return }
        guard let envelope = OfflineEnvelope.from(request, maxAge: maxAge) else { return }
        await queue.enqueue(envelope)
    }

    private func shouldEnqueue(for error: NetError) -> Bool {
        if case .transport(let t) = error {
            return t.isConnectivity || t.isTimeout
        }
        return false
    }

    /// Replay any persisted offline requests through the standard pipeline.
    /// Call this when connectivity returns (e.g. from `NetworkMonitor.events()`).
    public func replayOfflineQueue() async {
        guard let queue = config.offlineQueue else { return }
        await queue.replay { [self] envelope in
            guard let request = envelope.toRequest() else { return .permanentlyFailed }
            do {
                let response = try await runOnce(request)
                let status = response.statusCode
                if (200..<300).contains(status) {
                    return .succeeded
                }
                // 408 (timeout), 429 (rate limit) and 5xx are transient — keep envelope.
                if status == 408 || status == 429 || (500..<600).contains(status) {
                    return .retryLater
                }
                // Other 4xx (including 401 the AuthInterceptor couldn't repair) means
                // replaying again won't help.
                if (400..<500).contains(status) {
                    return .permanentlyFailed
                }
                return .retryLater
            } catch let NetError.transport(t) where t.isConnectivity || t.isTimeout {
                return .retryLater
            } catch {
                return .permanentlyFailed
            }
        }
    }

    // MARK: - Cache helpers

    private func readCacheIfApplicable(_ request: NetRequest) async throws -> NetResponse? {
        guard let cache = config.cache, request.method == .get else { return nil }
        switch request.cachePolicy {
        case .none:
            return nil
        case .memory, .disk, .staleWhileRevalidate:
            let key = CacheLayer.key(for: request)
            guard let entry = await cache.read(key) else { return nil }
            let fresh = entry.isFresh()
            switch request.cachePolicy {
            case .staleWhileRevalidate:
                config.logger.log(level: .debug, event: .cacheHit(traceID: request.id.uuidString, key: key))
                if !fresh {
                    Task { [self] in
                        _ = try? await runAndCache(request)
                    }
                }
                return makeResponse(from: entry, request: request)
            case .memory, .disk:
                guard fresh else { return nil }
                config.logger.log(level: .debug, event: .cacheHit(traceID: request.id.uuidString, key: key))
                return makeResponse(from: entry, request: request)
            case .none:
                return nil
            }
        }
    }

    private func writeCacheIfApplicable(_ request: NetRequest, response: NetResponse) async {
        guard let cache = config.cache,
              request.method == .get,
              (200..<300).contains(response.statusCode) else { return }
        let ttl: TimeInterval
        switch request.cachePolicy {
        case .none:
            return
        case .memory(let t), .disk(let t), .staleWhileRevalidate(let t):
            ttl = t
        }
        let entry = CachedEntry(
            statusCode: response.statusCode,
            headers: response.headers,
            data: response.data,
            storedAt: Date(),
            ttl: ttl,
            etag: response.header("ETag"),
            lastModified: response.header("Last-Modified")
        )
        await cache.write(entry, for: CacheLayer.key(for: request))
    }

    private func runAndCache(_ request: NetRequest) async throws -> NetResponse {
        let response = try await runOnce(request)
        await writeCacheIfApplicable(request, response: response)
        return response
    }

    private static func shouldOpenBreaker(for error: Error) -> Bool {
        if let netError = error as? NetError {
            switch netError {
            case .transport(let t):
                return t.isConnectivity || t.isTimeout
            default:
                return false
            }
        }
        return false
    }

    private func makeResponse(from entry: CachedEntry, request: NetRequest) -> NetResponse {
        let metrics = ResponseMetrics(
            startedAt: entry.storedAt,
            finishedAt: Date(),
            bytesSent: 0,
            bytesReceived: Int64(entry.data.count),
            retryCount: 0,
            fromCache: true,
            fromDedup: false
        )
        return NetResponse(
            statusCode: entry.statusCode,
            headers: entry.headers,
            data: entry.data,
            url: request.url,
            metrics: metrics
        )
    }

    private func runOnce(_ request: NetRequest) async throws -> NetResponse {
        var context = RequestContext()
        var current = request
        var lastError: NetError?
        var lastResponse: NetResponse?

        for _ in 0..<config.maxAttempts {
            try Task.checkCancellation()
            if isShutdown {
                throw NetError.cancelled(.init(reason: .parentCancelled))
            }

            do {
                let adapted = try await runAdapt(current, context: context)
                let response = try await sendOnce(adapted, context: context)
                lastResponse = response
                lastError = nil

                let decision = await runRetry(
                    request: adapted,
                    response: response,
                    error: nil,
                    context: context
                )
                switch decision {
                case .doNotRetry:
                    return response
                case .retry(let delay):
                    try await sleep(delay, traceID: context.traceID, nextAttempt: context.attempt + 1)
                    context.bumpAttempt()
                    current = adapted
                case .retryWithRequest(let next, let delay):
                    try await sleep(delay, traceID: context.traceID, nextAttempt: context.attempt + 1)
                    context.bumpAttempt()
                    if response.statusCode == 401 { context.markRefreshed() }
                    current = next
                }
            } catch let netError as NetError {
                lastError = netError
                lastResponse = nil

                if case .cancelled = netError { throw netError }
                if case .sessionInvalidated = netError { throw netError }

                let decision = await runRetry(
                    request: current,
                    response: nil,
                    error: netError,
                    context: context
                )
                switch decision {
                case .doNotRetry:
                    throw netError
                case .retry(let delay):
                    try await sleep(delay, traceID: context.traceID, nextAttempt: context.attempt + 1)
                    context.bumpAttempt()
                case .retryWithRequest(let next, let delay):
                    try await sleep(delay, traceID: context.traceID, nextAttempt: context.attempt + 1)
                    context.bumpAttempt()
                    current = next
                }
            } catch is CancellationError {
                throw NetError.cancelled(.init(reason: .parentCancelled))
            } catch {
                throw NetError.transport(TransportError.from(error))
            }
        }

        if let lastResponse { return lastResponse }
        throw lastError ?? NetError.transport(TransportError(underlying: "Exceeded max attempts"))
    }

    private func runAdapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest {
        var current = request
        for interceptor in config.interceptors {
            current = try await interceptor.adapt(current, context: context)
        }
        return current
    }

    private func runRetry(
        request: NetRequest,
        response: NetResponse?,
        error: NetError?,
        context: RequestContext
    ) async -> RetryDecision {
        // Iterate in reverse so outer interceptors (closer to caller) see decisions last.
        for interceptor in config.interceptors.reversed() {
            let decision = await interceptor.retry(
                request,
                response: response,
                error: error,
                context: context
            )
            if case .doNotRetry = decision { continue }
            return decision
        }
        return .doNotRetry
    }

    private func sendOnce(_ request: NetRequest, context: RequestContext) async throws -> NetResponse {
        let urlRequest = try request.toURLRequest()
        let host = request.url.host ?? "_unknown"

        try await reserveCircuitBreaker(host: host)

        try await config.scheduler.acquire(host: host, priority: request.priority)
        let start = Date()
        let result: (Data, HTTPURLResponse)
        do {
            result = try await config.transport.execute(urlRequest)
        } catch {
            await config.scheduler.release(host: host)
            await recordCircuitBreakerTransportFailure(host: host, error: error)
            throw error
        }
        await config.scheduler.release(host: host)
        let (data, http) = result

        await recordCircuitBreakerHTTPOutcome(host: host, statusCode: http.statusCode)
        let finish = Date()

        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let key = k as? String, let value = v as? String {
                headers[key] = value
            }
        }
        let metrics = ResponseMetrics(
            startedAt: start,
            finishedAt: finish,
            bytesSent: Int64(urlRequest.httpBody?.count ?? 0),
            bytesReceived: Int64(data.count),
            retryCount: context.attempt,
            fromCache: false,
            fromDedup: false
        )
        return NetResponse(
            statusCode: http.statusCode,
            headers: headers,
            data: data,
            url: http.url,
            metrics: metrics
        )
    }

    private func reserveCircuitBreaker(host: String) async throws {
        if let breaker = config.circuitBreaker,
           let rejection = await breaker.checkAndReserve(host: host) {
            throw rejection
        }
    }

    private func recordCircuitBreakerHTTPOutcome(host: String, statusCode: Int) async {
        guard let breaker = config.circuitBreaker else { return }
        if (500..<600).contains(statusCode) || statusCode == 408 {
            await breaker.recordFailure(host: host)
        } else {
            await breaker.recordSuccess(host: host)
        }
    }

    private func recordCircuitBreakerTransportFailure(host: String, error: Error) async {
        guard let breaker = config.circuitBreaker, Self.shouldOpenBreaker(for: error) else { return }
        await breaker.recordFailure(host: host)
    }

    private func sleep(_ duration: TimeInterval, traceID: String, nextAttempt: Int) async throws {
        guard duration > 0 else { return }
        config.logger.log(
            level: .debug,
            event: .retryScheduled(traceID: traceID, after: duration, attempt: nextAttempt - 1)
        )
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
    }

    private func buildRequest<E: Endpoint>(from endpoint: E, id: UUID = UUID()) throws -> NetRequest {
        let url = try resolveURL(path: endpoint.path, query: endpoint.query)
        var headers = endpoint.headers
        if case .multipart(let payload) = endpoint.body, headers["Content-Type"] == nil {
            headers["Content-Type"] = "multipart/form-data; boundary=\(payload.boundary)"
        }
        return NetRequest(
            id: id,
            method: endpoint.method,
            url: url,
            headers: headers,
            body: endpoint.body,
            timeout: endpoint.timeout,
            priority: endpoint.priority,
            authRequirement: endpoint.authRequirement,
            accountID: .default,
            dedupPolicy: endpoint.dedupPolicy,
            cachePolicy: endpoint.cachePolicy,
            retryPolicy: endpoint.retryPolicy,
            offlinePolicy: endpoint.offlinePolicy
        )
    }

    private func resolveURL(path: String, query: [URLQueryItem]) throws -> URL {
        let url: URL
        if let base = config.baseURL {
            url = base.appendingPathComponent(path)
        } else if let direct = URL(string: path) {
            url = direct
        } else {
            throw NetError.invalidRequest(reason: "Invalid path: \(path)")
        }
        guard !query.isEmpty else { return url }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw NetError.invalidRequest(reason: "Cannot resolve components for \(url)")
        }
        let existing = comps.queryItems ?? []
        comps.queryItems = existing + query
        guard let composed = comps.url else {
            throw NetError.invalidRequest(reason: "Cannot encode query for \(url)")
        }
        return composed
    }
}
