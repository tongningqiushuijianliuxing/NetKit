import Foundation

/// Injects a W3C-style trace header so the request can be correlated end-to-end.
public struct TraceIDInterceptor: Interceptor {
    private let headerName: String

    public init(headerName: String = "traceparent") {
        self.headerName = headerName
    }

    public func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest {
        guard request.headers[headerName] == nil else { return request }
        let spanID = String(context.traceID.prefix(16))
        let value = "00-\(context.traceID)-\(spanID)-01"
        return request.setHeader(headerName, value)
    }
}
