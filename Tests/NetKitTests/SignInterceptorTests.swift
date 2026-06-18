import Testing
import Foundation
import CryptoKit
@testable import NetKit

@Test func signInterceptorInjectsHeadersAndDeterministicSignature() async throws {
    let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    let secret = Data("shhh-very-secret".utf8)
    let interceptor = SignInterceptor(.init(
        keyID: "key-1",
        secret: secret,
        clock: { fixedDate }
    ))

    let url = URL(string: "https://api.example.com/v1/orders?b=2&a=1")!
    let body = Data("{\"x\":42}".utf8)
    let request = NetRequest(
        method: .post,
        url: url,
        headers: [:],
        body: .json(body),
        authRequirement: .none
    )
    let signed = try await interceptor.adapt(request, context: RequestContext())

    #expect(signed.headers["X-Timestamp"] == String(Int(fixedDate.timeIntervalSince1970)))
    #expect(signed.headers["X-Key-ID"] == "key-1")
    #expect(signed.headers["X-Nonce"]?.count == 32)
    #expect(signed.headers["X-Signature"]?.count == 64) // hex of SHA256 = 64 chars

    // Re-compute the canonical string here and verify the signature matches.
    let nonce = signed.headers["X-Nonce"]!
    let timestamp = signed.headers["X-Timestamp"]!
    let bodyHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    let canonical = [
        "POST",
        "/v1/orders",
        "a=1&b=2",                   // sorted query
        bodyHash,
        timestamp,
        nonce,
    ].joined(separator: "\n")
    let expected = HMAC<SHA256>
        .authenticationCode(for: Data(canonical.utf8), using: SymmetricKey(data: secret))
        .map { String(format: "%02x", $0) }
        .joined()

    #expect(signed.headers["X-Signature"] == expected)
}

@Test func signInterceptorProducesDifferentNoncePerCall() async throws {
    let interceptor = SignInterceptor(.init(keyID: "k", secret: Data("s".utf8)))
    let request = NetRequest(method: .get, url: URL(string: "https://x/y")!, authRequirement: .none)
    let a = try await interceptor.adapt(request, context: RequestContext())
    let b = try await interceptor.adapt(request, context: RequestContext())
    #expect(a.headers["X-Nonce"] != b.headers["X-Nonce"])
    #expect(a.headers["X-Signature"] != b.headers["X-Signature"])
}
