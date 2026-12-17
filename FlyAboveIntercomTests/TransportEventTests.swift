import XCTest
@testable import FlyAboveIntercom

/// Regression guard for a bug that cost real debugging time: the actor
/// implemented `events()` synchronously, so it never witnessed the protocol's
/// `async` requirement. Callers silently got the extension's empty stream
/// instead, and the view model received no transport events at all.
///
/// The extension default is gone now, which turns the same mistake into a
/// compile error — this test covers the runtime half of the contract.
final class TransportEventTests: XCTestCase {
    func testLiveKitTransportDeliversItsOwnEvents() async throws {
        // No server needed: `disconnect()` emits unconditionally.
        let api = HTTPIntercomAPI(baseURL: URL(string: "http://127.0.0.1:1/")!)
        let auth = AuthService(api: api, store: InMemoryTokenStore(), deviceName: "Teszt")
        let transport = LiveKitIntercomTransport(api: api, auth: auth)

        let stream = await transport.events()
        let received = Task { () -> IntercomTransportEvent? in
            for await event in stream { return event }
            return nil
        }

        await transport.disconnect()

        let event = await received.value
        guard case .connectionStateChanged(.disconnected)? = event else {
            return XCTFail("Nem érkezett esemény: \(String(describing: event))")
        }
    }

    func testPreviewTransportDeliversItsOwnEvents() async throws {
        let transport = PreviewIntercomTransport()
        let stream = await transport.events()
        let received = Task { () -> IntercomTransportEvent? in
            for await event in stream { return event }
            return nil
        }

        await transport.disconnect()

        let event = await received.value
        guard case .connectionStateChanged(.disconnected)? = event else {
            return XCTFail("Nem érkezett esemény: \(String(describing: event))")
        }
    }
}

/// Grants arrive from the network, so the code that indexes them has to treat a
/// malformed response as an error rather than as an impossibility.
final class GrantIndexingTests: XCTestCase {
    private func grant(channel: UUID, canPublish: Bool = true) -> RealtimeGrant {
        RealtimeGrant(
            channelId: channel,
            roomName: "p_x.c_\(channel.uuidString.lowercased())",
            token: "token",
            expiresAt: Date().addingTimeInterval(3600),
            canPublish: canPublish,
            canSubscribe: true
        )
    }

    func testDistinctChannelsAreIndexed() throws {
        let first = UUID()
        let second = UUID()
        let indexed = try LiveKitIntercomTransport.grantsByChannel([
            grant(channel: first), grant(channel: second)
        ])
        XCTAssertEqual(indexed.count, 2)
        XCTAssertEqual(indexed[first]?.channelId, first)
    }

    func testARepeatedChannelIsAReadableErrorNotATrap() {
        let channel = UUID()
        // Two grants for one channel differ in what they permit, so silently
        // keeping the last one would make publish rights depend on response
        // order.
        XCTAssertThrowsError(
            try LiveKitIntercomTransport.grantsByChannel([
                grant(channel: channel, canPublish: false),
                grant(channel: channel, canPublish: true)
            ])
        ) { error in
            guard case IntercomTransportError.invalidServerResponse = error else {
                return XCTFail("Nem a várt hiba: \(error)")
            }
        }
    }
}

/// The production transport against a fake API and a realtime URL nothing
/// listens on. No LiveKit server is needed: every join fails fast with a
/// refused connection, which is exactly the case these tests are about.
final class LiveKitTransportNetworkChangeTests: XCTestCase {
    private let listenChannel = UUID()
    private let talkChannel = UUID()

    private func makeTransport() async throws -> (LiveKitIntercomTransport, CountingRealtimeAPI, EventCollector) {
        let api = CountingRealtimeAPI(channels: [listenChannel, talkChannel])
        let store = InMemoryTokenStore(tokens: AuthTokens(
            accessToken: "access",
            refreshToken: "refresh",
            accessTokenExpiresAt: Date().addingTimeInterval(3600)
        ))
        let auth = AuthService(api: api, store: store, deviceName: "Teszt")
        let transport = LiveKitIntercomTransport(api: api, auth: auth)
        let collector = EventCollector()
        let stream = await transport.events()
        Task { for await event in stream { await collector.append(event) } }

        // Nothing listened to: `connect` joins no room and succeeds.
        try await transport.connect(configuration: IntercomConfiguration(
            displayName: "Teszt",
            productionID: UUID(),
            serverURL: nil,
            channels: [
                IntercomChannel(id: listenChannel, name: "A", detail: "", colorHex: "#fff", isListening: false),
                IntercomChannel(id: talkChannel, name: "B", detail: "", colorHex: "#fff", isListening: false)
            ]
        ))
        return (transport, api, collector)
    }

    func testAFailedListenIsNotRejoinedByTheNextNetworkChange() async throws {
        let (transport, api, collector) = try await makeTransport()

        do {
            try await transport.setListening(true, channelID: listenChannel)
            return XCTFail("A semmire mutató címhez nem szabadna csatlakozni.")
        } catch {}
        let callsAfterFailure = await api.tokenCalls()

        await transport.handleNetworkChange(.switched(from: .wifi, to: .cellular))
        // A recovery started with `immediately` re-mints the grant before
        // anything else, without sleeping first.
        try await Task.sleep(for: .milliseconds(500))

        let calls = await api.tokenCalls()
        XCTAssertEqual(calls, callsAfterFailure, "A kikapcsoltnak latszo vonalra ujra csatlakozott.")
        let state = await collector.lastConnectionState()
        XCTAssertEqual(state, .connected)
        await transport.disconnect()
    }

    func testAFailedTalkDoesNotHoldTheSessionInReconnecting() async throws {
        let (transport, api, collector) = try await makeTransport()

        do {
            try await transport.setTalking(true, channelID: talkChannel)
            return XCTFail("A semmire mutató címhez nem szabadna csatlakozni.")
        } catch {}
        let callsAfterFailure = await api.tokenCalls()

        await transport.handleNetworkChange(.switched(from: .wifi, to: .cellular))
        try await Task.sleep(for: .milliseconds(500))

        let state = await collector.lastConnectionState()
        XCTAssertEqual(state, .connected, "Egy elbukott Talk miatt a munkamenet beragadt.")
        let calls = await api.tokenCalls()
        XCTAssertEqual(calls, callsAfterFailure)
        await transport.disconnect()
    }

    func testAPathChangeWithNoJoinedLineKeepsTheSessionUp() async throws {
        let (transport, _, collector) = try await makeTransport()

        await transport.handleNetworkChange(.lost)
        var state = await collector.lastConnectionState()
        XCTAssertEqual(state, .offline)

        await transport.handleNetworkChange(.restored(.cellular))
        state = await collector.lastConnectionState()
        XCTAssertEqual(state, .connected)

        await transport.handleNetworkChange(.switched(from: .cellular, to: .wifi))
        state = await collector.lastConnectionState()
        XCTAssertEqual(state, .connected)
        await transport.disconnect()
    }

    func testReleasingTalkWithNoRoomIsNotAnError() async throws {
        let (transport, _, _) = try await makeTransport()
        // No room, no published microphone. A throw here would trip the view
        // model's fail-safe disconnect.
        try await transport.setTalking(false, channelID: talkChannel)
        await transport.disconnect()
    }
}

private actor EventCollector {
    private var events: [IntercomTransportEvent] = []

    func append(_ event: IntercomTransportEvent) { events.append(event) }

    /// Waits briefly for delivery: the stream hops through a task.
    func lastConnectionState() async -> ConnectionState? {
        try? await Task.sleep(for: .milliseconds(50))
        for event in events.reversed() {
            if case let .connectionStateChanged(state) = event { return state }
        }
        return nil
    }
}

private actor CountingRealtimeAPI: IntercomAPI {
    private let channels: [UUID]
    private var realtimeCalls = 0

    init(channels: [UUID]) { self.channels = channels }

    func tokenCalls() -> Int { realtimeCalls }

    func realtimeTokens(
        productionID _: UUID,
        channelIDs _: [UUID],
        accessToken _: String
    ) async throws -> RealtimeTokensResponse {
        realtimeCalls += 1
        return RealtimeTokensResponse(
            // Port 1: nothing listens, the connect is refused at once.
            url: URL(string: "ws://127.0.0.1:1")!,
            grants: channels.map {
                RealtimeGrant(
                    channelId: $0,
                    roomName: "r_\($0.uuidString)",
                    token: "token",
                    expiresAt: Date().addingTimeInterval(3600),
                    canPublish: true,
                    canSubscribe: true
                )
            }
        )
    }

    func login(email _: String, password _: String, deviceName _: String) async throws -> AuthSessionResponse {
        throw APIError.unauthorized(code: nil, message: nil)
    }

    func refresh(refreshToken _: String) async throws -> AuthSessionResponse {
        throw APIError.unauthorized(code: nil, message: nil)
    }

    func logout(accessToken _: String) async throws {}
    func productions(accessToken _: String) async throws -> [ProductionSummary] { [] }
    func channels(productionID _: UUID, accessToken _: String) async throws -> [ChannelDescriptor] { [] }
    func crew(productionID _: UUID, accessToken _: String) async throws -> [CrewMemberDescriptor] { [] }

    func invitePreview(code _: String, accessToken _: String) async throws -> InvitePreview {
        throw APIError.http(status: 404, code: "invite_not_found", message: nil)
    }

    func redeemInvite(code _: String, accessToken _: String) async throws -> ProductionSummary {
        throw APIError.http(status: 404, code: "invite_not_found", message: nil)
    }

    func startPrivateCall(productionID _: UUID, peerID _: UUID, accessToken _: String) async throws -> ChannelDescriptor {
        throw APIError.http(status: 404, code: "not_found", message: nil)
    }

    func endPrivateCall(productionID _: UUID, channelID _: UUID, accessToken _: String) async throws {}
}
