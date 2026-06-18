import Foundation
import Network

public enum ConnectivityStatus: Sendable, Equatable {
    case unknown
    case offline
    case wifi
    case cellular
    case wired
    case other
}

/// Reachability + connection-type observer built on NWPathMonitor.
/// Use `events()` from a single consumer (e.g. NetClient) to observe transitions.
public final class NetworkMonitor: @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue: DispatchQueue
    private let state: MonitorState

    public init(startOnInit: Bool = false) {
        self.monitor = NWPathMonitor()
        self.queue = DispatchQueue(label: "netkit.network-monitor")
        self.state = MonitorState()

        monitor.pathUpdateHandler = { [state] path in
            let status = NetworkMonitor.classify(path)
            Task { await state.update(status) }
        }
        if startOnInit {
            monitor.start(queue: queue)
        }
    }

    deinit {
        monitor.cancel()
    }

    public func start() {
        monitor.start(queue: queue)
    }

    public func stop() {
        monitor.cancel()
    }

    public func current() async -> ConnectivityStatus {
        await state.snapshot()
    }

    /// Stream of distinct status changes. Multiple consumers each get their own stream.
    public func events() -> AsyncStream<ConnectivityStatus> {
        let state = self.state
        return AsyncStream<ConnectivityStatus> { continuation in
            let id = UUID()
            Task { await state.register(id: id, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await state.unregister(id: id) }
            }
        }
    }

    private static func classify(_ path: NWPath) -> ConnectivityStatus {
        guard path.status == .satisfied else { return .offline }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.wiredEthernet) { return .wired }
        return .other
    }
}

private actor MonitorState {
    private var current: ConnectivityStatus = .unknown
    private var subscribers: [UUID: AsyncStream<ConnectivityStatus>.Continuation] = [:]

    func snapshot() -> ConnectivityStatus { current }

    func register(id: UUID, continuation: AsyncStream<ConnectivityStatus>.Continuation) {
        subscribers[id] = continuation
        if current != .unknown {
            continuation.yield(current)
        }
    }

    func unregister(id: UUID) {
        subscribers[id]?.finish()
        subscribers.removeValue(forKey: id)
    }

    func update(_ status: ConnectivityStatus) {
        guard status != current else { return }
        current = status
        for (_, sub) in subscribers {
            sub.yield(status)
        }
    }
}
