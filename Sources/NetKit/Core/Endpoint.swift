import Foundation

/// Declarative description of an API call. Business code conforms to this rather
/// than building NetRequest by hand.
public protocol Endpoint: Sendable {
    associatedtype Response: Sendable

    var method: HTTPMethod { get }
    var path: String { get }
    var query: [URLQueryItem] { get }
    var headers: [String: String] { get }
    var body: RequestBody { get }
    var timeout: TimeInterval { get }
    var authRequirement: AuthRequirement { get }
    var priority: RequestPriority { get }
    var dedupPolicy: DedupPolicy { get }
    var cachePolicy: CachePolicy { get }
    var retryPolicy: RetryPolicy? { get }
    var offlinePolicy: OfflinePolicy { get }

    /// Hook for decoding business envelopes (e.g. `{code, msg, data}`).
    func decode(_ response: NetResponse, decoder: JSONDecoder) throws -> Response
}

public extension Endpoint {
    var query: [URLQueryItem] { [] }
    var headers: [String: String] { [:] }
    var body: RequestBody { .none }
    var timeout: TimeInterval { 30 }
    var authRequirement: AuthRequirement { .required }
    var priority: RequestPriority { .normal }
    var dedupPolicy: DedupPolicy { method.isIdempotent ? .automatic : .disabled }
    var cachePolicy: CachePolicy { .none }
    var retryPolicy: RetryPolicy? { nil }
    var offlinePolicy: OfflinePolicy { .discard }
}

/// Default JSON decoding for Codable responses.
public extension Endpoint where Response: Decodable {
    func decode(_ response: NetResponse, decoder: JSONDecoder) throws -> Response {
        do {
            return try decoder.decode(Response.self, from: response.data)
        } catch {
            throw NetError.decoding(message: String(describing: error), data: response.data)
        }
    }
}

/// Endpoints whose Response is `Void` (e.g. DELETE 204).
public extension Endpoint where Response == Void {
    func decode(_ response: NetResponse, decoder: JSONDecoder) throws -> Void { () }
}
