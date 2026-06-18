import Foundation

/// Stamps a stable `Idempotency-Key` header on every non-idempotent request that doesn't already
/// carry one. The key survives retries / refresh / offline replay (it lives in `RequestContext`
/// for the duration of the request id), so the server can safely deduplicate.
///
/// Without this header `RetryInterceptor` refuses to retry POST/PATCH, and the offline queue
/// refuses to persist them.
public struct IdempotencyKeyInterceptor: Interceptor {
    public typealias KeyGenerator = @Sendable (NetRequest) -> String

    public let headerName: String
    public let generate: KeyGenerator

    public init(
        headerName: String = "Idempotency-Key",
        generator: @escaping KeyGenerator = IdempotencyKeyInterceptor.defaultGenerator
    ) {
        self.headerName = headerName
        self.generate = generator
    }

    public func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest {
        guard !request.method.isIdempotent else { return request }
        if request.headers[headerName] != nil { return request }
        return request.setHeader(headerName, generate(request))
    }

    /// Default: request id as UUID. Stable across retries (same `NetRequest.id`).
    public static let defaultGenerator: KeyGenerator = { request in
        request.id.uuidString
    }
}
