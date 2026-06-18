import Foundation
import CryptoKit

/// Adds HMAC-SHA256 request signing in the `adapt` phase.
///
/// Canonical string:
///     METHOD\n
///     PATH\n
///     SORTED_QUERY\n
///     SHA256(body)\n
///     TIMESTAMP\n
///     NONCE
///
/// Headers written by this interceptor:
/// - `X-Timestamp`: seconds since epoch
/// - `X-Nonce`: 32 hex chars
/// - `X-Signature`: lowercase hex HMAC-SHA256(secret, canonical)
/// - `X-Key-ID`: key identifier, for server-side key rotation
///
/// Server-side: reject requests where |now − timestamp| > 5 min, or where nonce was seen
/// within that window (anti-replay).
public struct SignInterceptor: Interceptor {
    public struct Configuration: Sendable {
        public var keyID: String
        public var secret: Data
        public var timestampHeader: String
        public var nonceHeader: String
        public var signatureHeader: String
        public var keyIDHeader: String
        public var clock: @Sendable () -> Date

        public init(
            keyID: String,
            secret: Data,
            timestampHeader: String = "X-Timestamp",
            nonceHeader: String = "X-Nonce",
            signatureHeader: String = "X-Signature",
            keyIDHeader: String = "X-Key-ID",
            clock: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.keyID = keyID
            self.secret = secret
            self.timestampHeader = timestampHeader
            self.nonceHeader = nonceHeader
            self.signatureHeader = signatureHeader
            self.keyIDHeader = keyIDHeader
            self.clock = clock
        }
    }

    public let configuration: Configuration

    public init(_ configuration: Configuration) {
        self.configuration = configuration
    }

    public func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest {
        let timestamp = String(Int(configuration.clock().timeIntervalSince1970))
        let nonce = Self.nonce()
        let bodyHash = Self.sha256Hex(of: bodyData(for: request))

        let canonical = [
            request.method.rawValue,
            request.url.path,
            sortedQuery(from: request.url),
            bodyHash,
            timestamp,
            nonce,
        ].joined(separator: "\n")

        let signature = Self.hmacHex(
            key: configuration.secret,
            data: Data(canonical.utf8)
        )

        return request
            .setHeader(configuration.timestampHeader, timestamp)
            .setHeader(configuration.nonceHeader, nonce)
            .setHeader(configuration.signatureHeader, signature)
            .setHeader(configuration.keyIDHeader, configuration.keyID)
    }

    // MARK: - Private helpers

    private func bodyData(for request: NetRequest) -> Data {
        switch request.body {
        case .none: return Data()
        case .data(let d, _), .json(let d): return d
        case .formURLEncoded(let pairs):
            let sorted = pairs.sorted { $0.0 < $1.0 }
            let encoded = sorted.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
            return Data(encoded.utf8)
        case .multipart, .encodingFailed:
            // We don't sign the body of streaming uploads; the server should validate via headers.
            return Data()
        }
    }

    private func sortedQuery(from url: URL) -> String {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else { return "" }
        return items
            .sorted { $0.name < $1.name }
            .map { "\($0.name)=\($0.value ?? "")" }
            .joined(separator: "&")
    }

    static func nonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hmacHex(key: Data, data: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return mac.map { String(format: "%02x", $0) }.joined()
    }
}
