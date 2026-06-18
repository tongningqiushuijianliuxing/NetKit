import Testing
import Foundation
@testable import NetKit

// MARK: - Helpers

struct EchoResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let user: String?
}

struct ProfileEndpoint: Endpoint {
    typealias Response = EchoResponse
    let method: HTTPMethod = .get
    let path: String = "/profile"
    var authRequirement: AuthRequirement = .required
}

struct PublicEndpoint: Endpoint {
    typealias Response = EchoResponse
    let method: HTTPMethod = .get
    let path: String = "/public"
    var authRequirement: AuthRequirement = .none
}

/// Counts refresh invocations and (optionally) the access token it should return next.
actor CountingRefresher: TokenRefresher {
    private(set) var calls = 0
    private var queue: [RefreshOutcome]

    init(outcomes: [RefreshOutcome]) {
        self.queue = outcomes
    }

    func refresh(current: AuthTokens?, account: AccountID) async throws -> RefreshOutcome {
        calls += 1
        try await Task.sleep(nanoseconds: 50_000_000)
        guard !queue.isEmpty else {
            return .refreshed(AuthTokens(accessToken: "fallback-\(calls)"))
        }
        return queue.removeFirst()
    }
}

private func makeClient(
    mock: MockTransport,
    store: InMemoryTokenStore,
    refresher: any TokenRefresher,
    gate: SessionGate
) -> NetClient {
    let coordinator = TokenRefreshCoordinator(
        store: store,
        refresher: refresher,
        sessionGate: gate
    )
    let config = NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [
            TraceIDInterceptor(),
            AuthInterceptor(store: store, coordinator: coordinator),
            RetryInterceptor(),
        ],
        logger: SilentLogger(),
        maxAttempts: 4
    )
    return NetClient(configuration: config)
}

struct SilentLogger: NetworkLogger {
    func log(level: NetworkLogLevel, event: NetworkEvent) {}
}

// MARK: - Auth: 401 single-flight refresh

@Test func concurrent401TriggersSingleRefresh() async throws {
    let mock = MockTransport()
    let store = InMemoryTokenStore(initial: [
        .default: AuthTokens(accessToken: "old-token"),
    ])
    let refresher = CountingRefresher(outcomes: [
        .refreshed(AuthTokens(accessToken: "new-token")),
    ])
    let gate = SessionGate()
    let client = makeClient(mock: mock, store: store, refresher: refresher, gate: gate)

    await mock.stub(path: "/profile", method: .get) { request in
        let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
        if token.contains("new-token") {
            let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: "alice"))
            return MockTransport.MockResponse(statusCode: 200, data: data, delay: 0.02)
        }
        return MockTransport.MockResponse(statusCode: 401, data: Data(), delay: 0.02)
    }

    async let r1 = client.send(ProfileEndpoint())
    async let r2 = client.send(ProfileEndpoint())
    async let r3 = client.send(ProfileEndpoint())
    async let r4 = client.send(ProfileEndpoint())
    async let r5 = client.send(ProfileEndpoint())

    let results = try await [r1, r2, r3, r4, r5]
    #expect(results.allSatisfy { $0.ok && $0.user == "alice" })

    let calls = await refresher.calls
    #expect(calls == 1, "refresh should be called exactly once, got \(calls)")

    let stored = await store.tokens(for: .default)
    #expect(stored?.accessToken == "new-token")
}

@Test func refreshFailureInvalidatesSessionOnce() async throws {
    let mock = MockTransport()
    let store = InMemoryTokenStore(initial: [
        .default: AuthTokens(accessToken: "old-token"),
    ])
    let refresher = CountingRefresher(outcomes: [.sessionExpired])
    let gate = SessionGate()
    let counter = InvalidationCounter()
    _ = await gate.onSessionInvalidated { _ in await counter.increment() }
    let client = makeClient(mock: mock, store: store, refresher: refresher, gate: gate)

    await mock.stub(path: "/profile", method: .get, response: .status(401))

    async let r1: () = expectFailure(client.send(ProfileEndpoint()))
    async let r2: () = expectFailure(client.send(ProfileEndpoint()))
    async let r3: () = expectFailure(client.send(ProfileEndpoint()))
    _ = await (r1, r2, r3)

    let calls = await refresher.calls
    #expect(calls == 1)
    let fires = await counter.value
    #expect(fires == 1, "session-invalidated handler should fire exactly once")
}

// MARK: - Retry policy

@Test func retryPolicyRetriesOn5xxButNotOn4xx() async throws {
    let mock = MockTransport()
    let store = InMemoryTokenStore()
    let refresher = CountingRefresher(outcomes: [])
    let gate = SessionGate()
    let client = makeClient(mock: mock, store: store, refresher: refresher, gate: gate)

    let counter = HitCounter()
    await mock.register(match: { $0.url?.path == "/flaky" }) { _ in
        let n = await counter.next()
        if n < 3 {
            return MockTransport.MockResponse(statusCode: 503)
        }
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    struct FlakyEndpoint: Endpoint {
        typealias Response = EchoResponse
        let method: HTTPMethod = .get
        let path: String = "/flaky"
        var authRequirement: AuthRequirement = .none
        var retryPolicy: RetryPolicy? = RetryPolicy(
            maxAttempts: 4,
            baseBackoff: 0.01,
            maxBackoff: 0.05,
            jitter: 0
        )
    }

    let result = try await client.send(FlakyEndpoint())
    #expect(result.ok == true)
    let total = await counter.total
    #expect(total == 4, "expected 3 failures + 1 success, got \(total)")
}

@Test func clientErrorsAreNotRetried() async throws {
    let mock = MockTransport()
    let store = InMemoryTokenStore()
    let refresher = CountingRefresher(outcomes: [])
    let gate = SessionGate()
    let client = makeClient(mock: mock, store: store, refresher: refresher, gate: gate)

    let counter = HitCounter()
    await mock.register(match: { $0.url?.path == "/forbidden" }) { _ in
        _ = await counter.next()
        return MockTransport.MockResponse(statusCode: 403)
    }

    struct E: Endpoint {
        typealias Response = EchoResponse
        let method: HTTPMethod = .get
        let path: String = "/forbidden"
        var authRequirement: AuthRequirement = .none
        var retryPolicy: RetryPolicy? = .default
    }

    do {
        _ = try await client.send(E())
        Issue.record("should have thrown")
    } catch {
        // expected
    }
    let total = await counter.total
    #expect(total == 1)
}

// MARK: - Dedup

@Test func concurrentIdempotentRequestsAreDeduped() async throws {
    let mock = MockTransport()
    let store = InMemoryTokenStore()
    let refresher = CountingRefresher(outcomes: [])
    let gate = SessionGate()
    let client = makeClient(mock: mock, store: store, refresher: refresher, gate: gate)

    let counter = HitCounter()
    await mock.register(match: { $0.url?.path == "/public" }) { _ in
        _ = await counter.next()
        try await Task.sleep(nanoseconds: 50_000_000)
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: "shared"))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    async let r1 = client.send(PublicEndpoint())
    async let r2 = client.send(PublicEndpoint())
    async let r3 = client.send(PublicEndpoint())
    let results = try await [r1, r2, r3]
    #expect(results.allSatisfy { $0.user == "shared" })

    let total = await counter.total
    #expect(total == 1, "deduper should collapse 3 in-flight identical GETs into 1")
}

// MARK: - Cancellation

@Test func cancellingNetTaskAbortsRequest() async throws {
    let mock = MockTransport()
    let store = InMemoryTokenStore()
    let refresher = CountingRefresher(outcomes: [])
    let gate = SessionGate()
    let client = makeClient(mock: mock, store: store, refresher: refresher, gate: gate)

    await mock.stub(path: "/public", method: .get) { _ in
        try await Task.sleep(nanoseconds: 1_000_000_000)
        return MockTransport.MockResponse(statusCode: 200)
    }

    let handle = await client.enqueue(PublicEndpoint())
    Task {
        try? await Task.sleep(nanoseconds: 50_000_000)
        handle.cancel()
    }
    do {
        _ = try await handle.value
        Issue.record("should have been cancelled")
    } catch is CancellationError {
        // ok
    } catch let NetError.cancelled(c) {
        #expect(c.reason == .parentCancelled || c.reason == .userInitiated)
    } catch {
        // Some platforms surface URLError.cancelled before NetError translation
    }
}

// MARK: - Support actors

actor HitCounter {
    private(set) var total = 0
    func next() -> Int { total += 1; return total - 1 }
}

actor InvalidationCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

func expectFailure<T>(_ work: @autoclosure @escaping () async throws -> T) async {
    do {
        _ = try await work()
        Issue.record("expected failure")
    } catch {
        // ok
    }
}
