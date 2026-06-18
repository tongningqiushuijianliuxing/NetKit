import Foundation

/// Type-erasing endpoint useful when you don't want to declare a `struct` for every API.
/// Use `Request.get / .post / ...` instead of constructing this directly.
public struct AnonymousEndpoint<Response: Sendable>: Endpoint {
    public let method: HTTPMethod
    public let path: String
    public let query: [URLQueryItem]
    public let headers: [String: String]
    public let body: RequestBody
    public let timeout: TimeInterval
    public let authRequirement: AuthRequirement
    public let priority: RequestPriority
    public let dedupPolicy: DedupPolicy
    public let cachePolicy: CachePolicy
    public let retryPolicy: RetryPolicy?
    public let offlinePolicy: OfflinePolicy
    private let decoder: @Sendable (NetResponse, JSONDecoder) throws -> Response

    public init(
        method: HTTPMethod,
        path: String,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:],
        body: RequestBody = .none,
        timeout: TimeInterval = 30,
        authRequirement: AuthRequirement = .required,
        priority: RequestPriority = .normal,
        dedupPolicy: DedupPolicy? = nil,
        cachePolicy: CachePolicy = .none,
        retryPolicy: RetryPolicy? = nil,
        offlinePolicy: OfflinePolicy = .discard,
        decoder: @escaping @Sendable (NetResponse, JSONDecoder) throws -> Response
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
        self.timeout = timeout
        self.authRequirement = authRequirement
        self.priority = priority
        self.dedupPolicy = dedupPolicy ?? (method.isIdempotent ? .automatic : .disabled)
        self.cachePolicy = cachePolicy
        self.retryPolicy = retryPolicy
        self.offlinePolicy = offlinePolicy
        self.decoder = decoder
    }

    public func decode(_ response: NetResponse, decoder: JSONDecoder) throws -> Response {
        try self.decoder(response, decoder)
    }
}

/// Ergonomic builders so 80% of API calls can be written inline:
///
///     try await client.send(.get("/users/\(id)", as: User.self))
///     try await client.send(.post("/orders", json: payload, as: Order.self))
///
public enum Request {
    public static func get<R: Decodable & Sendable>(
        _ path: String,
        as: R.Type,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:],
        auth: AuthRequirement = .required,
        cache: CachePolicy = .none,
        retry: RetryPolicy? = nil
    ) -> AnonymousEndpoint<R> {
        AnonymousEndpoint(
            method: .get,
            path: path,
            query: query,
            headers: headers,
            authRequirement: auth,
            cachePolicy: cache,
            retryPolicy: retry,
            decoder: Self.decode(R.self)
        )
    }

    public static func delete<R: Decodable & Sendable>(
        _ path: String,
        as: R.Type,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:],
        auth: AuthRequirement = .required
    ) -> AnonymousEndpoint<R> {
        AnonymousEndpoint(
            method: .delete,
            path: path,
            query: query,
            headers: headers,
            authRequirement: auth,
            decoder: Self.decode(R.self)
        )
    }

    public static func post<Body: Encodable & Sendable, R: Decodable & Sendable>(
        _ path: String,
        json body: Body,
        as: R.Type,
        headers: [String: String] = [:],
        auth: AuthRequirement = .required,
        retry: RetryPolicy? = nil,
        offline: OfflinePolicy = .discard,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> AnonymousEndpoint<R> {
        let data = try encoder.encode(body)
        return AnonymousEndpoint(
            method: .post,
            path: path,
            headers: headers,
            body: .json(data),
            authRequirement: auth,
            retryPolicy: retry,
            offlinePolicy: offline,
            decoder: Self.decode(R.self)
        )
    }

    public static func put<Body: Encodable & Sendable, R: Decodable & Sendable>(
        _ path: String,
        json body: Body,
        as: R.Type,
        headers: [String: String] = [:],
        auth: AuthRequirement = .required,
        retry: RetryPolicy? = nil,
        offline: OfflinePolicy = .discard,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> AnonymousEndpoint<R> {
        let data = try encoder.encode(body)
        return AnonymousEndpoint(
            method: .put,
            path: path,
            headers: headers,
            body: .json(data),
            authRequirement: auth,
            retryPolicy: retry,
            offlinePolicy: offline,
            decoder: Self.decode(R.self)
        )
    }

    public static func patch<Body: Encodable & Sendable, R: Decodable & Sendable>(
        _ path: String,
        json body: Body,
        as: R.Type,
        headers: [String: String] = [:],
        auth: AuthRequirement = .required,
        retry: RetryPolicy? = nil,
        offline: OfflinePolicy = .discard,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> AnonymousEndpoint<R> {
        let data = try encoder.encode(body)
        return AnonymousEndpoint(
            method: .patch,
            path: path,
            headers: headers,
            body: .json(data),
            authRequirement: auth,
            retryPolicy: retry,
            offlinePolicy: offline,
            decoder: Self.decode(R.self)
        )
    }

    public static func upload<R: Decodable & Sendable>(
        _ path: String,
        multipart payload: MultipartPayload,
        as: R.Type,
        headers: [String: String] = [:],
        auth: AuthRequirement = .required
    ) -> AnonymousEndpoint<R> {
        AnonymousEndpoint(
            method: .post,
            path: path,
            headers: headers,
            body: .multipart(payload),
            authRequirement: auth,
            decoder: Self.decode(R.self)
        )
    }

    // MARK: - Envelope variants
    //
    // Use `Request.envelope.get(...)` when the backend wraps payloads under
    // a `{code, msg, data}` envelope. Plug a custom `EnvelopeType` to override
    // (e.g. backends that use `{ok, error, result}`).

    public enum envelope {
        public static func get<R: Decodable & Sendable>(
            _ path: String,
            as: R.Type,
            query: [URLQueryItem] = [],
            headers: [String: String] = [:],
            auth: AuthRequirement = .required,
            cache: CachePolicy = .none,
            retry: RetryPolicy? = nil
        ) -> AnonymousEndpoint<R> {
            AnonymousEndpoint(
                method: .get,
                path: path,
                query: query,
                headers: headers,
                authRequirement: auth,
                cachePolicy: cache,
                retryPolicy: retry,
                decoder: Request.envelopeDecoder(R.self)
            )
        }

        public static func post<Body: Encodable & Sendable, R: Decodable & Sendable>(
            _ path: String,
            json body: Body,
            as: R.Type,
            headers: [String: String] = [:],
            auth: AuthRequirement = .required,
            retry: RetryPolicy? = nil,
            offline: OfflinePolicy = .discard,
            encoder: JSONEncoder = JSONEncoder()
        ) throws -> AnonymousEndpoint<R> {
            let data = try encoder.encode(body)
            return AnonymousEndpoint(
                method: .post,
                path: path,
                headers: headers,
                body: .json(data),
                authRequirement: auth,
                retryPolicy: retry,
                offlinePolicy: offline,
                decoder: Request.envelopeDecoder(R.self)
            )
        }
    }

    static func envelopeDecoder<R: Decodable & Sendable>(
        _ type: R.Type
    ) -> @Sendable (NetResponse, JSONDecoder) throws -> R {
        { response, decoder in
            let envelope: StandardEnvelope<R>
            do {
                envelope = try decoder.decode(StandardEnvelope<R>.self, from: response.data)
            } catch {
                throw NetError.decoding(message: String(describing: error), data: response.data)
            }
            if envelope.isSuccess, let payload = envelope.payload {
                return payload
            }
            let business = envelope.businessError
                ?? BusinessError(code: -1, message: "Envelope failure with no error", raw: response.data)
            throw NetError.business(business)
        }
    }

    // MARK: - Private

    private static func decode<R: Decodable & Sendable>(
        _ type: R.Type
    ) -> @Sendable (NetResponse, JSONDecoder) throws -> R {
        { response, decoder in
            do {
                return try decoder.decode(R.self, from: response.data)
            } catch {
                throw NetError.decoding(message: String(describing: error), data: response.data)
            }
        }
    }
}
