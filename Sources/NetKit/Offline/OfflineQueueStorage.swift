import Foundation

public protocol OfflineQueueStorage: Sendable {
    func loadAll() async -> [OfflineEnvelope]
    func save(_ envelope: OfflineEnvelope) async
    func remove(id: UUID) async
    func removeAll() async
}

public struct FileOfflineQueueConfiguration: Sendable {
    /// Maximum total bytes on disk. Oldest envelopes are evicted first when exceeded.
    public var maxBytes: Int64
    /// Maximum number of persisted envelopes.
    public var maxEntries: Int

    public init(maxBytes: Int64 = 10 * 1024 * 1024, maxEntries: Int = 200) {
        self.maxBytes = maxBytes
        self.maxEntries = maxEntries
    }

    public static let `default` = FileOfflineQueueConfiguration()
}

/// One file per envelope; resilient against partial writes (atomic) and corrupted entries
/// (failed decodes are dropped on load).
public actor FileOfflineQueueStorage: OfflineQueueStorage {
    private let directory: URL
    private let configuration: FileOfflineQueueConfiguration

    public init(directory: URL? = nil, configuration: FileOfflineQueueConfiguration = .default) throws {
        let dir = directory
            ?? (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ).appendingPathComponent("NetKit/OfflineQueue", isDirectory: true))
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("NetKit-OfflineQueue")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directory = dir
        self.configuration = configuration
    }

    public func loadAll() async -> [OfflineEnvelope] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return [] }
        let decoder = JSONDecoder()
        var result: [OfflineEnvelope] = []
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let envelope = try? decoder.decode(OfflineEnvelope.self, from: data) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            result.append(envelope)
        }
        return result.sorted { $0.createdAt < $1.createdAt }
    }

    public func save(_ envelope: OfflineEnvelope) async {
        let url = fileURL(for: envelope.id)
        if let data = try? JSONEncoder().encode(envelope) {
            try? data.write(to: url, options: [.atomic])
        }
        await enforceCapacity(keeping: envelope.id)
    }

    public func remove(id: UUID) async {
        try? FileManager.default.removeItem(at: fileURL(for: id))
    }

    public func removeAll() async {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Private

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private struct IndexedFile {
        let id: UUID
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
            let idString = url.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: idString) else { return nil }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return IndexedFile(
                id: id,
                url: url,
                modifiedAt: values?.contentModificationDate ?? .distantPast,
                byteCount: Int64(values?.fileSize ?? 0)
            )
        }
    }

    private func enforceCapacity(keeping preservedID: UUID) async {
        var files = indexedFiles().sorted { $0.modifiedAt < $1.modifiedAt }
        var totalBytes = files.reduce(Int64(0)) { $0 + $1.byteCount }

        while files.count > configuration.maxEntries || totalBytes > configuration.maxBytes {
            guard let victim = files.first(where: { $0.id != preservedID }) ?? files.first else {
                break
            }
            try? FileManager.default.removeItem(at: victim.url)
            totalBytes -= victim.byteCount
            files.removeAll { $0.id == victim.id }
        }
    }
}

public actor MemoryOfflineQueueStorage: OfflineQueueStorage {
    private var store: [UUID: OfflineEnvelope] = [:]
    public init() {}
    public func loadAll() -> [OfflineEnvelope] {
        store.values.sorted { $0.createdAt < $1.createdAt }
    }
    public func save(_ envelope: OfflineEnvelope) { store[envelope.id] = envelope }
    public func remove(id: UUID) { store.removeValue(forKey: id) }
    public func removeAll() { store.removeAll() }
}
