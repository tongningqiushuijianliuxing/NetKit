import Foundation
import CryptoKit

/// What we store on disk / in memory for each cached request.
public struct CachedEntry: Sendable, Codable {
    public let statusCode: Int
    public let headers: [String: String]
    public let data: Data
    public let storedAt: Date
    public let ttl: TimeInterval
    public let etag: String?
    public let lastModified: String?

    public init(
        statusCode: Int,
        headers: [String: String],
        data: Data,
        storedAt: Date,
        ttl: TimeInterval,
        etag: String? = nil,
        lastModified: String? = nil
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.data = data
        self.storedAt = storedAt
        self.ttl = ttl
        self.etag = etag
        self.lastModified = lastModified
    }

    public func isFresh(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(storedAt) < ttl
    }
}

/// Backing storage protocol — useful if you want to swap in SQLite or shared container backing.
public protocol CacheStorage: Sendable {
    func load(_ key: String) async -> CachedEntry?
    func save(_ entry: CachedEntry, for key: String) async
    func remove(_ key: String) async
    func removeAll() async
}

/// Two-tier cache (RAM + disk), built on top of any `CacheStorage`.
public actor CacheLayer {
    public let storage: any CacheStorage
    private var memory: [String: CachedEntry] = [:]
    private let memoryCapacity: Int
    /// LRU order: front = least recently used, back = most recently used.
    private var lruOrder: [String] = []

    public init(storage: any CacheStorage, memoryCapacity: Int = 64) {
        self.storage = storage
        self.memoryCapacity = memoryCapacity
    }

    public func read(_ key: String) async -> CachedEntry? {
        if let hit = memory[key] {
            touchMemory(key: key)
            return hit
        }
        if let disk = await storage.load(key) {
            insertMemory(key: key, entry: disk)
            return disk
        }
        return nil
    }

    public func write(_ entry: CachedEntry, for key: String) async {
        insertMemory(key: key, entry: entry)
        await storage.save(entry, for: key)
    }

    public func invalidate(_ key: String) async {
        memory.removeValue(forKey: key)
        lruOrder.removeAll { $0 == key }
        await storage.remove(key)
    }

    public func invalidateAll() async {
        memory.removeAll()
        lruOrder.removeAll()
        await storage.removeAll()
    }

    private func touchMemory(key: String) {
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
    }

    private func insertMemory(key: String, entry: CachedEntry) {
        if memory[key] != nil {
            touchMemory(key: key)
        } else {
            lruOrder.append(key)
            while lruOrder.count > memoryCapacity {
                let evict = lruOrder.removeFirst()
                memory.removeValue(forKey: evict)
            }
        }
        memory[key] = entry
    }

    /// Canonical key. Query parameters are sorted; auth header is intentionally not included
    /// (we treat per-account scoping separately so caches survive token rotation).
    public static func key(for request: NetRequest) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(request.method.rawValue.utf8))
        if let comps = URLComponents(url: request.url, resolvingAgainstBaseURL: false) {
            hasher.update(data: Data((comps.scheme ?? "").utf8))
            hasher.update(data: Data((comps.host ?? "").utf8))
            hasher.update(data: Data((comps.path).utf8))
            let items = (comps.queryItems ?? []).sorted { $0.name < $1.name }
            for item in items {
                hasher.update(data: Data("\(item.name)=\(item.value ?? "")".utf8))
            }
        } else {
            hasher.update(data: Data(request.url.absoluteString.utf8))
        }
        hasher.update(data: Data(request.accountID.raw.utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - File-system storage

public struct FileCacheConfiguration: Sendable {
    /// Maximum total bytes on disk. Oldest entries are evicted first when exceeded.
    public var maxBytes: Int64
    /// Maximum number of cache files. Oldest entries are evicted first when exceeded.
    public var maxEntries: Int

    public init(maxBytes: Int64 = 50 * 1024 * 1024, maxEntries: Int = 500) {
        self.maxBytes = maxBytes
        self.maxEntries = maxEntries
    }

    public static let `default` = FileCacheConfiguration()
}

public actor FileCacheStorage: CacheStorage {
    private let directory: URL
    private let configuration: FileCacheConfiguration

    public init(directory: URL? = nil, configuration: FileCacheConfiguration = .default) throws {
        let dir = directory
            ?? (try? FileManager.default.url(
                for: .cachesDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ).appendingPathComponent("NetKit", isDirectory: true))
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("NetKit-Cache")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directory = dir
        self.configuration = configuration
    }

    public func load(_ key: String) async -> CachedEntry? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedEntry.self, from: data)
    }

    public func save(_ entry: CachedEntry, for key: String) async {
        let url = fileURL(for: key)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: url, options: [.atomic])
        await enforceCapacity(keeping: key)
    }

    public func remove(_ key: String) async {
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    public func removeAll() async {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in entries {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Private

    private func fileURL(for key: String) -> URL {
        directory.appendingPathComponent(key)
    }

    private struct IndexedFile {
        let key: String
        let url: URL
        let modifiedAt: Date
        let byteCount: Int64
    }

    private func indexedFiles() -> [IndexedFile] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return [] }

        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return IndexedFile(
                key: url.lastPathComponent,
                url: url,
                modifiedAt: values?.contentModificationDate ?? .distantPast,
                byteCount: Int64(values?.fileSize ?? 0)
            )
        }
    }

    private func enforceCapacity(keeping preservedKey: String) async {
        var files = indexedFiles().sorted { $0.modifiedAt < $1.modifiedAt }
        var totalBytes = files.reduce(Int64(0)) { $0 + $1.byteCount }

        while files.count > configuration.maxEntries
                || totalBytes > configuration.maxBytes {
            guard let victim = files.first(where: { $0.key != preservedKey }) ?? files.first else {
                break
            }
            try? FileManager.default.removeItem(at: victim.url)
            totalBytes -= victim.byteCount
            files.removeAll { $0.key == victim.key }
        }
    }
}

// MARK: - In-memory storage (for tests)

public actor MemoryCacheStorage: CacheStorage {
    private var store: [String: CachedEntry] = [:]
    public init() {}
    public func load(_ key: String) -> CachedEntry? { store[key] }
    public func save(_ entry: CachedEntry, for key: String) { store[key] = entry }
    public func remove(_ key: String) { store.removeValue(forKey: key) }
    public func removeAll() { store.removeAll() }
}
