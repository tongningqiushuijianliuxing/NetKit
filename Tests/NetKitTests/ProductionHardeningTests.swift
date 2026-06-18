import Testing
import Foundation
@testable import NetKit

struct SlowEndpoint: Endpoint {
    typealias Response = EchoResponse
    let method: HTTPMethod = .get
    let path: String = "/slow"
    var authRequirement: AuthRequirement = .none
}

@Test func shutdownRejectsNewRequests() async throws {
    let mock = MockTransport()
    await mock.register(match: { _ in true }) { _ in
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        logger: SilentLogger()
    ))

    await client.shutdown()

    do {
        _ = try await client.send(SlowEndpoint())
        Issue.record("expected shutdown rejection")
    } catch let NetError.cancelled(c) {
        #expect(c.reason == .parentCancelled)
    }
    #expect(await client.hasShutdown)
}

@Test func shutdownRegistersInflightEnqueueForCancellation() async throws {
    let mock = MockTransport()
    await mock.stub(path: "/slow", method: .get) { _ in
        MockTransport.MockResponse(statusCode: 200, data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil)))
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        logger: SilentLogger()
    ))

    let handle = await client.enqueue(SlowEndpoint())
    await client.shutdown()
    handle.cancel()

    do {
        _ = try await client.send(SlowEndpoint())
        Issue.record("expected shutdown rejection")
    } catch let NetError.cancelled(c) {
        #expect(c.reason == .parentCancelled)
    }
}

@Test func refreshPersistsTokensAfterPreemptiveRefresh() async throws {
    let mock = MockTransport()
    let store = InMemoryTokenStore(initial: [
        .default: AuthTokens(accessToken: "old", expiresAt: Date().addingTimeInterval(-10)),
    ])
    let refresher = CountingRefresher(outcomes: [
        .refreshed(AuthTokens(accessToken: "new-from-refresh")),
    ])
    let gate = SessionGate()
    let coordinator = TokenRefreshCoordinator(
        store: store,
        refresher: refresher,
        sessionGate: gate
    )
    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [
            TraceIDInterceptor(),
            AuthInterceptor(store: store, coordinator: coordinator),
            RetryInterceptor(),
        ],
        logger: SilentLogger(),
        maxAttempts: 4
    ))

    await mock.register(match: { _ in true }) { _ in
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    _ = try await client.send(ProfileEndpoint())

    let saved = await store.tokens(for: .default)
    #expect(saved?.accessToken == "new-from-refresh")
}

@Test func uploadRespectsOpenCircuitBreaker() async throws {
    let mock = MockTransport()
    await mock.stub(path: "/upload", method: .post) { _ in
        MockTransport.MockResponse(statusCode: 200, data: Data("{\"ok\":true}".utf8))
    }

    let clock = MutableClock(start: Date(timeIntervalSince1970: 1_700_000_000))
    let breaker = CircuitBreaker(
        configuration: .init(failureThreshold: 1, windowDuration: 60, resetTimeout: 30),
        clock: { clock.now }
    )
    await breaker.recordFailure(host: "api.example.com")

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        circuitBreaker: breaker,
        logger: SilentLogger()
    ))

    struct UploadEndpoint: Endpoint {
        typealias Response = EchoResponse
        let method: HTTPMethod = .post
        let path: String = "/upload"
        var authRequirement: AuthRequirement = .none
    }

    let payload = MultipartPayload(parts: [.text(name: "caption", value: "hi")])
    let stream = await client.upload(UploadEndpoint(), payload: payload)

    do {
        for try await _ in stream {}
        Issue.record("expected open circuit breaker rejection")
    } catch let NetError.transport(t) {
        #expect(t.underlying.contains("circuit-open"))
    }

    #expect(await mock.callCount(forPath: "/upload") == 0)
}

@Test func transportErrorPreservesNSErrorMetadata() {
    let underlying = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: [
        NSLocalizedDescriptionKey: "host not found",
    ])
    let wrapped = TransportError.from(underlying)
    #expect(wrapped.errorDomain == NSURLErrorDomain)
    #expect(wrapped.errorCode == NSURLErrorCannotFindHost)
    #expect(NetError.transport(wrapped).logDescription.contains(NSURLErrorDomain))
}

@Test func redactorStripsMultipleSensitiveHeaders() {
    let input = #"["Authorization": "Bearer secret", "Cookie": "sid=abc", "X-Trace": "ok"]"#
    let redacted = OSNetworkLogger.defaultRedactor(input)
    #expect(!redacted.contains("Bearer secret"))
    #expect(!redacted.contains("sid=abc"))
    #expect(redacted.contains("X-Trace"))
    #expect(redacted.filter { $0 == "*" }.count >= 6)
}

@Test func backgroundManagerInvalidateIsIdempotent() throws {
    let manager = BackgroundTransferManager(
        configuration: .init(identifier: "com.netkit.test.bg.\(UUID().uuidString)")
    )
    manager.invalidate()
    manager.invalidate()
}

@Test func bodyEncodingFailureSurfacesAsInvalidRequest() throws {
    struct FailingEncodable: Encodable, Sendable {
        func encode(to encoder: Encoder) throws {
            throw NSError(domain: "TestEncode", code: 42, userInfo: [NSLocalizedDescriptionKey: "boom"])
        }
    }
    let body = _NetKitMacroSupport.jsonBody(from: FailingEncodable(), label: "CreateOrder.payload")
    guard case .encodingFailed(let label, _) = body else {
        Issue.record("expected encodingFailed")
        return
    }
    #expect(label == "CreateOrder.payload")
    let req = NetRequest(
        method: .post,
        url: URL(string: "https://api.example.com/orders")!,
        body: body
    )
    do {
        _ = try req.toURLRequest()
        Issue.record("expected invalidRequest")
    } catch let NetError.invalidRequest(reason) {
        #expect(reason.contains("CreateOrder.payload"))
    }
}

@Test func offlineFileStorageEnforcesCapacity() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("netkit-offline-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let storage = try FileOfflineQueueStorage(
        directory: dir,
        configuration: .init(maxBytes: 2_000, maxEntries: 2)
    )

    func makeEnvelope(key: String) -> OfflineEnvelope {
        OfflineEnvelope(
            maxAge: 3600,
            idempotencyKey: key,
            accountID: "default",
            method: "POST",
            url: URL(string: "https://api.example.com/orders")!,
            headers: ["Idempotency-Key": key, "Content-Type": "application/json"],
            bodyData: Data(repeating: 0xAB, count: 400),
            bodyContentType: "application/json",
            timeout: 30,
            metadata: [:]
        )
    }

    await storage.save(makeEnvelope(key: "a"))
    try await Task.sleep(nanoseconds: 5_000_000)
    await storage.save(makeEnvelope(key: "b"))
    try await Task.sleep(nanoseconds: 5_000_000)
    await storage.save(makeEnvelope(key: "c"))

    let remaining = await storage.loadAll()
    #expect(remaining.count <= 2)
    #expect(remaining.contains(where: { $0.idempotencyKey == "c" }))
}

@Test func osNetworkMetricsRecordsWithoutCrashing() {
    let metrics = OSNetworkMetrics()
    metrics.record(.requestEnd(traceID: "t", status: 200, bytes: 128, duration: 0.12, attempt: 0))
    metrics.record(.requestFailed(traceID: "t", error: .transport(TransportError(
        underlying: "timeout",
        errorDomain: NSURLErrorDomain,
        errorCode: NSURLErrorTimedOut
    )), attempt: 1))
    metrics.record(.cacheHit(traceID: "t", key: "abc"))
}
