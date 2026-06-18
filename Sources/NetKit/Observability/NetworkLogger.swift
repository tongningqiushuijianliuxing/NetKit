import Foundation
import os

public enum NetworkLogLevel: Int, Sendable, Comparable {
    case debug = 0, info, warning, error
    public static func < (lhs: NetworkLogLevel, rhs: NetworkLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public protocol NetworkLogger: Sendable {
    func log(level: NetworkLogLevel, event: NetworkEvent)
}

public extension NetworkLogger {
    typealias Level = NetworkLogLevel
}

/// Default logger backed by Apple's unified logging.
public struct OSNetworkLogger: NetworkLogger {
    private let logger: Logger
    private let redactor: @Sendable (String) -> String

    public init(
        subsystem: String = "NetKit",
        category: String = "network",
        redactor: @escaping @Sendable (String) -> String = OSNetworkLogger.defaultRedactor
    ) {
        self.logger = Logger(subsystem: subsystem, category: category)
        self.redactor = redactor
    }

    public func log(level: NetworkLogLevel, event: NetworkEvent) {
        let line = format(event)
        switch level {
        case .debug:   logger.debug("\(line, privacy: .public)")
        case .info:    logger.info("\(line, privacy: .public)")
        case .warning: logger.warning("\(line, privacy: .public)")
        case .error:   logger.error("\(line, privacy: .public)")
        }
    }

    private func format(_ event: NetworkEvent) -> String {
        switch event {
        case let .requestStart(trace, method, url, headers, attempt):
            return "▶︎ [\(trace)] \(method.rawValue) \(url.absoluteString) attempt=\(attempt) headers=\(redactor(headers.description))"
        case let .requestEnd(trace, status, bytes, duration, attempt):
            return "◀︎ [\(trace)] status=\(status) bytes=\(bytes) dur=\(String(format: "%.3f", duration))s attempt=\(attempt)"
        case let .requestFailed(trace, error, attempt):
            return "✗ [\(trace)] error=\(error.logDescription) attempt=\(attempt)"
        case let .retryScheduled(trace, after, attempt):
            return "↻ [\(trace)] retry in \(String(format: "%.3f", after))s next-attempt=\(attempt + 1)"
        case .tokenRefreshStart(let account):
            return "🔑 refresh start account=\(account.raw)"
        case let .tokenRefreshEnd(account, success):
            return "🔑 refresh end account=\(account.raw) success=\(success)"
        case .sessionInvalidated(let account):
            return "⚠️ session invalidated account=\(account.raw)"
        case let .dedupJoined(trace, key):
            return "= [\(trace)] dedup joined key=\(key.prefix(12))…"
        case let .cacheHit(trace, key):
            return "↺ [\(trace)] cache hit key=\(key.prefix(12))…"
        case let .cancelled(trace, reason):
            return "⊘ [\(trace)] cancelled reason=\(reason)"
        }
    }

    public static let defaultRedactor: @Sendable (String) -> String = { input in
        let patterns = ["Authorization", "Cookie", "Set-Cookie", "access_token", "refresh_token"]
        var out = input
        for pattern in patterns {
            let needles = ["\"\(pattern)\":", "\(pattern):"]
            for needle in needles {
                var searchStart = out.startIndex
                while searchStart < out.endIndex,
                      let range = out.range(
                        of: needle,
                        options: [.caseInsensitive],
                        range: searchStart..<out.endIndex
                      ) {
                    let valueStart = range.upperBound
                    let valueEnd: String.Index
                    if let comma = out[valueStart...].range(of: #", "#) {
                        valueEnd = comma.lowerBound
                    } else if let comma = out[valueStart...].range(of: ", ") {
                        valueEnd = comma.lowerBound
                    } else if let close = out[valueStart...].range(of: "]") {
                        valueEnd = close.lowerBound
                    } else {
                        valueEnd = out.endIndex
                    }
                    out.replaceSubrange(valueStart..<valueEnd, with: " ***REDACTED***")
                    searchStart = out.index(valueStart, offsetBy: " ***REDACTED***".count, limitedBy: out.endIndex) ?? out.endIndex
                }
            }
        }
        return out
    }
}
