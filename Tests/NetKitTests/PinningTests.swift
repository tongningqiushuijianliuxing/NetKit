import Testing
import Foundation
@testable import NetKit

// We can't easily test the full SecTrust path in a unit test (it requires real certs),
// but we can verify host matching semantics — the most common source of misconfiguration.

@Test func pinSetMatchesExactHost() {
    let pin = SPKIPinSet(host: "api.example.com", pinnedSPKIHashes: ["x"])
    #expect(pin.matches("api.example.com"))
    #expect(pin.matches("API.Example.com"))
    #expect(!pin.matches("api.other.com"))
}

@Test func pinSetSubdomainsRespectFlag() {
    let strict = SPKIPinSet(host: "example.com", pinnedSPKIHashes: ["x"], includeSubdomains: false)
    #expect(!strict.matches("a.example.com"))

    let wildcard = SPKIPinSet(host: "example.com", pinnedSPKIHashes: ["x"], includeSubdomains: true)
    #expect(wildcard.matches("a.example.com"))
    #expect(wildcard.matches("a.b.example.com"))
    #expect(!wildcard.matches("notexample.com"))
}
