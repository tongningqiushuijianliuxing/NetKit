import Foundation

/// Business-supplied refresh logic. NetKit drives single-flight; you only implement the API call.
public protocol TokenRefresher: Sendable {
    func refresh(current: AuthTokens?, account: AccountID) async throws -> RefreshOutcome
}
