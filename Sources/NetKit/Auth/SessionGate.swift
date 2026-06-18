import Foundation

/// Ensures the "session invalidated → show login" event fires *exactly once* per account,
/// even when many concurrent 401s arrive.
public actor SessionGate {
    public typealias Handler = @Sendable (AccountID) async -> Void

    private var invalidated: Set<AccountID> = []
    private var handlers: [UUID: Handler] = [:]

    public init() {}

    public func onSessionInvalidated(_ handler: @escaping Handler) -> UUID {
        let id = UUID()
        handlers[id] = handler
        return id
    }

    public func removeHandler(_ id: UUID) {
        handlers.removeValue(forKey: id)
    }

    /// Returns true the first time it's called for a given account; false on subsequent calls.
    @discardableResult
    public func markInvalidated(_ account: AccountID) async -> Bool {
        guard !invalidated.contains(account) else { return false }
        invalidated.insert(account)
        let snapshot = handlers.values
        for handler in snapshot {
            await handler(account)
        }
        return true
    }

    /// Call after a successful login to allow future invalidations to re-fire.
    public func reset(_ account: AccountID) {
        invalidated.remove(account)
    }
}
