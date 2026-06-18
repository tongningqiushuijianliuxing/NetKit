import Foundation
import CryptoKit

/// Coalesces concurrent identical requests into a single in-flight Task.
/// Only applies to requests with `DedupPolicy.automatic` or `.custom`.
public actor RequestDeduper {
    private var inflight: [String: Task<NetResponse, Error>] = [:]

    public init() {}

    public func key(for request: NetRequest) -> String? {
        switch request.dedupPolicy {
        case .disabled:
            return nil
        case .custom(let k):
            return k
        case .automatic:
            guard request.method.isIdempotent else { return nil }
            return Self.canonicalKey(for: request)
        }
    }

    public struct JoinResult: Sendable {
        public let response: NetResponse
        public let joined: Bool
    }

    /// If a task for `key` is in flight, await it; otherwise run `work` and broadcast.
    public func join(
        key: String,
        work: @Sendable @escaping () async throws -> NetResponse
    ) async throws -> JoinResult {
        if let existing = inflight[key] {
            let response = try await existing.value
            return JoinResult(response: Self.flagDedup(response), joined: true)
        }
        let task = Task<NetResponse, Error> { try await work() }
        inflight[key] = task
        defer { inflight[key] = nil }
        let response = try await task.value
        return JoinResult(response: response, joined: false)
    }

    private static func flagDedup(_ response: NetResponse) -> NetResponse {
        var metrics = response.metrics
        metrics.fromDedup = true
        return NetResponse(
            statusCode: response.statusCode,
            headers: response.headers,
            data: response.data,
            url: response.url,
            metrics: metrics
        )
    }

    private static func canonicalKey(for request: NetRequest) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(request.method.rawValue.utf8))
        hasher.update(data: Data(request.url.absoluteString.utf8))
        hasher.update(data: Data(request.accountID.raw.utf8))
        switch request.body {
        case .none:
            break
        case .data(let d, _), .json(let d):
            hasher.update(data: d)
        case .formURLEncoded(let pairs):
            let sorted = pairs.sorted { $0.0 < $1.0 }
            for (k, v) in sorted {
                hasher.update(data: Data("\(k)=\(v)".utf8))
            }
        case .multipart, .encodingFailed:
            // Multipart bodies are streamed; encoding failures are not safe to coalesce.
            return "no-dedup-\(request.id.uuidString)"
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
