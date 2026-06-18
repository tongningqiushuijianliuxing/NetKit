import Testing
import Foundation
@testable import NetKit

struct CreateOrderEndpoint: Endpoint {
    typealias Response = EchoResponse
    let method: HTTPMethod = .post
    let path: String = "/orders"
    var headers: [String: String]
    var body: RequestBody
    var authRequirement: AuthRequirement = .none
    var offlinePolicy: OfflinePolicy
}

@Test func offlineConnectivityErrorEnqueuesEnvelope() async throws {
    let mock = MockTransport()
    await mock.register(match: { $0.url?.path == "/orders" }) { _ in
        throw NetError.transport(TransportError(
            underlying: "offline",
            isTimeout: false,
            isConnectivity: true
        ))
    }

    let storage = MemoryOfflineQueueStorage()
    let queue = OfflineQueue(storage: storage)
    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        offlineQueue: queue,
        logger: SilentLogger()
    ))

    let body = try JSONEncoder().encode(["sku": "abc"])
    let endpoint = CreateOrderEndpoint(
        headers: ["Idempotency-Key": "order-123"],
        body: .json(body),
        offlinePolicy: .enqueue(maxAge: 60)
    )

    do {
        _ = try await client.send(endpoint)
        Issue.record("expected connectivity failure")
    } catch let NetError.transport(t) {
        #expect(t.isConnectivity)
    }

    let pending = await queue.pending()
    #expect(pending.count == 1)
    #expect(pending.first?.idempotencyKey == "order-123")
    #expect(pending.first?.method == "POST")
}

@Test func offlineEnqueueUsesIdempotencyKeyFromInterceptor() async throws {
    let mock = MockTransport()
    await mock.register(match: { $0.url?.path == "/orders" }) { _ in
        throw NetError.transport(TransportError(
            underlying: "offline",
            isTimeout: false,
            isConnectivity: true
        ))
    }

    let storage = MemoryOfflineQueueStorage()
    let queue = OfflineQueue(storage: storage)
    let client = NetClient.build(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        offlineQueue: queue,
        logger: SilentLogger()
    ) {
        IdempotencyKeyInterceptor()
    }

    let body = try JSONEncoder().encode(["sku": "abc"])
    let endpoint = CreateOrderEndpoint(
        headers: [:],
        body: .json(body),
        offlinePolicy: .enqueue(maxAge: 60)
    )

    do {
        _ = try await client.send(endpoint)
        Issue.record("expected connectivity failure")
    } catch let NetError.transport(t) {
        #expect(t.isConnectivity)
    }

    let pending = await queue.pending()
    #expect(pending.count == 1, "POST with IdempotencyKeyInterceptor should be enqueued offline")
    #expect((pending.first?.idempotencyKey ?? "").isEmpty == false)
}

@Test func offlineReplayDrainsQueueOnSuccess() async throws {
    let mock = MockTransport()
    let storage = MemoryOfflineQueueStorage()
    let queue = OfflineQueue(storage: storage)

    let envelope = OfflineEnvelope(
        maxAge: 60,
        idempotencyKey: "k",
        accountID: "default",
        method: "POST",
        url: URL(string: "https://api.example.com/orders")!,
        headers: ["Idempotency-Key": "k", "Content-Type": "application/json"],
        bodyData: Data("{\"x\":1}".utf8),
        bodyContentType: "application/json",
        timeout: 30,
        metadata: [:]
    )
    await queue.enqueue(envelope)

    let receivedKeys = ReceivedKeys()
    await mock.register(match: { $0.url?.path == "/orders" }) { req in
        if let key = req.value(forHTTPHeaderField: "Idempotency-Key") {
            await receivedKeys.add(key)
        }
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        offlineQueue: queue,
        logger: SilentLogger()
    ))

    await client.replayOfflineQueue()

    let remaining = await queue.pending()
    #expect(remaining.isEmpty, "queue should be empty after successful replay")
    let keys = await receivedKeys.snapshot()
    #expect(keys == ["k"])
}

@Test func offlineReplayKeeps429ForLater() async throws {
    let storage = MemoryOfflineQueueStorage()
    let queue = OfflineQueue(storage: storage)

    let envelope = OfflineEnvelope(
        maxAge: 60,
        idempotencyKey: "k",
        accountID: "default",
        method: "POST",
        url: URL(string: "https://api.example.com/orders")!,
        headers: ["Idempotency-Key": "k"],
        bodyData: nil,
        bodyContentType: nil,
        timeout: 30,
        metadata: [:]
    )
    await queue.enqueue(envelope)

    let mock = MockTransport()
    await mock.register(match: { _ in true }) { _ in
        MockTransport.MockResponse(statusCode: 429)
    }
    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        offlineQueue: queue,
        logger: SilentLogger()
    ))

    await client.replayOfflineQueue()

    let remaining = await queue.pending()
    #expect(remaining.count == 1, "429 should leave envelope in queue for next replay")
}

@Test func offlineReplayContinuesAfterTransientFailure() async throws {
    let storage = MemoryOfflineQueueStorage()
    let queue = OfflineQueue(storage: storage, replayPolicy: .continueOnTransientFailure)

    let rateLimited = OfflineEnvelope(
        maxAge: 60,
        idempotencyKey: "rate-limited",
        accountID: "default",
        method: "POST",
        url: URL(string: "https://api.example.com/a")!,
        headers: ["Idempotency-Key": "rate-limited"],
        bodyData: nil,
        bodyContentType: nil,
        timeout: 30,
        metadata: [:]
    )
    let ok = OfflineEnvelope(
        maxAge: 60,
        idempotencyKey: "ok",
        accountID: "default",
        method: "POST",
        url: URL(string: "https://api.example.com/b")!,
        headers: ["Idempotency-Key": "ok"],
        bodyData: nil,
        bodyContentType: nil,
        timeout: 30,
        metadata: [:]
    )
    await queue.enqueue(rateLimited)
    await queue.enqueue(ok)

    let mock = MockTransport()
    await mock.register(match: { $0.url?.path == "/a" }) { _ in
        MockTransport.MockResponse(statusCode: 429)
    }
    await mock.register(match: { $0.url?.path == "/b" }) { _ in
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        offlineQueue: queue,
        logger: SilentLogger()
    ))

    await client.replayOfflineQueue()

    let remaining = await queue.pending()
    #expect(remaining.count == 1)
    #expect(remaining.first?.idempotencyKey == "rate-limited")
}

actor ReceivedKeys {
    private(set) var keys: [String] = []
    func add(_ k: String) { keys.append(k) }
    func snapshot() -> [String] { keys }
}
