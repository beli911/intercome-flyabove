import Foundation
import Network

/// Where network path readings come from.
///
/// Injected so the view model's reaction to a handover can be tested with
/// readings a test controls, instead of with a simulator whose network nobody
/// can switch from a test.
protocol NetworkPathMonitoring: Sendable {
    /// Every path reading, the current one first.
    func paths() -> AsyncStream<NetworkPathSnapshot>
}

/// Production monitor over `NWPathMonitor`.
///
/// LiveKit 2.16 runs an `NWPathMonitor` of its own (`ConnectivityListener`),
/// but nothing in the SDK subscribes to its "did switch" callback: a room only
/// starts reconnecting once ICE consent fails or the websocket errors. This is
/// the reading the transport uses to start that reconnect at the handover
/// instead.
struct SystemNetworkPathMonitor: NetworkPathMonitoring {
    func paths() -> AsyncStream<NetworkPathSnapshot> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(Self.snapshot(of: path))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "hu.flyabove.intercom.network-path"))
        }
    }

    static func snapshot(of path: NWPath) -> NetworkPathSnapshot {
        let used = path.availableInterfaces.first { path.usesInterfaceType($0.type) }
        let kind: NetworkInterfaceKind? = used.map { interface in
            switch interface.type {
            case .wifi: .wifi
            case .cellular: .cellular
            case .wiredEthernet: .wired
            default: .other
            }
        }
        return NetworkPathSnapshot(
            isSatisfied: path.status == .satisfied,
            interface: kind,
            interfaceName: used?.name,
            gateways: path.gateways.map { "\($0)" }.sorted()
        )
    }
}
