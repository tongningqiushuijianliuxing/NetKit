import Foundation
import os

/// Aggregate counters / timers. Plug in StatsD/Datadog/OTel in production.
public protocol NetworkMetrics: Sendable {
    func record(_ event: NetworkEvent)
}

public struct NoopNetworkMetrics: NetworkMetrics {
    public init() {}
    public func record(_ event: NetworkEvent) {}
}

/// Default metrics sink backed by Apple's unified logging. Emits one structured line per
/// meaningful event so you can filter on `subsystem:NetKit category:metrics` in Console.
///
/// Pair with `LoggingInterceptor(logger:metrics:)` — metrics are recorded from the same
/// interceptor events as structured logs.
public struct OSNetworkMetrics: NetworkMetrics {
    private let logger: Logger

    public init(subsystem: String = "NetKit", category: String = "metrics") {
        self.logger = Logger(subsystem: subsystem, category: category)
    }

    public func record(_ event: NetworkEvent) {
        switch event {
        case let .requestEnd(_, status, bytes, duration, attempt):
            logger.info(
                "request_end status=\(status, privacy: .public) bytes=\(bytes, privacy: .public) duration_s=\(duration, format: .fixed(precision: 3), privacy: .public) attempt=\(attempt, privacy: .public)"
            )
        case let .requestFailed(_, error, attempt):
            logger.error(
                "request_failed error=\(error.logDescription, privacy: .public) attempt=\(attempt, privacy: .public)"
            )
        case .cacheHit:
            logger.debug("cache_hit")
        case .dedupJoined:
            logger.debug("dedup_joined")
        case let .tokenRefreshEnd(account, success):
            logger.info(
                "token_refresh account=\(account.raw, privacy: .public) success=\(success, privacy: .public)"
            )
        case .sessionInvalidated(let account):
            logger.warning("session_invalidated account=\(account.raw, privacy: .public)")
        case .cancelled(_, let reason):
            logger.debug("cancelled reason=\(String(describing: reason), privacy: .public)")
        case .requestStart, .retryScheduled, .tokenRefreshStart:
            break
        }
    }
}
