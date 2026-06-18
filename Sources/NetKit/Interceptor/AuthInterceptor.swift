import Foundation

/// Handles the 401 flow:
///   - `adapt`: inject current access token (optionally preemptively refresh).
///   - `retry`: on 401, single-flight refresh once, then replay the original request.
///
/// `TokenRefreshCoordinator` guarantees only one refresh runs per account even under
/// heavy concurrent 401 traffic.
public struct AuthInterceptor: Interceptor {
    private let store: TokenStore
    private let coordinator: TokenRefreshCoordinator
    private let preemptiveSkew: TimeInterval

    public init(
        store: TokenStore,
        coordinator: TokenRefreshCoordinator,
        preemptiveSkew: TimeInterval = 60
    ) {
        self.store = store
        self.coordinator = coordinator
        self.preemptiveSkew = preemptiveSkew
    }

    public func adapt(_ request: NetRequest, context: RequestContext) async throws -> NetRequest {
        guard request.authRequirement != .none else { return request }

        var tokens = await store.tokens(for: request.accountID)
        if let current = tokens, current.isExpired(skew: preemptiveSkew) {
            // Preemptive refresh; failures fall through to use the existing (possibly stale) token,
            // letting the real 401 trigger the retry path. We don't escalate the error here.
            do {
                let refreshed = try await coordinator.refreshIfNeeded(
                    for: request.accountID,
                    expectedAccessToken: current.accessToken
                )
                tokens = refreshed
            } catch NetError.sessionInvalidated {
                await coordinator.handleSessionExpired(request.accountID)
                throw NetError.sessionInvalidated
            } catch {
                // Soft-fail; let the request go out with the old token.
            }
        }

        if let tokens {
            return request.setAuthorization(tokens.accessToken, scheme: tokens.scheme)
        } else if request.authRequirement == .required {
            throw NetError.invalidRequest(reason: "Missing auth token for account \(request.accountID.raw)")
        } else {
            return request
        }
    }

    public func retry(
        _ request: NetRequest,
        response: NetResponse?,
        error: NetError?,
        context: RequestContext
    ) async -> RetryDecision {
        guard request.authRequirement != .none else { return .doNotRetry }
        guard let response, response.statusCode == 401 else { return .doNotRetry }
        guard !context.didRefreshToken else { return .doNotRetry } // already retried once

        let expected = currentAccessToken(from: request)
        do {
            let newTokens = try await coordinator.refreshIfNeeded(
                for: request.accountID,
                expectedAccessToken: expected
            )
            let replayed = request.setAuthorization(newTokens.accessToken, scheme: newTokens.scheme)
            return .retryWithRequest(replayed, after: 0)
        } catch NetError.sessionInvalidated {
            await coordinator.handleSessionExpired(request.accountID)
            return .doNotRetry
        } catch {
            return .doNotRetry
        }
    }

    private func currentAccessToken(from request: NetRequest) -> String? {
        guard let value = request.headers["Authorization"] else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
        return parts.count == 2 ? parts[1] : value
    }
}
