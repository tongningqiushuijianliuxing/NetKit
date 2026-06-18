import Foundation

/// Per-host circuit breaker. Protects against cascading failures when a backend is unhealthy:
/// after `failureThreshold` failures inside `windowDuration`, the breaker *opens* and rejects
/// all requests for `resetTimeout`. One probe request is then allowed in *half-open*; success
/// closes the circuit, failure re-opens it (with an exponentially increasing timeout).
///
/// Tracks state independently per host so a flaky API doesn't take down unrelated hosts.
public actor CircuitBreaker {
    public struct Configuration: Sendable {
        public var failureThreshold: Int
        public var windowDuration: TimeInterval
        public var resetTimeout: TimeInterval
        public var maxResetTimeout: TimeInterval
        /// Multiplier applied to `resetTimeout` on every consecutive open→half-open→open cycle.
        public var resetBackoffMultiplier: Double

        public init(
            failureThreshold: Int = 5,
            windowDuration: TimeInterval = 30,
            resetTimeout: TimeInterval = 10,
            maxResetTimeout: TimeInterval = 120,
            resetBackoffMultiplier: Double = 2.0
        ) {
            self.failureThreshold = failureThreshold
            self.windowDuration = windowDuration
            self.resetTimeout = resetTimeout
            self.maxResetTimeout = maxResetTimeout
            self.resetBackoffMultiplier = resetBackoffMultiplier
        }

        public static let `default` = Configuration()
    }

    public enum State: Sendable, Equatable {
        case closed
        case open(until: Date)
        case halfOpen
    }

    private let config: Configuration
    private let clock: @Sendable () -> Date
    private var hosts: [String: HostState] = [:]

    private struct HostState {
        var state: CircuitBreaker.State = .closed
        var failures: [Date] = []
        var halfOpenProbe: Bool = false
        var currentTimeout: TimeInterval
    }

    public init(
        configuration: Configuration = .default,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = configuration
        self.clock = clock
    }

    /// Returns `nil` if a request is allowed, or a `NetError` to reject with.
    /// Marks the probe request when transitioning to half-open.
    public func checkAndReserve(host: String) -> NetError? {
        let now = clock()
        var state = hosts[host] ?? HostState(currentTimeout: config.resetTimeout)

        switch state.state {
        case .closed:
            hosts[host] = state
            return nil

        case .open(let until):
            if now >= until {
                // Transition to half-open and allow a single probe.
                state.state = .halfOpen
                state.halfOpenProbe = true
                hosts[host] = state
                return nil
            }
            hosts[host] = state
            return .transport(TransportError(
                underlying: "circuit-open for \(host) until \(until)",
                isConnectivity: false
            ))

        case .halfOpen:
            // Only one probe at a time.
            if state.halfOpenProbe {
                hosts[host] = state
                return .transport(TransportError(
                    underlying: "circuit-half-open probe already in flight for \(host)"
                ))
            }
            state.halfOpenProbe = true
            hosts[host] = state
            return nil
        }
    }

    public func recordSuccess(host: String) {
        guard var state = hosts[host] else { return }
        switch state.state {
        case .halfOpen:
            state.state = .closed
            state.failures.removeAll()
            state.halfOpenProbe = false
            state.currentTimeout = config.resetTimeout
        case .closed:
            state.failures.removeAll()
        case .open:
            break
        }
        hosts[host] = state
    }

    public func recordFailure(host: String) {
        let now = clock()
        var state = hosts[host] ?? HostState(currentTimeout: config.resetTimeout)

        // Slide the window: drop failures older than windowDuration.
        let cutoff = now.addingTimeInterval(-config.windowDuration)
        state.failures.removeAll { $0 < cutoff }
        state.failures.append(now)

        switch state.state {
        case .closed:
            if state.failures.count >= config.failureThreshold {
                state.state = .open(until: now.addingTimeInterval(state.currentTimeout))
                state.failures.removeAll()
            }
        case .halfOpen:
            // Probe failed — re-open with exponential backoff.
            let next = min(config.maxResetTimeout, state.currentTimeout * config.resetBackoffMultiplier)
            state.currentTimeout = next
            state.state = .open(until: now.addingTimeInterval(next))
            state.halfOpenProbe = false
            state.failures.removeAll()
        case .open:
            break
        }
        hosts[host] = state
    }

    public func state(for host: String) -> State {
        hosts[host]?.state ?? .closed
    }

    public func reset(host: String) {
        hosts.removeValue(forKey: host)
    }

    public func resetAll() {
        hosts.removeAll()
    }
}
