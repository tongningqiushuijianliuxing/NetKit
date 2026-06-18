import Foundation

public enum NetworkEvent: Sendable {
    case requestStart(traceID: String, method: HTTPMethod, url: URL, headers: [String: String], attempt: Int)
    case requestEnd(traceID: String, status: Int, bytes: Int64, duration: TimeInterval, attempt: Int)
    case requestFailed(traceID: String, error: NetError, attempt: Int)
    case retryScheduled(traceID: String, after: TimeInterval, attempt: Int)
    case tokenRefreshStart(account: AccountID)
    case tokenRefreshEnd(account: AccountID, success: Bool)
    case sessionInvalidated(account: AccountID)
    case dedupJoined(traceID: String, key: String)
    case cacheHit(traceID: String, key: String)
    case cancelled(traceID: String, reason: NetCancellation.Reason)
}
