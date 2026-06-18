import Testing
import Foundation
@testable import NetKit

@Test func schedulerEnforcesPerHostLimit() async throws {
    let scheduler = RequestScheduler(configuration: SchedulerConfiguration(
        globalLimit: 100,
        perHostLimit: 2,
        maxQueueDepth: 100,
        overflowPolicy: .wait
    ))
    let observer = ConcurrencyObserver()

    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<10 {
            group.addTask {
                try? await scheduler.acquire(host: "api.example.com", priority: .normal)
                await observer.bump()
                try? await Task.sleep(nanoseconds: 30_000_000)
                await observer.drop()
                await scheduler.release(host: "api.example.com")
            }
        }
    }
    let peak = await observer.peak
    #expect(peak <= 2, "per-host limit violated, peak=\(peak)")
}

@Test func schedulerHighPriorityCutsLine() async throws {
    let scheduler = RequestScheduler(configuration: SchedulerConfiguration(
        globalLimit: 1,
        perHostLimit: 1,
        maxQueueDepth: 100
    ))
    let order = OrderRecorder()

    // Occupy the slot so the others queue.
    try await scheduler.acquire(host: "h", priority: .normal)

    let lowDone = Task {
        try await scheduler.acquire(host: "h", priority: .low)
        await order.record("low")
        await scheduler.release(host: "h")
    }
    let highDone = Task {
        try await scheduler.acquire(host: "h", priority: .high)
        await order.record("high")
        await scheduler.release(host: "h")
    }

    try await Task.sleep(nanoseconds: 50_000_000) // let waiters enqueue
    await scheduler.release(host: "h")

    _ = try await (lowDone.value, highDone.value)
    let seq = await order.sequence
    #expect(seq.first == "high", "high-priority should run first, got \(seq)")
}

@Test func schedulerRejectsWhenOverflow() async throws {
    let scheduler = RequestScheduler(configuration: SchedulerConfiguration(
        globalLimit: 1,
        perHostLimit: 1,
        maxQueueDepth: 0,
        overflowPolicy: .reject
    ))
    try await scheduler.acquire(host: "h", priority: .normal)
    do {
        try await scheduler.acquire(host: "h", priority: .normal)
        Issue.record("should have been rejected")
    } catch let NetError.transport(t) {
        #expect(t.underlying.contains("queue full"))
    }
    await scheduler.release(host: "h")
}

@Test func schedulerCancelRemovesCorrectWaiter() async throws {
    let scheduler = RequestScheduler(configuration: SchedulerConfiguration(
        globalLimit: 1,
        perHostLimit: 1,
        maxQueueDepth: 100
    ))

    try await scheduler.acquire(host: "h", priority: .normal)

    let firstCancelled = CancellationFlag()
    let secondCompleted = CancellationFlag()

    let first = Task {
        do {
            try await scheduler.acquire(host: "h", priority: .normal)
            await secondCompleted.set()
        } catch let NetError.cancelled(c) {
            await firstCancelled.set()
            #expect(c.reason == .parentCancelled)
        }
    }

    let second = Task {
        try await scheduler.acquire(host: "h", priority: .normal)
        await secondCompleted.set()
        await scheduler.release(host: "h")
    }

    try await Task.sleep(nanoseconds: 30_000_000)
    first.cancel()

    try await Task.sleep(nanoseconds: 30_000_000)
    await scheduler.release(host: "h")

    _ = await first.result
    _ = try await second.value

    #expect(await firstCancelled.value)
    #expect(await secondCompleted.value)
}

actor CancellationFlag {
    private(set) var value = false
    func set() { value = true }
}

actor ConcurrencyObserver {
    private(set) var current = 0
    private(set) var peak = 0
    func bump() { current += 1; peak = max(peak, current) }
    func drop() { current -= 1 }
}

actor OrderRecorder {
    private(set) var sequence: [String] = []
    func record(_ s: String) { sequence.append(s) }
}
