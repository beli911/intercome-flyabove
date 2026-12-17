import Foundation

/// The kind of link the phone is using right now, without `Network` types, so
/// every rule below can be tested on plain values.
enum NetworkInterfaceKind: String, Sendable, Equatable {
    case wifi
    case cellular
    case wired
    case other

    /// What the operator reads in the event log.
    var title: String {
        switch self {
        case .wifi: "Wi-Fi"
        case .cellular: "mobil"
        case .wired: "vezetékes"
        case .other: "egyéb"
        }
    }
}

/// One reading of the network path.
///
/// Only what a reconnect decision needs. `isExpensive` and friends are left out
/// on purpose: they change without the route changing, and every spurious
/// "change" here would cost an ICE restart, which is an audible glitch.
struct NetworkPathSnapshot: Sendable, Equatable {
    var isSatisfied: Bool
    /// The interface the path actually routes over. Nil when there is none.
    var interface: NetworkInterfaceKind?
    /// BSD name of that interface, e.g. `en0`, `pdp_ip0`.
    var interfaceName: String?
    /// Gateways of the path, sorted. Wi-Fi to another Wi-Fi keeps `en0` and
    /// `.wifi`; the gateway is what tells the two networks apart.
    var gateways: [String]

    init(
        isSatisfied: Bool,
        interface: NetworkInterfaceKind? = nil,
        interfaceName: String? = nil,
        gateways: [String] = []
    ) {
        self.isSatisfied = isSatisfied
        self.interface = interface
        self.interfaceName = interfaceName
        self.gateways = gateways
    }

    static let offline = NetworkPathSnapshot(isSatisfied: false)
}

/// What a new path reading means for a live session.
enum NetworkPathChange: Sendable, Equatable {
    /// No usable route any more.
    case lost
    /// A route is back after `lost`.
    case restored(NetworkInterfaceKind?)
    /// The route moved while staying usable: Wi-Fi to cellular, or one Wi-Fi
    /// network to another. The old peer connection's candidate pair is dead,
    /// even though nothing has told WebRTC yet.
    case switched(from: NetworkInterfaceKind?, to: NetworkInterfaceKind?)

    var isUsable: Bool {
        switch self {
        case .lost: false
        case .restored, .switched: true
        }
    }
}

enum NetworkPathTransition {
    /// Compares two readings. Nil means "nothing a session needs to act on".
    ///
    /// The first reading is a baseline, not a change: `NWPathMonitor` delivers
    /// the current path as soon as it starts, and treating that as a switch
    /// would restart ICE on every launch.
    static func change(
        from previous: NetworkPathSnapshot?,
        to current: NetworkPathSnapshot
    ) -> NetworkPathChange? {
        guard let previous else { return nil }

        switch (previous.isSatisfied, current.isSatisfied) {
        case (true, false):
            return .lost
        case (false, true):
            return .restored(current.interface)
        case (false, false):
            return nil
        case (true, true):
            let moved = previous.interface != current.interface
                || previous.interfaceName != current.interfaceName
                || previous.gateways != current.gateways
            return moved ? .switched(from: previous.interface, to: current.interface) : nil
        }
    }

    /// The event-log line for a change.
    static func detail(for change: NetworkPathChange) -> String? {
        switch change {
        case .lost:
            return nil
        case let .restored(kind):
            return kind?.title
        case let .switched(from, to):
            let old = from?.title ?? "?"
            let new = to?.title ?? "?"
            // Same kind both sides: a different network of the same kind.
            return old == new ? "\(new) → másik \(new) hálózat" : "\(old) → \(new)"
        }
    }
}

/// What the transport does with one joined room after the network moved.
enum NetworkRecoveryAction: Sendable, Equatable {
    /// LiveKit still believes the room is up. It will only notice the dead
    /// route once ICE consent fails or the websocket errors — seconds later.
    /// Start its own quick reconnect (ICE restart) now instead.
    case quickReconnect
    /// LiveKit is already reconnecting or joining. Starting a second attempt
    /// would race its own state machine, which refuses one anyway.
    case leaveToSDK
    /// LiveKit gave up, or our own recovery was parked while offline: rebuild
    /// the room now, without waiting out the backoff.
    case rejoinNow
}

enum NetworkRecoveryPlan {
    /// Decides, per wanted channel, how to get it back after a usable path
    /// appears. A lost path plans nothing: there is no route to reconnect over,
    /// and every attempt made now is one fewer left for when there is.
    static func actions(
        for change: NetworkPathChange,
        rooms: [UUID: RoomLinkState],
        wanted: Set<UUID>,
        joining: Set<UUID>
    ) -> [UUID: NetworkRecoveryAction] {
        guard change.isUsable else { return [:] }

        var actions: [UUID: NetworkRecoveryAction] = [:]
        for channelID in wanted {
            if joining.contains(channelID) {
                actions[channelID] = .leaveToSDK
                continue
            }
            switch rooms[channelID] {
            case .connected:
                actions[channelID] = .quickReconnect
            case .connecting, .reconnecting:
                actions[channelID] = .leaveToSDK
            case .disconnected, nil:
                actions[channelID] = .rejoinNow
            }
        }
        return actions
    }

    /// A recovery was cancelled while its join was still out, and that join
    /// has now failed. Restart it if nobody else will.
    ///
    /// Offline is left alone: the line has no room and no join any more, so
    /// the restored path plans `rejoinNow` for it. A successor already owns
    /// the line; a session means the line is up after all.
    static func shouldRestartAfterInterruptedJoin(
        isWanted: Bool,
        hasSession: Bool,
        hasSuccessor: Bool,
        isNetworkAvailable: Bool
    ) -> Bool {
        isWanted && !hasSession && !hasSuccessor && isNetworkAvailable
    }
}

/// Runs network-change handling one at a time, and folds a burst into one.
///
/// A Wi-Fi to cellular handover arrives as several path updates within a
/// second. Handling each one would start a reconnect, interrupt it with the
/// next, and so on. Here at most one handler runs; anything that arrives
/// meanwhile replaces the pending value, and only the newest runs next — the
/// path as it is now is the only one worth reconnecting over.
@MainActor
final class NetworkChangeCoordinator {
    private let perform: @MainActor (NetworkPathChange) async -> Void
    private var pending: NetworkPathChange?
    private var runner: Task<Void, Never>?

    init(perform: @escaping @MainActor (NetworkPathChange) async -> Void) {
        self.perform = perform
    }

    var isIdle: Bool { runner == nil }

    func submit(_ change: NetworkPathChange) {
        pending = change
        guard runner == nil else { return }
        runner = Task { @MainActor [weak self] in
            while let self, let next = self.pending {
                self.pending = nil
                await self.perform(next)
            }
            self?.runner = nil
        }
    }

    /// Resolves once nothing is running or pending.
    func waitUntilIdle() async {
        while let runner {
            await runner.value
        }
    }
}
