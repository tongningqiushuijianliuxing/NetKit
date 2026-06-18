import Testing
import Foundation
@testable import NetKit

// MARK: - Unit tests on CircuitBreaker actor directly

@Test func breakerOpensAfterThresholdFailures() async throws {
    let clock = MutableClock(start: Date(timeIntervalSince1970: 1_700_000_000))
    let breaker = CircuitBreaker(
        configuration: .init(failureThreshold: 3, windowDuration: 60, resetTimeout: 10),
        clock: { clock.now }
    )

    for _ in 0..<3 {
        await breaker.recordFailure(host: "api")
    }
    let state = await breaker.state(for: "api")
    if case .open = state {} else {
        Issue.record("expected open, got \(state)")
    }

    let rejection = await breaker.checkAndReserve(host: "api")
    #expect(rejection != nil, "open breaker must reject")
}

@Test func breakerHalfOpensAfterTimeoutAndClosesOnSuccess() async throws {
    let clock = MutableClock(start: Date(timeIntervalSince1970: 1_700_000_000))
    let breaker = CircuitBreaker(
        configuration: .init(failureThreshold: 2, windowDuration: 60, resetTimeout: 5),
        clock: { clock.now }
    )

    await breaker.recordFailure(host: "api")
    await breaker.recordFailure(host: "api")
    if case .open = await breaker.state(for: "api") {} else {
        Issue.record("expected open")
    }

    // Advance past the reset timeout: next check should transition to half-open and admit a probe.
    clock.advance(by: 6)
    let rejection = await breaker.checkAndReserve(host: "api")
    #expect(rejection == nil, "should admit a probe after reset timeout")
    if case .halfOpen = await breaker.state(for: "api") {} else {
        Issue.record("expected halfOpen")
    }

    // A second concurrent probe must be rejected while one is in flight.
    let second = await breaker.checkAndReserve(host: "api")
    #expect(second != nil)

    // Success closes the circuit.
    await breaker.recordSuccess(host: "api")
    #expect(await breaker.state(for: "api") == .closed)
}

@Test func breakerHalfOpenFailureExtendsTimeout() async throws {
    let clock = MutableClock(start: Date(timeIntervalSince1970: 1_700_000_000))
    let breaker = CircuitBreaker(
        configuration: .init(
            failureThreshold: 1,
            windowDuration: 60,
            resetTimeout: 5,
            maxResetTimeout: 60,
            resetBackoffMultiplier: 2
        ),
        clock: { clock.now }
    )

    await breaker.recordFailure(host: "api") // open until now+5

    clock.advance(by: 6)
    _ = await breaker.checkAndReserve(host: "api") // half-open probe granted
    await breaker.recordFailure(host: "api") // probe failed → open with 10s backoff

    if case .open(let until) = await breaker.state(for: "api") {
        let expected = clock.now.addingTimeInterval(10)
        #expect(abs(until.timeIntervalSince(expected)) < 0.001)
    } else {
        Issue.record("expected open after probe failure")
    }
}

// MARK: - End-to-end via NetClient

@Test func breakerShortCircuitsAfterRepeatedTransportErrors() async throws {
    let mock = MockTransport()
    let counter = HitCounter()
    await mock.register(match: { _ in true }) { _ in
        _ = await counter.next()
        throw NetError.transport(TransportError(underlying: "boom", isConnectivity: true))
    }

    let breaker = CircuitBreaker(configuration: .init(failureThreshold: 3, windowDuration: 60, resetTimeout: 10))
    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        circuitBreaker: breaker,
        logger: SilentLogger()
    ))

    // Drive 3 failures to trip the breaker.
    for _ in 0..<3 {
        _ = try? await client.send(Request.get("/ping", as: EchoResponse.self, auth: .none))
    }
    let after3 = await counter.total
    #expect(after3 == 3)

    // Next call must short-circuit — no underlying transport hit.
    do {
        _ = try await client.send(Request.get("/ping", as: EchoResponse.self, auth: .none))
        Issue.record("expected breaker rejection")
    } catch let NetError.transport(t) {
        #expect(t.underlying.contains("circuit-open"))
    }
    let after4 = await counter.total
    #expect(after4 == 3, "breaker should have blocked the 4th call before hitting transport")
}

// MARK: - Test helpers

final class MutableClock: @unchecked Sendable {
    private let queue = DispatchQueue(label: "clock")
    private var current: Date
    init(start: Date) { self.current = start }
    var now: Date { queue.sync { current } }
    func advance(by seconds: TimeInterval) {
        queue.sync { current = current.addingTimeInterval(seconds) }
    }
}
