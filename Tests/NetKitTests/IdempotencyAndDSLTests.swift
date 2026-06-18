import Testing
import Foundation
@testable import NetKit

@Test func idempotencyKeyAddedToPOSTOnly() async throws {
    let mock = MockTransport()
    let captured = HeaderRecorder()

    await mock.register(match: { _ in true }) { req in
        let key = req.value(forHTTPHeaderField: "Idempotency-Key")
        let method = req.httpMethod ?? ""
        await captured.record(method: method, key: key)
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient.build(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ) {
        IdempotencyKeyInterceptor()
        RetryInterceptor()
    }

    _ = try await client.send(Request.get("/items", as: EchoResponse.self, auth: .none))
    _ = try await client.send(
        try Request.post("/items", json: ["x": 1], as: EchoResponse.self, auth: .none)
    )

    let snapshot = await captured.snapshot
    let get = snapshot.first { $0.method == "GET" }
    let post = snapshot.first { $0.method == "POST" }
    #expect(get?.key == nil, "GET should not be stamped")
    #expect((post?.key ?? "").count > 0, "POST should carry an Idempotency-Key")
}

@Test func idempotencyKeyEnablesAutomaticRetryOfPOST() async throws {
    let mock = MockTransport()
    let counter = HitCounter()
    await mock.register(match: { _ in true }) { _ in
        let n = await counter.next()
        if n < 1 {
            return MockTransport.MockResponse(statusCode: 503)
        }
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient.build(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ) {
        IdempotencyKeyInterceptor()
        RetryInterceptor()
    }

    struct CreateItem: Endpoint {
        typealias Response = EchoResponse
        let method: HTTPMethod = .post
        let path: String = "/items"
        var authRequirement: AuthRequirement = .none
        var retryPolicy: RetryPolicy? = RetryPolicy(maxAttempts: 3, baseBackoff: 0.001, maxBackoff: 0.01, jitter: 0)
    }

    let result = try await client.send(CreateItem())
    #expect(result.ok)
    let total = await counter.total
    #expect(total == 2, "POST should retry once thanks to Idempotency-Key, got \(total) hits")
}

@Test func builderConditionallyIncludesInterceptors() async throws {
    let mock = MockTransport()
    let captured = HeaderRecorder()
    await mock.register(match: { _ in true }) { req in
        await captured.record(method: req.httpMethod ?? "", key: req.value(forHTTPHeaderField: "X-Test"))
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let enableExtra = true
    let client = NetClient.build(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ) {
        TraceIDInterceptor()
        if enableExtra {
            HeaderStamper(name: "X-Test", value: "yes")
        }
    }

    _ = try await client.send(Request.get("/items", as: EchoResponse.self, auth: .none))
    let snapshot = await captured.snapshot
    #expect(snapshot.first?.key == "yes")
}

// Helper interceptor used by the DSL test.
private struct HeaderStamper: Interceptor {
    let name: String
    let value: String
    func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest {
        request.setHeader(name, value)
    }
}

actor HeaderRecorder {
    struct Entry: Sendable { let method: String; let key: String? }
    private(set) var snapshot: [Entry] = []
    func record(method: String, key: String?) {
        snapshot.append(Entry(method: method, key: key))
    }
}
