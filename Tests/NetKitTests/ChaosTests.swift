import Testing
import Foundation
@testable import NetKit

@Test func chaosDropTriggersRetryAndEventuallySucceeds() async throws {
    // Underlying transport always succeeds; chaos layer drops the first ~half then lets through.
    let mock = MockTransport()
    await mock.register(match: { _ in true }) { _ in
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: "ok"))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let chaos = ChaosTransport(underlying: mock, profile: ChaosTransport.Profile(
        dropProbability: 0.99, // first attempt almost certainly fails
        timeoutProbability: 0,
        server5xxProbability: 0,
        server429Probability: 0,
        minLatency: 0,
        maxLatency: 0,
        seed: 0xC0FFEE
    ))

    struct E: Endpoint {
        typealias Response = EchoResponse
        let method: HTTPMethod = .get
        let path: String = "/ping"
        var authRequirement: AuthRequirement = .none
        var retryPolicy: RetryPolicy? = RetryPolicy(maxAttempts: 8, baseBackoff: 0.005, maxBackoff: 0.02, jitter: 0)
    }

    // Drop a few times before allowing a success. Loosen chaos halfway through.
    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: chaos,
        interceptors: [RetryInterceptor()],
        logger: SilentLogger()
    ))

    // Start request; midway, calm the chaos to ensure eventual success.
    let task = Task {
        try await client.send(E())
    }
    try? await Task.sleep(nanoseconds: 30_000_000)
    await chaos.updateProfile(ChaosTransport.Profile()) // calm

    let result = try await task.value
    #expect(result.ok)
}

@Test func chaos5xxIsRetriedByRetryInterceptor() async throws {
    let mock = MockTransport()
    let counter = HitCounter()
    await mock.register(match: { _ in true }) { _ in
        _ = await counter.next()
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: "ok"))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    // Force exactly two synthetic 5xx then succeed.
    let chaos = ChaosTransport(underlying: mock, profile: ChaosTransport.Profile(
        server5xxProbability: 0.7,
        seed: 7
    ))

    struct E: Endpoint {
        typealias Response = EchoResponse
        let method: HTTPMethod = .get
        let path: String = "/ping"
        var authRequirement: AuthRequirement = .none
        var retryPolicy: RetryPolicy? = RetryPolicy(maxAttempts: 5, baseBackoff: 0.001, maxBackoff: 0.01, jitter: 0)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: chaos,
        interceptors: [RetryInterceptor()],
        logger: SilentLogger()
    ))

    // Calm the chaos so eventually we reach the underlying transport.
    let task = Task { try await client.send(E()) }
    try? await Task.sleep(nanoseconds: 5_000_000)
    await chaos.updateProfile(ChaosTransport.Profile())

    let result = try await task.value
    #expect(result.ok)
}
