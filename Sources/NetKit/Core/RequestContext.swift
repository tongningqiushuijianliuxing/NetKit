import Foundation

/// Carries per-request state across the interceptor pipeline.
/// Treated as a value type but mutated within a single Task — Sendable by construction.
public struct RequestContext: Sendable {
    public let traceID: String
    public let createdAt: Date
    public private(set) var attempt: Int
    public private(set) var didRefreshToken: Bool
    public var userInfo: [String: String]

    public init(
        traceID: String = RequestContext.makeTraceID(),
        createdAt: Date = Date(),
        attempt: Int = 0,
        didRefreshToken: Bool = false,
        userInfo: [String: String] = [:]
    ) {
        self.traceID = traceID
        self.createdAt = createdAt
        self.attempt = attempt
        self.didRefreshToken = didRefreshToken
        self.userInfo = userInfo
    }

    public mutating func bumpAttempt() { attempt += 1 }
    public mutating func markRefreshed() { didRefreshToken = true }

    /// W3C-ish trace id (32 hex chars).
    public static func makeTraceID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
