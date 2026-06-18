import Foundation

/// Storage abstraction. Production should back this with Keychain; tests use in-memory.
public protocol TokenStore: Sendable {
    func tokens(for account: AccountID) async -> AuthTokens?
    func save(_ tokens: AuthTokens, for account: AccountID) async
    func clear(_ account: AccountID) async
}

public actor InMemoryTokenStore: TokenStore {
    private var storage: [AccountID: AuthTokens] = [:]

    public init(initial: [AccountID: AuthTokens] = [:]) {
        self.storage = initial
    }

    public func tokens(for account: AccountID) -> AuthTokens? { storage[account] }
    public func save(_ tokens: AuthTokens, for account: AccountID) { storage[account] = tokens }
    public func clear(_ account: AccountID) { storage.removeValue(forKey: account) }
}
