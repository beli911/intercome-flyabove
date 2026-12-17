import XCTest
@testable import FlyAboveIntercom

/// The pure rules behind a network handover: what counts as a change, what each
/// room should do about it, and how a burst of changes is run.
final class NetworkPathTests: XCTestCase {
    private let wifi = NetworkPathSnapshot(
        isSatisfied: true, interface: .wifi, interfaceName: "en0", gateways: ["192.168.1.1"]
    )
    private let otherWifi = NetworkPathSnapshot(
        isSatisfied: true, interface: .wifi, interfaceName: "en0", gateways: ["10.0.0.1"]
    )
    private let cellular = NetworkPathSnapshot(
        isSatisfied: true, interface: .cellular, interfaceName: "pdp_ip0", gateways: []
    )

    // MARK: - Transition

    func testFirstReadingIsABaselineNotAChange() {
        // NWPathMonitor reports the current path on start. Reading that as a
        // switch would restart ICE on every launch.
        XCTAssertNil(NetworkPathTransition.change(from: nil, to: wifi))
        XCTAssertNil(NetworkPathTransition.change(from: nil, to: .offline))
    }

    func testIdenticalReadingIsNotAChange() {
        XCTAssertNil(NetworkPathTransition.change(from: wifi, to: wifi))
        XCTAssertNil(NetworkPathTransition.change(from: .offline, to: .offline))
    }

    func testLosingThePathIsLost() {
        XCTAssertEqual(NetworkPathTransition.change(from: wifi, to: .offline), .lost)
    }

    func testPathComingBackIsRestoredWithItsKind() {
        XCTAssertEqual(NetworkPathTransition.change(from: .offline, to: cellular), .restored(.cellular))
    }

    func testWifiToCellularIsASwitch() {
        XCTAssertEqual(
            NetworkPathTransition.change(from: wifi, to: cellular),
            .switched(from: .wifi, to: .cellular)
        )
    }

    func testAnotherWifiNetworkIsASwitchToo() {
        // Same kind, same `en0`: only the gateway gives the new network away,
        // and the old candidate pair is just as dead.
        XCTAssertEqual(
            NetworkPathTransition.change(from: wifi, to: otherWifi),
            .switched(from: .wifi, to: .wifi)
        )
    }

    func testEventDetailNamesBothSides() {
        XCTAssertEqual(
            NetworkPathTransition.detail(for: .switched(from: .wifi, to: .cellular)),
            "Wi-Fi → mobil"
        )
        XCTAssertEqual(
            NetworkPathTransition.detail(for: .switched(from: .wifi, to: .wifi)),
            "Wi-Fi → másik Wi-Fi hálózat"
        )
        XCTAssertEqual(NetworkPathTransition.detail(for: .restored(.cellular)), "mobil")
        XCTAssertNil(NetworkPathTransition.detail(for: .lost))
    }

    // MARK: - Recovery plan

    func testALostPathPlansNothing() {
        // No route to reconnect over: every attempt now is one fewer later.
        let id = UUID()
        XCTAssertEqual(
            NetworkRecoveryPlan.actions(for: .lost, rooms: [id: .connected], wanted: [id], joining: []),
            [:]
        )
    }

    func testEachRoomGetsTheActionItsStateCallsFor() {
        let connected = UUID()
        let reconnecting = UUID()
        let connecting = UUID()
        let dropped = UUID()
        let parked = UUID() // wanted, no room: recovery left it in between
        let joining = UUID()

        let plan = NetworkRecoveryPlan.actions(
            for: .switched(from: .wifi, to: .cellular),
            rooms: [
                connected: .connected,
                reconnecting: .reconnecting,
                connecting: .connecting,
                dropped: .disconnected
            ],
            wanted: [connected, reconnecting, connecting, dropped, parked, joining],
            joining: [joining]
        )

        XCTAssertEqual(plan, [
            connected: .quickReconnect,
            reconnecting: .leaveToSDK,
            connecting: .leaveToSDK,
            dropped: .rejoinNow,
            parked: .rejoinNow,
            joining: .leaveToSDK
        ])
    }

    func testARoomNobodyWantsIsLeftAlone() {
        let unwanted = UUID()
        let plan = NetworkRecoveryPlan.actions(
            for: .restored(.wifi),
            rooms: [unwanted: .disconnected],
            wanted: [],
            joining: []
        )
        XCTAssertEqual(plan, [:])
    }

    // MARK: - Aggregation

    func testNoNetworkReadsAsOfflineWhateverTheRoomsSay() {
        XCTAssertEqual(
            ConnectionAggregation.state(from: [.reconnecting, .connected], isNetworkAvailable: false),
            .offline
        )
        XCTAssertEqual(
            ConnectionAggregation.state(from: [.disconnected], isNetworkAvailable: false),
            .offline
        )
    }

    func testNoNetworkAndNoRoomsIsStillDisconnected() {
        XCTAssertEqual(ConnectionAggregation.state(from: [], isNetworkAvailable: false), .disconnected)
    }

    func testAWantedLineWithoutARoomIsBeingRebuiltNotGone() {
        let healthy = UUID()
        let rebuilding = UUID()
        XCTAssertEqual(
            ConnectionAggregation.state(
                rooms: [healthy: .connected],
                wanted: [healthy, rebuilding],
                isNetworkAvailable: true
            ),
            .reconnecting
        )
    }

    func testTheOnlyLineBeingRebuiltOfflineKeepsTheSessionOffline() {
        // Recovery left the room and was parked before it could join again.
        // Without counting the wanted line this read as "no rooms", i.e.
        // `disconnected`, and the session would have ended under the operator.
        let only = UUID()
        XCTAssertEqual(
            ConnectionAggregation.state(rooms: [:], wanted: [only], isNetworkAvailable: false),
            .offline
        )
        XCTAssertEqual(
            ConnectionAggregation.state(rooms: [:], wanted: [only], isNetworkAvailable: true),
            .reconnecting
        )
    }

    func testALiveSessionWithNoLineIsConnectedNotDisconnected() {
        // A talk-only desk holds no room until Talk is pressed. `connect()`
        // reports it `connected`; the first path change used to report it
        // `disconnected`, which ended the session in the view model.
        XCTAssertEqual(
            ConnectionAggregation.state(rooms: [:], wanted: [], isNetworkAvailable: true),
            .connected
        )
        XCTAssertEqual(
            ConnectionAggregation.state(rooms: [:], wanted: [], isNetworkAvailable: false),
            .offline
        )
    }

    // MARK: - Room link reaction

    func testADroppingLineMutesTheMicrophoneNotJustTheButton() {
        // A full reconnect re-publishes every unmuted local track.
        for link in [RoomLinkState.reconnecting, .disconnected] {
            for talking in [true, false] {
                let reaction = RoomLinkReaction.reaction(to: link, isTalkWanted: talking)
                XCTAssertTrue(reaction.releaseTalk, "\(link)")
                XCTAssertTrue(reaction.silenceMicrophone, "\(link)")
            }
        }
    }

    func testOnlyAGivenUpLineIsRebuiltByUs() {
        XCTAssertTrue(RoomLinkReaction.reaction(to: .disconnected, isTalkWanted: false).recover)
        XCTAssertFalse(RoomLinkReaction.reaction(to: .reconnecting, isTalkWanted: false).recover)
        XCTAssertFalse(RoomLinkReaction.reaction(to: .connected, isTalkWanted: false).recover)
    }

    func testAReconnectedLineComesBackSilentUnlessSomeoneIsPressing() {
        XCTAssertEqual(
            RoomLinkReaction.reaction(to: .connected, isTalkWanted: false),
            RoomLinkReaction(silenceMicrophone: true)
        )
        // A press that landed meanwhile must not be muted under the finger.
        XCTAssertEqual(RoomLinkReaction.reaction(to: .connected, isTalkWanted: true), RoomLinkReaction())
        XCTAssertEqual(RoomLinkReaction.reaction(to: .connecting, isTalkWanted: false), RoomLinkReaction())
    }

    // MARK: - Interrupted recovery

    func testAJoinThatFailsAfterItsRecoveryWasParkedIsRestartedOnline() {
        XCTAssertTrue(NetworkRecoveryPlan.shouldRestartAfterInterruptedJoin(
            isWanted: true, hasSession: false, hasSuccessor: false, isNetworkAvailable: true
        ))
    }

    func testAnInterruptedJoinIsLeftAloneWhenSomethingElseCovers() {
        // Offline: the restored path plans `rejoinNow` for a line with no room.
        XCTAssertFalse(NetworkRecoveryPlan.shouldRestartAfterInterruptedJoin(
            isWanted: true, hasSession: false, hasSuccessor: false, isNetworkAvailable: false
        ))
        XCTAssertFalse(NetworkRecoveryPlan.shouldRestartAfterInterruptedJoin(
            isWanted: true, hasSession: false, hasSuccessor: true, isNetworkAvailable: true
        ))
        XCTAssertFalse(NetworkRecoveryPlan.shouldRestartAfterInterruptedJoin(
            isWanted: true, hasSession: true, hasSuccessor: false, isNetworkAvailable: true
        ))
        XCTAssertFalse(NetworkRecoveryPlan.shouldRestartAfterInterruptedJoin(
            isWanted: false, hasSession: false, hasSuccessor: false, isNetworkAvailable: true
        ))
    }

    func testOfflineHasItsOwnTitle() {
        XCTAssertEqual(ConnectionState.offline.title, "Nincs hálózat")
        XCTAssertNotEqual(ConnectionState.offline.title, ConnectionState.reconnecting.title)
    }

    // MARK: - Coordinator

    @MainActor
    func testABurstDuringAHandlerRunsOnceMoreWithTheNewestChange() async {
        let gate = Gate()
        let recorder = ChangeRecorder()
        let coordinator = NetworkChangeCoordinator { change in
            await recorder.record(change)
            if await recorder.count() == 1 { await gate.wait() }
        }

        coordinator.submit(.switched(from: .wifi, to: .cellular))
        await recorder.waitForCount(1)

        // Arrives while the first one is still inside the handler.
        coordinator.submit(.lost)
        coordinator.submit(.restored(.wifi))
        coordinator.submit(.switched(from: .wifi, to: .cellular))

        await gate.open()
        await coordinator.waitUntilIdle()

        let seen = await recorder.all()
        XCTAssertEqual(seen, [
            .switched(from: .wifi, to: .cellular),
            .switched(from: .wifi, to: .cellular)
        ])
        XCTAssertTrue(coordinator.isIdle)
    }

    @MainActor
    func testNeverRunsTwoHandlersAtOnce() async {
        let recorder = ChangeRecorder()
        let coordinator = NetworkChangeCoordinator { change in
            await recorder.enter()
            await recorder.record(change)
            await Task.yield()
            await recorder.leave()
        }

        for index in 0 ..< 50 {
            coordinator.submit(index.isMultiple(of: 2) ? .lost : .restored(.wifi))
            if index.isMultiple(of: 7) { await Task.yield() }
        }
        await coordinator.waitUntilIdle()

        let maximum = await recorder.maximumConcurrency()
        XCTAssertEqual(maximum, 1)
        // The last submission always runs: the path as it is now is the one
        // that matters.
        let last = await recorder.all().last
        XCTAssertEqual(last, .restored(.wifi))
    }
}

// MARK: - Doubles

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private actor ChangeRecorder {
    private var changes: [NetworkPathChange] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var running = 0
    private var maximum = 0

    func record(_ change: NetworkPathChange) {
        changes.append(change)
        let ready = countWaiters.filter { changes.count >= $0.0 }
        countWaiters.removeAll { changes.count >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
    }

    func count() -> Int { changes.count }
    func all() -> [NetworkPathChange] { changes }

    func waitForCount(_ count: Int) async {
        guard changes.count < count else { return }
        await withCheckedContinuation { countWaiters.append((count, $0)) }
    }

    func enter() {
        running += 1
        maximum = max(maximum, running)
    }

    func leave() { running -= 1 }
    func maximumConcurrency() -> Int { maximum }
}
