import Foundation

/// Action taken when a host or global queue is saturated.
public enum OverflowPolicy: Sendable, Equatable {
    case wait               // suspend until a slot frees
    case reject             // throw NetError.transport(.queueFull)
    case dropOldestWaiter   // cancel the lowest-priority waiter to make room
}

public struct SchedulerConfiguration: Sendable {
    public var globalLimit: Int
    public var perHostLimit: Int
    public var maxQueueDepth: Int
    public var overflowPolicy: OverflowPolicy

    public init(
        globalLimit: Int = 16,
        perHostLimit: Int = 6,
        maxQueueDepth: Int = 256,
        overflowPolicy: OverflowPolicy = .wait
    ) {
        self.globalLimit = globalLimit
        self.perHostLimit = perHostLimit
        self.maxQueueDepth = maxQueueDepth
        self.overflowPolicy = overflowPolicy
    }

    public static let `default` = SchedulerConfiguration()
    public static let unlimited = SchedulerConfiguration(
        globalLimit: .max,
        perHostLimit: .max,
        maxQueueDepth: .max
    )
}

/// Concurrency governor: enforces global and per-host limits, with priority-aware queueing.
/// Use `acquire(host:priority:)` before sending a request; defer `release(host:)` until done.
public actor RequestScheduler {
    private let config: SchedulerConfiguration

    private var running = 0
    private var runningPerHost: [String: Int] = [:]
    private var waiters: [Waiter] = []
    private var nextWaiterID: UInt64 = 0

    private struct Waiter {
        let id: UInt64
        let host: String
        let priority: RequestPriority
        let enqueuedAt: Date
        let continuation: CheckedContinuation<Void, Error>
    }

    public init(configuration: SchedulerConfiguration = .default) {
        self.config = configuration
    }

    public func acquire(host: String, priority: RequestPriority) async throws {
        if canStart(host: host) {
            startSlot(host: host)
            return
        }

        if waiters.count >= config.maxQueueDepth {
            switch config.overflowPolicy {
            case .reject:
                throw NetError.transport(TransportError(underlying: "Scheduler queue full"))
            case .dropOldestWaiter:
                if let evictIdx = waiters.indices.min(by: { lhs, rhs in
                    let a = waiters[lhs], b = waiters[rhs]
                    if a.priority != b.priority { return a.priority < b.priority }
                    return a.enqueuedAt < b.enqueuedAt
                }) {
                    let evicted = waiters.remove(at: evictIdx)
                    evicted.continuation.resume(throwing: NetError.cancelled(.init(reason: .parentCancelled)))
                }
            case .wait:
                break
            }
        }

        nextWaiterID += 1
        let waiterID = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(
                    id: waiterID,
                    host: host,
                    priority: priority,
                    enqueuedAt: Date(),
                    continuation: continuation
                )
                waiters.append(waiter)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    public func release(host: String) {
        running = max(0, running - 1)
        runningPerHost[host] = max(0, (runningPerHost[host] ?? 1) - 1)
        if runningPerHost[host] == 0 { runningPerHost.removeValue(forKey: host) }
        promoteWaiters()
    }

    public func snapshot() -> (running: Int, queued: Int) {
        (running, waiters.count)
    }

    // MARK: - Private

    private func canStart(host: String) -> Bool {
        guard running < config.globalLimit else { return false }
        return (runningPerHost[host] ?? 0) < config.perHostLimit
    }

    private func startSlot(host: String) {
        running += 1
        runningPerHost[host, default: 0] += 1
    }

    private func promoteWaiters() {
        // Resume the highest-priority waiter whose host has capacity. Stable by enqueue time.
        while let idx = nextRunnableWaiterIndex() {
            let waiter = waiters.remove(at: idx)
            startSlot(host: waiter.host)
            waiter.continuation.resume()
            if running >= config.globalLimit { return }
        }
    }

    private func nextRunnableWaiterIndex() -> Int? {
        guard running < config.globalLimit else { return nil }
        var best: Int?
        for i in waiters.indices {
            let w = waiters[i]
            guard (runningPerHost[w.host] ?? 0) < config.perHostLimit else { continue }
            if let current = best {
                let c = waiters[current]
                if w.priority > c.priority || (w.priority == c.priority && w.enqueuedAt < c.enqueuedAt) {
                    best = i
                }
            } else {
                best = i
            }
        }
        return best
    }

    private func cancelWaiter(id: UInt64) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: idx)
        waiter.continuation.resume(throwing: NetError.cancelled(.init(reason: .parentCancelled)))
    }
}
