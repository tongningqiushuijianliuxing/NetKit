import Foundation
import CryptoKit

/// SPKI (Subject Public Key Info) certificate pinning.
/// You configure one or more *base64-encoded SHA-256 hashes* of the SPKI of certificates you trust
/// for a given host. On TLS challenge, the leaf cert's SPKI is hashed and compared.
/// Always configure at least two pins (e.g. current + backup) so a routine cert rotation doesn't
/// brick the app.
public struct SPKIPinSet: Sendable {
    public let host: String
    /// Base64-encoded SHA-256 hashes of allowed SPKIs.
    public let pinnedSPKIHashes: Set<String>
    public let includeSubdomains: Bool

    public init(host: String, pinnedSPKIHashes: Set<String>, includeSubdomains: Bool = false) {
        self.host = host.lowercased()
        self.pinnedSPKIHashes = pinnedSPKIHashes
        self.includeSubdomains = includeSubdomains
    }

    public func matches(_ challengeHost: String) -> Bool {
        let h = challengeHost.lowercased()
        if h == host { return true }
        if includeSubdomains && h.hasSuffix("." + host) { return true }
        return false
    }
}

public final class SPKIPinningDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let pinSets: [SPKIPinSet]
    private let logger: any NetworkLogger

    public init(pinSets: [SPKIPinSet], logger: any NetworkLogger = OSNetworkLogger()) {
        self.pinSets = pinSets
        self.logger = logger
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = challenge.protectionSpace.host
        guard let pins = pinSets.first(where: { $0.matches(host) }) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard isHostTrustValid(serverTrust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let chain = certificateChain(from: serverTrust)
        for certificate in chain {
            guard let publicKey = SecCertificateCopyKey(certificate),
                  let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
                continue
            }
            let spkiHeader = Self.spkiHeader(for: publicKey)
            let hashableData = spkiHeader + publicKeyData
            let digest = SHA256.hash(data: hashableData)
            let base64 = Data(digest).base64EncodedString()
            if pins.pinnedSPKIHashes.contains(base64) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    private func isHostTrustValid(_ trust: SecTrust) -> Bool {
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    private func certificateChain(from trust: SecTrust) -> [SecCertificate] {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
    }

    /// SPKI prefix bytes required so the SHA-256 of (prefix || rawKey) matches what most servers
    /// publish (e.g. via `openssl ... -pubkey | openssl dgst -sha256 -binary | openssl base64`).
    /// We use RSA-2048 and EC P-256 prefixes; extend as needed.
    private static func spkiHeader(for key: SecKey) -> Data {
        guard let attrs = SecKeyCopyAttributes(key) as? [CFString: Any],
              let type = attrs[kSecAttrKeyType] as? String,
              let size = attrs[kSecAttrKeySizeInBits] as? Int else {
            return Data()
        }
        let rsa = kSecAttrKeyTypeRSA as String
        let ec = kSecAttrKeyTypeECSECPrimeRandom as String

        if type == rsa && size == 2048 {
            return Data([
                0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
                0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0f, 0x00,
            ])
        }
        if type == rsa && size == 4096 {
            return Data([
                0x30, 0x82, 0x02, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
                0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x02, 0x0f, 0x00,
            ])
        }
        if type == ec && size == 256 {
            return Data([
                0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02,
                0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03,
                0x42, 0x00,
            ])
        }
        return Data()
    }
}
