import Foundation

public struct AuthTokens: Sendable, Equatable, Codable {
    public let accessToken: String
    public let refreshToken: String?
    public let scheme: String
    public let expiresAt: Date?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        scheme: String = "Bearer",
        expiresAt: Date? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.scheme = scheme
        self.expiresAt = expiresAt
    }

    public func isExpired(now: Date = Date(), skew: TimeInterval = 60) -> Bool {
        guard let expiresAt else { return false }
        return now.addingTimeInterval(skew) >= expiresAt
    }
}

public enum RefreshOutcome: Sendable {
    case refreshed(AuthTokens)
    case sessionExpired
}
