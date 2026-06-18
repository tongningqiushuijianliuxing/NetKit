import Foundation

/// Single-flight coordinator: at most one in-flight refresh per account.
/// All concurrent 401s `await` the same Task; refresh API is hit exactly once.
public actor TokenRefreshCoordinator {
    private let store: TokenStore
    private let refresher: TokenRefresher
    private let sessionGate: SessionGate

    private var inflight: [AccountID: Task<RefreshOutcome, Error>] = [:]

    public init(store: TokenStore, refresher: TokenRefresher, sessionGate: SessionGate) {
        self.store = store
        self.refresher = refresher
        self.sessionGate = sessionGate
    }

    /// Returns the new tokens, or throws if the refresh permanently failed.
    /// `expectedAccessToken` lets callers ignore a refresh that already happened —
    /// if the current token differs from what they saw, the 401 was resolved by another
    /// in-flight refresh and they should simply retry the original request.
    public func refreshIfNeeded(
        for account: AccountID,
        expectedAccessToken: String?
    ) async throws -> AuthTokens {
        if let current = await store.tokens(for: account),
           current.accessToken != expectedAccessToken {
            return current
        }

        if let existing = inflight[account] {
            return try await unwrap(existing.value)
        }

        let current = await store.tokens(for: account)
        let task = Task<RefreshOutcome, Error> { [refresher] in
            try await refresher.refresh(current: current, account: account)
        }
        inflight[account] = task
        defer { inflight[account] = nil }

        do {
            let tokens = try await unwrap(task.value)
            await store.save(tokens, for: account)
            return tokens
        } catch {
            throw error
        }
    }

    private func unwrap(_ outcome: RefreshOutcome) async throws -> AuthTokens {
        switch outcome {
        case .refreshed(let tokens):
            return tokens
        case .sessionExpired:
            throw NetError.sessionInvalidated
        }
    }

    /// Persists tokens for an account. Prefer letting `refreshIfNeeded` handle this automatically;
    /// exposed for callers that receive tokens out-of-band (e.g. login flows).
    public func persist(_ tokens: AuthTokens, for account: AccountID) async {
        await store.save(tokens, for: account)
    }

    public func handleSessionExpired(_ account: AccountID) async {
        await store.clear(account)
        await sessionGate.markInvalidated(account)
    }
}
