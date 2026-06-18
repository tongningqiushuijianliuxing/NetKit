import Foundation

/// Per-request retry rule. Owned by `NetRequest`; applied by `RetryInterceptor`.
public struct RetryPolicy: Sendable {
    public typealias ShouldRetry = @Sendable (NetResponse?, NetError?, _ attempt: Int) -> Bool

    public var maxAttempts: Int
    public var baseBackoff: TimeInterval
    public var maxBackoff: TimeInterval
    public var jitter: Double
    public var shouldRetry: ShouldRetry

    public init(
        maxAttempts: Int = 3,
        baseBackoff: TimeInterval = 0.3,
        maxBackoff: TimeInterval = 8.0,
        jitter: Double = 0.2,
        shouldRetry: @escaping ShouldRetry = RetryPolicy.defaultShouldRetry
    ) {
        self.maxAttempts = maxAttempts
        self.baseBackoff = baseBackoff
        self.maxBackoff = maxBackoff
        self.jitter = jitter
        self.shouldRetry = shouldRetry
    }

    public func backoff(forAttempt attempt: Int) -> TimeInterval {
        let exp = min(maxBackoff, baseBackoff * pow(2.0, Double(max(0, attempt - 1))))
        let jitterRange = exp * jitter
        let delta = Double.random(in: -jitterRange...jitterRange)
        return max(0, exp + delta)
    }

    /// Retry transient failures only. 401 is *not* handled here — AuthInterceptor owns it.
    public static let defaultShouldRetry: ShouldRetry = { response, error, _ in
        if let response {
            if response.statusCode == 408 || response.statusCode == 429 { return true }
            if (500..<600).contains(response.statusCode) && response.statusCode != 501 { return true }
            return false
        }
        if case .transport(let t) = error {
            return t.isTimeout || t.isConnectivity
        }
        return false
    }

    public static let `default` = RetryPolicy()
    public static let none = RetryPolicy(maxAttempts: 1, shouldRetry: { _, _, _ in false })
}
