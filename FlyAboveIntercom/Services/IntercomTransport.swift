import Foundation

/// One room's link health, expressed without LiveKit's types so the
/// aggregation rule can be tested on its own.
enum RoomLinkState: Sendable, Equatable {
    case connecting
    case connected
    case reconnecting
    case disconnected
}

enum ConnectionAggregation {
    /// Green means *every* joined line is up.
    ///
    /// A channel that has dropped while the others are fine is exactly the case
    /// an operator must see: hidden behind a healthy room, it is how a cue gets
    /// missed. Anything short of all-connected therefore reads as reconnecting.
    ///
    /// Without a network path, joined rooms read as `offline` whatever LiveKit
    /// says about them: each room would otherwise report its own reconnect,
    /// and "reconnecting" hides the one fact the operator can act on.
    static func state(
        from rooms: [RoomLinkState],
        isNetworkAvailable: Bool = true
    ) -> ConnectionState {
        guard !rooms.isEmpty else { return .disconnected }
        guard isNetworkAvailable else { return .offline }
        if rooms.allSatisfy({ $0 == .connected }) { return .connected }
        if rooms.allSatisfy({ $0 == .disconnected }) { return .disconnected }
        return .reconnecting
    }

    /// The same verdict, with the lines the user still wants counted even when
    /// no room exists for them.
    ///
    /// Such a line is being rebuilt: recovery has left it and not yet joined
    /// again, or was parked in between while offline. Counting only the rooms
    /// that exist would let it vanish from the verdict — and when it was the
    /// only one, take the whole session with it, because no rooms at all reads
    /// as `disconnected`.
    ///
    /// Only for a live session. There, no line at all is not a drop: a
    /// talk-only desk holds no room until Talk is pressed, and `connect()`
    /// already reported such a session `connected`. Reading it `disconnected`
    /// on the next path change ended the session in the view model while the
    /// transport was still up. The caller must therefore keep `wanted` honest:
    /// a wish whose join failed has to be withdrawn, or it reads as a line
    /// being rebuilt for ever.
    static func state(
        rooms: [UUID: RoomLinkState],
        wanted: Set<UUID>,
        isNetworkAvailable: Bool
    ) -> ConnectionState {
        var links = rooms
        for channelID in wanted where links[channelID] == nil {
            links[channelID] = .connecting
        }
        guard !links.isEmpty else { return isNetworkAvailable ? .connected : .offline }
        return state(from: Array(links.values), isNetworkAvailable: isNetworkAvailable)
    }
}

/// What the transport does when one room reports a new link state.
///
/// Kept apart from the transport so the microphone rule can be tested without
/// a LiveKit server: a full reconnect re-publishes every *unmuted* local track
/// (`LocalParticipant.republishAllTracks`), so a line that drops must have its
/// microphone muted, not merely forgotten.
struct RoomLinkReaction: Sendable, Equatable {
    /// Tell the UI Talk is off and forget the press.
    var releaseTalk = false
    /// Mute the local microphone track on this room.
    var silenceMicrophone = false
    /// LiveKit gave up; rebuild the room ourselves.
    var recover = false

    static func reaction(to link: RoomLinkState, isTalkWanted: Bool) -> RoomLinkReaction {
        switch link {
        case .reconnecting:
            RoomLinkReaction(releaseTalk: true, silenceMicrophone: true)
        case .disconnected:
            RoomLinkReaction(releaseTalk: true, silenceMicrophone: true, recover: true)
        case .connected:
            // Whatever the reconnect restored, a line nobody is pressing comes
            // back silent.
            RoomLinkReaction(silenceMicrophone: !isTalkWanted)
        case .connecting:
            RoomLinkReaction()
        }
    }
}

/// Something the transport learned on its own, without the UI asking.
enum IntercomTransportEvent: Sendable {
    case connectionStateChanged(ConnectionState)
    /// Everyone the transport can currently see on a channel, us included.
    case participantsChanged(channelID: UUID, participants: [ChannelParticipant])
    case remoteSpeakingChanged(channelID: UUID, isSpeaking: Bool)
    /// The server dropped our publish permission, or the local track died; the
    /// UI must release the Talk button.
    case talkStopped(channelID: UUID)
    case statistics(IntercomStatistics)
    /// The server says the configuration we hold is stale. Only a version
    /// travels: the REST endpoint stays the single source of truth, and a
    /// client that missed a message still converges on the next one.
    case configurationStale(version: Int)
}

/// A signaling and realtime-media implementation boundary.
///
/// `PreviewIntercomTransport` keeps the app runnable without a server;
/// `LiveKitIntercomTransport` is the production implementation. Neither is
/// visible to the UI or the domain model.
protocol IntercomTransport: Sendable {
    func connect(configuration: IntercomConfiguration) async throws
    func disconnect() async
    func setListening(_ enabled: Bool, channelID: UUID) async throws
    func setTalking(_ enabled: Bool, channelID: UUID) async throws
    /// Playout gain for one channel, 1.0 being unity. This is the operator's
    /// own level and is never overwritten by ducking.
    func setVolume(_ volume: Double, channelID: UUID) async throws
    /// Momentary multiplier applied on top of the operator's level. Kept
    /// separate so a duck can end without having to remember what the level was.
    func setDucking(_ multiplier: Double, channelID: UUID) async throws

    /// Kimondja a médiarétegnek, hogy az `AVAudioSession`-t más kezeli.
    ///
    /// Alapértelmezetten nem csinál semmit: csak a valódi LiveKit-átvitelnek
    /// van mit kikapcsolnia, az előnézeti átvitelnek és a teszt-álcáknak nincs.
    func setAudioSessionManagedExternally(_ externally: Bool) async
    /// Long-lived stream of transport-originated updates. Called once per
    /// connection lifetime by the view model.
    ///
    /// Must be `async`: an actor implementing this with a synchronous method
    /// silently fails to witness the requirement, and every caller then gets an
    /// empty stream instead of a compile error.
    func events() async -> AsyncStream<IntercomTransportEvent>

    /// The phone's network path changed under a live session.
    ///
    /// Called one at a time, newest path last (`NetworkChangeCoordinator`).
    /// Must never open a microphone: a reconnect restores lines, not Talk.
    func handleNetworkChange(_ change: NetworkPathChange) async
}

enum IntercomTransportError: LocalizedError {
    case invalidServerURL
    case notConnected
    case missingProduction
    case unknownChannel
    case notPermittedToTalk
    case realtime(message: String)
    case invalidServerResponse(reason: String)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL: "A szerver címe hibás."
        case .notConnected: "Nincs aktív kapcsolat a szerverrel."
        case .missingProduction: "Nincs kiválasztva produkció."
        case .unknownChannel: "Ismeretlen csatorna."
        case .notPermittedToTalk: "Ezen a csatornán nincs beszédjogosultságod."
        case let .realtime(message): message
        case let .invalidServerResponse(reason): "A szerver válasza értelmezhetetlen: \(reason)"

        }
    }
}


extension IntercomTransport {
    /// Aki nem nyúl a hang-munkamenethez, annak nincs mit elengednie.
    func setAudioSessionManagedExternally(_: Bool) async {}

    /// A transport without a network of its own (preview, test doubles) has
    /// nothing to reconnect.
    func handleNetworkChange(_: NetworkPathChange) async {}
}
