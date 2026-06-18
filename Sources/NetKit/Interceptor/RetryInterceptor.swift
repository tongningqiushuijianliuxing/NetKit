import Foundation

/// Honors `NetRequest.retryPolicy`. Does NOT handle 401 (that's `AuthInterceptor`'s job).
public struct RetryInterceptor: Interceptor {
    public init() {}

    public func retry(
        _ request: NetRequest,
        response: NetResponse?,
        error: NetError?,
        context: RequestContext
    ) async -> RetryDecision {
        guard let policy = request.retryPolicy else { return .doNotRetry }
        guard context.attempt < policy.maxAttempts - 1 else { return .doNotRetry }

        // Never retry POST/PATCH automatically unless an Idempotency-Key is set —
        // safer default for production systems.
        if !request.method.isIdempotent && request.headers["Idempotency-Key"] == nil {
            return .doNotRetry
        }
        if response?.statusCode == 401 { return .doNotRetry }

        guard policy.shouldRetry(response, error, context.attempt) else {
            return .doNotRetry
        }
        return .retry(after: policy.backoff(forAttempt: context.attempt + 1))
    }
}
