import Foundation

public struct LoggingInterceptor: Interceptor {
    private let logger: NetworkLogger
    private let metrics: (any NetworkMetrics)?
    private let level: NetworkLogger.Level

    public init(
        logger: NetworkLogger,
        metrics: (any NetworkMetrics)? = nil,
        level: NetworkLogger.Level = .info
    ) {
        self.logger = logger
        self.metrics = metrics
        self.level = level
    }

    public func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest {
        let event = NetworkEvent.requestStart(
            traceID: context.traceID,
            method: request.method,
            url: request.url,
            headers: request.headers,
            attempt: context.attempt
        )
        logger.log(level: level, event: event)
        metrics?.record(event)
        return request
    }

    public func retry(
        _ request: NetRequest,
        response: NetResponse?,
        error: NetError?,
        context: RequestContext
    ) async -> RetryDecision {
        if let response {
            let event = NetworkEvent.requestEnd(
                traceID: context.traceID,
                status: response.statusCode,
                bytes: Int64(response.data.count),
                duration: response.metrics.duration,
                attempt: context.attempt
            )
            logger.log(level: level, event: event)
            metrics?.record(event)
        } else if let error {
            let event = NetworkEvent.requestFailed(
                traceID: context.traceID,
                error: error,
                attempt: context.attempt
            )
            logger.log(level: .error, event: event)
            metrics?.record(event)
        }
        return .doNotRetry
    }
}
