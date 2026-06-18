import Foundation

public enum NetError: Error, Sendable {
    case transport(TransportError)
    case http(HTTPError)
    case decoding(message: String, data: Data)
    case business(BusinessError)
    case cancelled(NetCancellation)
    case invalidRequest(reason: String)
    case sessionInvalidated
}

public struct TransportError: Error, Sendable {
    public let underlying: String
    public let isTimeout: Bool
    public let isConnectivity: Bool
    /// Original NSError domain when available (e.g. `NSURLErrorDomain`, `kCFErrorDomainCFNetwork`).
    public let errorDomain: String?
    /// Original NSError code when available.
    public let errorCode: Int?

    public init(
        underlying: String,
        isTimeout: Bool = false,
        isConnectivity: Bool = false,
        errorDomain: String? = nil,
        errorCode: Int? = nil
    ) {
        self.underlying = underlying
        self.isTimeout = isTimeout
        self.isConnectivity = isConnectivity
        self.errorDomain = errorDomain
        self.errorCode = errorCode
    }

    public static func from(_ error: Error) -> TransportError {
        let nsError = error as NSError
        let isTimeout = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
        let connectivityCodes: Set<Int> = [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorDataNotAllowed,
            NSURLErrorCannotConnectToHost,
            NSURLErrorCannotFindHost,
        ]
        let isConnectivity = nsError.domain == NSURLErrorDomain && connectivityCodes.contains(nsError.code)
        return TransportError(
            underlying: nsError.localizedDescription,
            isTimeout: isTimeout,
            isConnectivity: isConnectivity,
            errorDomain: nsError.domain,
            errorCode: nsError.code
        )
    }
}

public extension NetError {
    /// Stable, log-friendly description that preserves transport error domain/code when present.
    var logDescription: String {
        switch self {
        case .transport(let t):
            if let domain = t.errorDomain, let code = t.errorCode {
                return "\(t.underlying) [\(domain):\(code)]"
            }
            return t.underlying
        case .http(let h):
            return "HTTP \(h.statusCode)"
        case .decoding(let message, _):
            return "decoding: \(message)"
        case .business(let b):
            return "business(\(b.code)): \(b.message)"
        case .cancelled(let c):
            return "cancelled(\(c.reason))"
        case .invalidRequest(let reason):
            return "invalidRequest: \(reason)"
        case .sessionInvalidated:
            return "sessionInvalidated"
        }
    }
}

public struct HTTPError: Error, Sendable {
    public let statusCode: Int
    public let data: Data
    public let headers: [String: String]
    public let traceID: String?

    public init(statusCode: Int, data: Data, headers: [String: String], traceID: String? = nil) {
        self.statusCode = statusCode
        self.data = data
        self.headers = headers
        self.traceID = traceID
    }

    public var isUnauthorized: Bool { statusCode == 401 }
    public var isClientError: Bool { (400..<500).contains(statusCode) }
    public var isServerError: Bool { (500..<600).contains(statusCode) }
}

public struct BusinessError: Error, Sendable {
    public let code: Int
    public let message: String
    public let raw: Data?

    public init(code: Int, message: String, raw: Data? = nil) {
        self.code = code
        self.message = message
        self.raw = raw
    }
}

public struct NetCancellation: Error, Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        case userInitiated
        case timeout
        case parentCancelled
        case sessionInvalidated
        case appBackgrounded
    }

    public let reason: Reason
    public init(reason: Reason) { self.reason = reason }
}
