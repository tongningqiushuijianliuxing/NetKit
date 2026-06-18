import Foundation

public struct NetResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let data: Data
    public let url: URL?
    public let metrics: ResponseMetrics

    public init(
        statusCode: Int,
        headers: [String: String],
        data: Data,
        url: URL?,
        metrics: ResponseMetrics = .init()
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.data = data
        self.url = url
        self.metrics = metrics
    }

    public var isSuccess: Bool { (200..<300).contains(statusCode) }

    public func header(_ name: String) -> String? {
        if let v = headers[name] { return v }
        let lower = name.lowercased()
        for (k, v) in headers where k.lowercased() == lower { return v }
        return nil
    }
}

public struct ResponseMetrics: Sendable {
    public var startedAt: Date
    public var finishedAt: Date
    public var bytesSent: Int64
    public var bytesReceived: Int64
    public var retryCount: Int
    public var fromCache: Bool
    public var fromDedup: Bool

    public init(
        startedAt: Date = Date(),
        finishedAt: Date = Date(),
        bytesSent: Int64 = 0,
        bytesReceived: Int64 = 0,
        retryCount: Int = 0,
        fromCache: Bool = false,
        fromDedup: Bool = false
    ) {
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.bytesSent = bytesSent
        self.bytesReceived = bytesReceived
        self.retryCount = retryCount
        self.fromCache = fromCache
        self.fromDedup = fromDedup
    }

    public var duration: TimeInterval { finishedAt.timeIntervalSince(startedAt) }
}
