import Foundation

/// Decorates any transport with controllable failure injection.
/// Run in QA / staging / dev to validate that the surrounding pipeline
/// (retries, dedup, offline queue, cache) behaves correctly under turbulence.
///
/// Probabilities are independent and evaluated in order:
///   1. drop  → throws connectivity error
///   2. timeout → throws timeout error
///   3. server5xx → returns a synthetic 5xx response
///   4. server429 → returns 429
/// otherwise the underlying transport is invoked. Random latency is always added.
public actor ChaosTransport: NetworkTransport {
    public struct Profile: Sendable {
        public var dropProbability: Double
        public var timeoutProbability: Double
        public var server5xxProbability: Double
        public var server429Probability: Double
        public var minLatency: TimeInterval
        public var maxLatency: TimeInterval
        public var seed: UInt64?

        public init(
            dropProbability: Double = 0,
            timeoutProbability: Double = 0,
            server5xxProbability: Double = 0,
            server429Probability: Double = 0,
            minLatency: TimeInterval = 0,
            maxLatency: TimeInterval = 0,
            seed: UInt64? = nil
        ) {
            self.dropProbability = dropProbability
            self.timeoutProbability = timeoutProbability
            self.server5xxProbability = server5xxProbability
            self.server429Probability = server429Probability
            self.minLatency = minLatency
            self.maxLatency = maxLatency
            self.seed = seed
        }

        public static let calm = Profile()
        public static let lossy = Profile(
            dropProbability: 0.3,
            timeoutProbability: 0.1,
            server5xxProbability: 0.1,
            server429Probability: 0.05,
            minLatency: 0.02,
            maxLatency: 0.2
        )
    }

    private let underlying: any NetworkTransport
    private var profile: Profile
    private var rng: SeededRNG

    public init(underlying: any NetworkTransport, profile: Profile = .calm) {
        self.underlying = underlying
        self.profile = profile
        self.rng = SeededRNG(seed: profile.seed ?? UInt64.random(in: .min ... .max))
    }

    public func updateProfile(_ profile: Profile) {
        self.profile = profile
        if let s = profile.seed { self.rng = SeededRNG(seed: s) }
    }

    public func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await applyLatency()

        if roll() < profile.dropProbability {
            throw NetError.transport(TransportError(underlying: "chaos:drop", isConnectivity: true))
        }
        if roll() < profile.timeoutProbability {
            throw NetError.transport(TransportError(underlying: "chaos:timeout", isTimeout: true))
        }
        if roll() < profile.server5xxProbability {
            return synthetic(statusCode: 503, for: request)
        }
        if roll() < profile.server429Probability {
            return synthetic(statusCode: 429, for: request)
        }

        return try await underlying.execute(request)
    }

    // MARK: - Private

    private func applyLatency() async throws {
        guard profile.maxLatency > 0 else { return }
        let bound = max(profile.minLatency, profile.maxLatency)
        let delay = profile.minLatency + Double(rng.next()) / Double(UInt64.max) * (bound - profile.minLatency)
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func roll() -> Double {
        Double(rng.next()) / Double(UInt64.max)
    }

    private func synthetic(statusCode: Int, for request: URLRequest) -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://chaos.invalid")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        let body = Data("{\"error\":\"chaos\"}".utf8)
        return (body, response)
    }
}

/// Splitmix64 — small, deterministic, good enough for test fixtures.
struct SeededRNG {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
