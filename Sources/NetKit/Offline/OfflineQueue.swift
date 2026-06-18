import Foundation

/// Controls how `replay` behaves when a single envelope hits a transient failure.
public enum OfflineReplayPolicy: Sendable, Equatable {
    /// Stop the replay pass on the first transient failure (conservative; saves battery).
    case stopOnTransientFailure
    /// Keep processing unrelated envelopes; only the failing one stays queued.
    case continueOnTransientFailure
}

/// Coordinates the offline write queue: enqueue on failure, replay on connectivity.
/// Holds its own actor lock; the only mutable state is the in-flight replay flag.
public actor OfflineQueue {
    private let storage: any OfflineQueueStorage
    private let replayPolicy: OfflineReplayPolicy
    private var isReplaying = false

    public init(
        storage: any OfflineQueueStorage,
        replayPolicy: OfflineReplayPolicy = .continueOnTransientFailure
    ) {
        self.storage = storage
        self.replayPolicy = replayPolicy
    }

    public func enqueue(_ envelope: OfflineEnvelope) async {
        await storage.save(envelope)
    }

    public func pending() async -> [OfflineEnvelope] {
        await pruneExpired()
        return await storage.loadAll()
    }

    public func remove(_ id: UUID) async {
        await storage.remove(id: id)
    }

    public func removeAll() async {
        await storage.removeAll()
    }

    /// Runs `handler` against each pending envelope in chronological order. If the handler
    /// returns `.succeeded` or `.permanentlyFailed`, the envelope is removed; `.retryLater`
    /// keeps it for the next replay.
    /// Re-entrancy is blocked so background replays don't trample each other.
    public func replay(
        handler: @Sendable (OfflineEnvelope) async -> ReplayOutcome
    ) async {
        guard !isReplaying else { return }
        isReplaying = true
        defer { isReplaying = false }

        await pruneExpired()
        let envelopes = await storage.loadAll()
        for envelope in envelopes {
            let outcome = await handler(envelope)
            switch outcome {
            case .succeeded, .permanentlyFailed:
                await storage.remove(id: envelope.id)
            case .retryLater:
                switch replayPolicy {
                case .stopOnTransientFailure:
                    return
                case .continueOnTransientFailure:
                    continue
                }
            }
        }
    }

    private func pruneExpired() async {
        let envelopes = await storage.loadAll()
        let now = Date()
        for envelope in envelopes where envelope.isExpired(at: now) {
            await storage.remove(id: envelope.id)
        }
    }
}

public enum ReplayOutcome: Sendable {
    case succeeded
    case retryLater
    case permanentlyFailed
}
