import Foundation

/// Account scope: enables multi-account token management.
public struct AccountID: Sendable, Hashable {
    public let raw: String
    public init(_ raw: String) { self.raw = raw }
    public static let `default` = AccountID("default")
}

public enum RequestPriority: Int, Sendable, Comparable {
    case low = 0
    case normal = 1
    case high = 2

    public static func < (lhs: RequestPriority, rhs: RequestPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum AuthRequirement: Sendable, Equatable {
    case none
    case required
    case optional
}

public enum DedupPolicy: Sendable, Equatable {
    case automatic
    case disabled
    case custom(key: String)
}

public enum CachePolicy: Sendable, Equatable {
    case none
    case memory(ttl: TimeInterval)
    case disk(ttl: TimeInterval)
    case staleWhileRevalidate(ttl: TimeInterval)
}

/// What to do when the request fails because the device is offline / unreachable.
public enum OfflinePolicy: Sendable, Equatable {
    case discard
    /// Persist the request and replay it when connectivity returns. Requires an
    /// `Idempotency-Key` header so the server can safely de-duplicate on replay.
    case enqueue(maxAge: TimeInterval)
}

public enum RequestBody: Sendable {
    case none
    case data(Data, contentType: String)
    case json(Data)
    case formURLEncoded([(String, String)])
    case multipart(MultipartPayload)
    /// JSON encoding failed at the call site (e.g. `@Body` macro). Surfaces as `NetError.invalidRequest`
    /// when the request is materialized — never crashes the process.
    case encodingFailed(label: String, message: String)

    public var contentType: String? {
        switch self {
        case .none: return nil
        case .data(_, let ct): return ct
        case .json: return "application/json; charset=utf-8"
        case .formURLEncoded: return "application/x-www-form-urlencoded; charset=utf-8"
        case .multipart(let payload): return "multipart/form-data; boundary=\(payload.boundary)"
        case .encodingFailed: return nil
        }
    }
}

/// Internal/immutable request model. Interceptors can return a *modified copy*.
public struct NetRequest: Sendable {
    public var id: UUID
    public var method: HTTPMethod
    public var url: URL
    public var headers: [String: String]
    public var body: RequestBody
    public var timeout: TimeInterval
    public var priority: RequestPriority
    public var authRequirement: AuthRequirement
    public var accountID: AccountID
    public var dedupPolicy: DedupPolicy
    public var cachePolicy: CachePolicy
    public var retryPolicy: RetryPolicy?
    public var offlinePolicy: OfflinePolicy
    public var metadata: [String: String]

    public init(
        id: UUID = UUID(),
        method: HTTPMethod,
        url: URL,
        headers: [String: String] = [:],
        body: RequestBody = .none,
        timeout: TimeInterval = 30,
        priority: RequestPriority = .normal,
        authRequirement: AuthRequirement = .required,
        accountID: AccountID = .default,
        dedupPolicy: DedupPolicy = .automatic,
        cachePolicy: CachePolicy = .none,
        retryPolicy: RetryPolicy? = nil,
        offlinePolicy: OfflinePolicy = .discard,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
        self.priority = priority
        self.authRequirement = authRequirement
        self.accountID = accountID
        self.dedupPolicy = dedupPolicy
        self.cachePolicy = cachePolicy
        self.retryPolicy = retryPolicy
        self.offlinePolicy = offlinePolicy
        self.metadata = metadata
    }

    public func setHeader(_ name: String, _ value: String) -> NetRequest {
        var copy = self
        copy.headers[name] = value
        return copy
    }

    public func setAuthorization(_ token: String, scheme: String = "Bearer") -> NetRequest {
        setHeader("Authorization", "\(scheme) \(token)")
    }

    /// Materialize to URLRequest. Multipart needs to be handled by transport
    /// (so it can stream from disk); other bodies are inlined here.
    public func toURLRequest() throws -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method.rawValue
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let ct = body.contentType, req.value(forHTTPHeaderField: "Content-Type") == nil {
            req.setValue(ct, forHTTPHeaderField: "Content-Type")
        }
        switch body {
        case .none:
            break
        case .data(let data, _), .json(let data):
            req.httpBody = data
        case .formURLEncoded(let pairs):
            req.httpBody = Self.encodeForm(pairs)
        case .multipart(let payload):
            req.httpBody = try payload.assembleBody()
        case .encodingFailed(let label, let message):
            throw NetError.invalidRequest(reason: "Body encoding failed for \(label): \(message)")
        }
        return req
    }

    private static func encodeForm(_ pairs: [(String, String)]) -> Data {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))
        let encoded = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}
