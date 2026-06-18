import Foundation

/// Two-phase interceptor:
///   - `adapt`  runs before the request is sent (inject headers, sign, attach token).
///   - `retry`  runs after a response/error is observed (decide refresh/backoff/replay).
///
/// Both phases are non-recursive: the engine drives the loop, so interceptors stay simple.
public protocol Interceptor: Sendable {
    func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest

    func retry(
        _ request: NetRequest,
        response: NetResponse?,
        error: NetError?,
        context: RequestContext
    ) async -> RetryDecision
}

public extension Interceptor {
    func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest { request }

    func retry(
        _ request: NetRequest,
        response: NetResponse?,
        error: NetError?,
        context: RequestContext
    ) async -> RetryDecision { .doNotRetry }
}

public enum RetryDecision: Sendable {
    case doNotRetry
    case retry(after: TimeInterval = 0)
    case retryWithRequest(NetRequest, after: TimeInterval = 0)
}
