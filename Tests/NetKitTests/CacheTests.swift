import Testing
import Foundation
@testable import NetKit

struct CachedEndpoint: Endpoint {
    typealias Response = EchoResponse
    let method: HTTPMethod = .get
    let path: String = "/list"
    var authRequirement: AuthRequirement = .none
    var cachePolicy: CachePolicy
}

@Test func cacheServesFreshHitsWithoutCallingTransport() async throws {
    let mock = MockTransport()
    let cache = CacheLayer(storage: MemoryCacheStorage())

    let counter = HitCounter()
    await mock.register(match: { $0.url?.path == "/list" }) { _ in
        _ = await counter.next()
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: "first"))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        cache: cache,
        logger: SilentLogger()
    ))

    _ = try await client.send(CachedEndpoint(cachePolicy: .memory(ttl: 60)))
    _ = try await client.send(CachedEndpoint(cachePolicy: .memory(ttl: 60)))
    _ = try await client.send(CachedEndpoint(cachePolicy: .memory(ttl: 60)))

    let total = await counter.total
    #expect(total == 1, "expected 1 network hit, got \(total)")
}

@Test func staleWhileRevalidateReturnsStaleAndRefreshes() async throws {
    let mock = MockTransport()
    let cache = CacheLayer(storage: MemoryCacheStorage())

    let counter = HitCounter()
    await mock.register(match: { $0.url?.path == "/list" }) { _ in
        let n = await counter.next()
        let user = n == 0 ? "first" : "second"
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: user))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        interceptors: [],
        cache: cache,
        logger: SilentLogger()
    ))

    // First call populates with ttl ~ 0 so it goes stale immediately.
    let first = try await client.send(CachedEndpoint(cachePolicy: .staleWhileRevalidate(ttl: 0.01)))
    #expect(first.user == "first")
    try await Task.sleep(nanoseconds: 30_000_000)

    let second = try await client.send(CachedEndpoint(cachePolicy: .staleWhileRevalidate(ttl: 0.01)))
    #expect(second.user == "first", "stale value should be served immediately")

    // Background revalidation populates the cache; wait briefly then read again.
    try await Task.sleep(nanoseconds: 200_000_000)
    let third = try await client.send(CachedEndpoint(cachePolicy: .staleWhileRevalidate(ttl: 60)))
    #expect(third.user == "second", "revalidated value should be in the cache")

    let total = await counter.total
    #expect(total == 2, "second call should have triggered background fetch")
}

@Test func memoryCacheEvictsLeastRecentlyUsedEntry() async throws {
    let storage = TrackingCacheStorage()
    let cache = CacheLayer(storage: storage, memoryCapacity: 2)

    let makeEntry = { (tag: String) -> CachedEntry in
        CachedEntry(
            statusCode: 200,
            headers: [:],
            data: Data(tag.utf8),
            storedAt: Date(),
            ttl: 60
        )
    }

    await cache.write(makeEntry("a"), for: "a")
    await cache.write(makeEntry("b"), for: "b")
    _ = await cache.read("a") // touch "a" so "b" is LRU in RAM

    await cache.write(makeEntry("c"), for: "c") // should evict "b" from memory only

    _ = await cache.read("a")
    #expect(await storage.loadCount(for: "a") == 0, "hot key should stay in memory")
    _ = await cache.read("c")
    #expect(await storage.loadCount(for: "c") == 0, "new key should stay in memory")
    _ = await cache.read("b")
    #expect(await storage.loadCount(for: "b") == 1, "evicted key should fall through to disk once")
}

actor TrackingCacheStorage: CacheStorage {
    private var store: [String: CachedEntry] = [:]
    private var loads: [String: Int] = [:]

    func load(_ key: String) -> CachedEntry? {
        loads[key, default: 0] += 1
        return store[key]
    }

    func save(_ entry: CachedEntry, for key: String) {
        store[key] = entry
    }

    func remove(_ key: String) { store.removeValue(forKey: key) }
    func removeAll() { store.removeAll(); loads.removeAll() }
    func loadCount(for key: String) -> Int { loads[key, default: 0] }
}
