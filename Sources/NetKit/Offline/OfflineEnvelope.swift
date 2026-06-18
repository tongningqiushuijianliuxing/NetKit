import Foundation

/// A persisted, serializable copy of a request, plus the metadata required to safely replay it.
/// We don't persist `RequestBody.multipart` — uploads carry temp file URLs that don't survive
/// process restarts. Callers should ensure multipart endpoints don't opt into offline queueing.
public struct OfflineEnvelope: Codable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let maxAge: TimeInterval
    public let idempotencyKey: String
    public let accountID: String
    public let method: String
    public let url: URL
    public let headers: [String: String]
    public let bodyData: Data?
    public let bodyContentType: String?
    public let timeout: TimeInterval
    public let metadata: [String: String]

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        maxAge: TimeInterval,
        idempotencyKey: String,
        accountID: String,
        method: String,
        url: URL,
        headers: [String: String],
        bodyData: Data?,
        bodyContentType: String?,
        timeout: TimeInterval,
        metadata: [String: String]
    ) {
        self.id = id
        self.createdAt = createdAt
        self.maxAge = maxAge
        self.idempotencyKey = idempotencyKey
        self.accountID = accountID
        self.method = method
        self.url = url
        self.headers = headers
        self.bodyData = bodyData
        self.bodyContentType = bodyContentType
        self.timeout = timeout
        self.metadata = metadata
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(createdAt) > maxAge
    }

    /// Convert back to a NetRequest suitable for replay through the standard pipeline.
    /// Auth/Retry/Logging interceptors still run.
    public func toRequest() -> NetRequest? {
        guard let method = HTTPMethod(rawValue: method) else { return nil }
        let body: RequestBody
        if let bodyData {
            body = .data(bodyData, contentType: bodyContentType ?? "application/octet-stream")
        } else {
            body = .none
        }
        return NetRequest(
            id: id,
            method: method,
            url: url,
            headers: headers,
            body: body,
            timeout: timeout,
            priority: .high,
            authRequirement: .required,
            accountID: AccountID(accountID),
            dedupPolicy: .disabled,
            cachePolicy: .none,
            retryPolicy: nil,
            offlinePolicy: .discard,
            metadata: metadata
        )
    }

    /// Build an envelope from a live request. Returns nil if the body isn't persistable
    /// (e.g. multipart streams).
    public static func from(_ request: NetRequest, maxAge: TimeInterval) -> OfflineEnvelope? {
        guard let key = request.headers["Idempotency-Key"], !key.isEmpty else { return nil }
        let bodyData: Data?
        let bodyContentType: String?
        switch request.body {
        case .none:
            bodyData = nil
            bodyContentType = nil
        case .data(let d, let ct):
            bodyData = d
            bodyContentType = ct
        case .json(let d):
            bodyData = d
            bodyContentType = "application/json; charset=utf-8"
        case .formURLEncoded(let pairs):
            let allowed = CharacterSet.urlQueryAllowed
            let encoded = pairs.map { k, v in
                let k = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
                let v = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
                return "\(k)=\(v)"
            }.joined(separator: "&")
            bodyData = Data(encoded.utf8)
            bodyContentType = "application/x-www-form-urlencoded; charset=utf-8"
        case .multipart, .encodingFailed:
            return nil
        }
        return OfflineEnvelope(
            maxAge: maxAge,
            idempotencyKey: key,
            accountID: request.accountID.raw,
            method: request.method.rawValue,
            url: request.url,
            headers: request.headers,
            bodyData: bodyData,
            bodyContentType: bodyContentType,
            timeout: request.timeout,
            metadata: request.metadata
        )
    }
}
