import XCTest
@testable import FlyAboveIntercom

@MainActor
final class IntercomViewModelTests: XCTestCase {
    // MARK: - Connection

    func testConnectTransitionsToConnected() async {
        let transport = TransportSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(transport: transport, audioSession: audio)

        await subject.connect()

        XCTAssertEqual(subject.connectionState, .connected)
        let didConnect = await transport.connectedValue()
        let didActivate = await audio.activatedValue()
        XCTAssertTrue(didConnect)
        XCTAssertTrue(didActivate)
    }

    func testConnectingDoesNotAskForTheMicrophone() async {
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(transport: TransportSpy(), audioSession: audio)

        await subject.connect()

        // Listening needs no microphone, so nothing should be asked for yet.
        let asked = await audio.permissionRequestCount()
        XCTAssertEqual(asked, 0)
        XCTAssertNil(subject.isMicrophoneGranted)
        let recordingModes = await audio.activateRecordingModes()
        XCTAssertEqual(recordingModes, [false])
    }

    func testDeniedMicrophoneStillAllowsListening() async {
        let transport = TransportSpy()
        let audio = AudioSessionSpy(permissionGranted: false)
        let subject = IntercomViewModel(transport: transport, audioSession: audio)

        await subject.connect()

        // A listen-only operator who refuses the microphone must still get on
        // the line — refusing it is not a reason to lock them out of the show.
        XCTAssertTrue(subject.isConnected)
        let didConnect = await transport.connectedValue()
        XCTAssertTrue(didConnect)
    }

    func testDeniedMicrophoneBlocksTalkWithAMessage() async {
        let transport = TransportSpy()
        let audio = AudioSessionSpy(permissionGranted: false)
        let subject = IntercomViewModel(transport: transport, audioSession: audio)
        await subject.connect()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        await subject.setTalking(true, channelID: channelID)

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        XCTAssertEqual(subject.isMicrophoneGranted, false)
        XCTAssertNotNil(subject.errorMessage)
        let talkCalls = await transport.talkCallsValue()
        XCTAssertTrue(talkCalls.isEmpty, "Engedély nélkül nem szabad publikálni.")
    }

    func testMicrophoneIsAskedForOnceOnFirstTalk() async {
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(transport: TransportSpy(), audioSession: audio)
        await subject.connect()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        await subject.setTalking(true, channelID: channelID)
        await subject.setTalking(false, channelID: channelID)
        await subject.setTalking(true, channelID: channelID)

        let asked = await audio.permissionRequestCount()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(subject.isMicrophoneGranted, true)
        // Playback-only for listening, then the record category once we speak.
        let recordingModes = await audio.activateRecordingModes()
        XCTAssertEqual(recordingModes, [false, true])
    }

    func testDisconnectStopsAllTalkChannels() async {
        let (subject, _, _) = await makeConnectedSubject()
        let firstID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: firstID)

        await subject.disconnect()

        XCTAssertEqual(subject.connectionState, .disconnected)
        XCTAssertTrue(subject.configuration.channels.allSatisfy { !$0.isTalking })
    }

    // MARK: - Transport events

    func testTalkStoppedEventReleasesTalkState() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: channelID)
        XCTAssertEqual(subject.activeTalkChannelCount, 1)

        // The server revoked publish, or the reconnect dropped the track.
        await transport.emit(.talkStopped(channelID: channelID))

        await waitUntil { subject.activeTalkChannelCount == 0 }
    }

    func testReconnectingEventIsReflected() async {
        let (subject, transport, _) = await makeConnectedSubject()

        await transport.emit(.connectionStateChanged(.reconnecting))

        await waitUntil { subject.connectionState == .reconnecting }
    }

    func testStatisticsEventIsPublished() async {
        let (subject, transport, _) = await makeConnectedSubject()

        await transport.emit(.statistics(IntercomStatistics(
            roundTripTimeMilliseconds: 42.4,
            availableOutgoingBitrateKbps: 300,
            availableIncomingBitrateKbps: 250,
            updatedAt: Date(timeIntervalSince1970: 1)
        )))

        await waitUntil { subject.statistics?.roundTripDescription == "RTT 42 ms" }
    }

    func testParticipantAndSpeakingEventsUpdateChannel() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        await transport.emit(.participantsChanged(
            channelID: channelID,
            participants: (0 ..< 7).map {
                ChannelParticipant(
                    id: "user-\($0)",
                    displayName: "Teszt \($0)",
                    isSpeaking: false,
                    quality: .good
                )
            }
        ))
        await transport.emit(.remoteSpeakingChanged(channelID: channelID, isSpeaking: true))

        await waitUntil {
            subject.configuration.channels[0].participantCount == 7
                && subject.configuration.channels[0].isRemoteSpeaking
        }
    }

    func testLateConnectedEventDoesNotResurrectADisconnectedSession() async {
        let (subject, transport, _) = await makeConnectedSubject()
        await subject.disconnect()
        XCTAssertEqual(subject.connectionState, .disconnected)

        // A LiveKit delegate callback that was already in flight when the user
        // hit disconnect. It must not light the UI back up.
        await transport.emit(.connectionStateChanged(.connected))

        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(subject.connectionState, .disconnected)
    }

    func testLateParticipantEventIsIgnoredAfterDisconnect() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.disconnect()

        await transport.emit(.participantsChanged(
            channelID: channelID,
            participants: [
                ChannelParticipant(id: "x", displayName: "X", isSpeaking: false, quality: .good)
            ]
        ))

        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(subject.configuration.channels[0].participants.isEmpty)
    }

    func testReleaseDuringAnInFlightPressStillEndsWithTheMicrophoneOff() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        // Hold the transport inside the "start talking" call, then release the
        // button while it is genuinely still in there. Deterministic: the test
        // waits for the call to be in flight instead of hoping for a schedule.
        await transport.blockNextTalkCall()
        subject.requestTalking(true, channelID: channelID)
        let entered = await transport.waitUntilBlocked()
        XCTAssertTrue(entered, "A transport hívás nem indult el.")

        subject.requestTalking(false, channelID: channelID)

        await transport.unblock()
        await subject.waitForTalkWorkToSettle()

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        let calls = await transport.talkCallsValue()
        XCTAssertEqual(
            calls.last?.enabled,
            false,
            "A mikrofon bekapcsolva maradt a felengedés után: \(calls)"
        )
    }

    func testRepeatedPressReleaseAlwaysEndsWithTheMicrophoneOff() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        for _ in 0 ..< 50 {
            subject.requestTalking(true, channelID: channelID)
            subject.requestTalking(false, channelID: channelID)
        }
        await subject.waitForTalkWorkToSettle()

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        let calls = await transport.talkCallsValue()
        XCTAssertNotEqual(calls.last?.enabled, true)
    }

    func testRedundantRequestsAreNotSentTwice() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        subject.requestTalking(true, channelID: channelID)
        subject.requestTalking(true, channelID: channelID)
        subject.requestTalking(true, channelID: channelID)
        await subject.waitForTalkWorkToSettle()

        let calls = await transport.talkCallsValue()
        XCTAssertEqual(calls.filter(\.enabled).count, 1)
    }

    func testReleaseDuringThePermissionPromptNeverOpensTheMicrophone() async {
        let transport = TransportSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(transport: transport, audioSession: audio)
        await subject.connect()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        // Hold the system permission prompt open, press, then let go while it is
        // still up. Granting afterwards must not open a microphone the user is
        // no longer asking for.
        await audio.blockNextPermissionRequest()
        subject.requestTalking(true, channelID: channelID)
        let prompting = await audio.waitUntilPrompting()
        XCTAssertTrue(prompting, "Az engedélykérés nem indult el.")

        subject.requestTalking(false, channelID: channelID)
        await audio.unblockPermissionRequest()
        await subject.waitForTalkWorkToSettle()

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        let calls = await transport.talkCallsValue()
        XCTAssertTrue(
            calls.filter(\.enabled).isEmpty,
            "A mikrofon elindult, pedig a gombot már elengedték: \(calls)"
        )
    }

    func testTalkAllAsksForTheMicrophoneOnlyOnce() async {
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(transport: TransportSpy(), audioSession: audio)
        await subject.connect()

        subject.requestTalkingOnAllChannels(true)
        await subject.waitForTalkWorkToSettle()

        // Three channels, one prompt and one session activation.
        let asked = await audio.permissionRequestCount()
        XCTAssertEqual(asked, 1)
        let recordingModes = await audio.activateRecordingModes()
        XCTAssertEqual(recordingModes, [false, true])
    }

    func testSwitchingTalkModeReleasesAnOpenLatch() async {
        let (subject, transport, _) = await makeConnectedSubject()
        subject.talkMode = .latch
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        subject.requestTalking(true, channelID: channelID)
        await subject.waitForTalkWorkToSettle()
        XCTAssertEqual(subject.activeTalkChannelCount, 1)

        subject.talkMode = .momentary
        await subject.waitForTalkWorkToSettle()

        // Momentary has no button holding it open, so the latch must not survive
        // the switch.
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        let calls = await transport.talkCallsValue()
        XCTAssertEqual(calls.last?.enabled, false)
    }

    func testConnectIsIgnoredWhileReconnecting() async {
        let (subject, transport, _) = await makeConnectedSubject()
        await transport.emit(.connectionStateChanged(.reconnecting))
        await waitUntil { subject.connectionState == .reconnecting }
        let connectsBefore = await transport.connectCount()

        await subject.connect()

        // A second connect on a live transport would mint new grants alongside
        // the existing sessions.
        let connectsAfter = await transport.connectCount()
        XCTAssertEqual(connectsAfter, connectsBefore)
        XCTAssertEqual(subject.connectionState, .reconnecting)
    }

    func testAMicrophoneThatWillNotStopForcesTheSessionDown() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: channelID)
        XCTAssertEqual(subject.activeTalkChannelCount, 1)

        await transport.failTalkCalls(enabling: false, disabling: true)
        await subject.setTalking(false, channelID: channelID)

        // The stop failed, so the microphone's real state is unknown. Recording
        // it as "off" and carrying on would leave an open microphone that
        // nothing on screen reveals.
        XCTAssertEqual(subject.connectionState, .disconnected)
        let disconnects = await transport.disconnectCount()
        XCTAssertEqual(disconnects, 1)
        XCTAssertNotNil(subject.errorMessage)
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
    }

    func testAMicrophoneThatWillNotStartKeepsTheSession() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        await transport.failTalkCalls(enabling: true, disabling: false)
        await subject.setTalking(true, channelID: channelID)

        // Failing to open transmits nothing, so there is nothing to protect
        // against: report it and stay on the line.
        XCTAssertEqual(subject.connectionState, .connected)
        let disconnects = await transport.disconnectCount()
        XCTAssertEqual(disconnects, 0)
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        XCTAssertNotNil(subject.errorMessage)
    }

    func testDisconnectDuringThePermissionPromptDoesNotArmRecording() async {
        let transport = TransportSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(transport: transport, audioSession: audio)
        await subject.connect()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)

        await audio.blockNextPermissionRequest()
        subject.requestTalking(true, channelID: channelID)
        let prompting = await audio.waitUntilPrompting()
        XCTAssertTrue(prompting)

        // The user hangs up while the system prompt is still on screen, then
        // taps Allow. The disconnect runs concurrently on purpose: awaiting it
        // first would block on the still-suspended worker and burn the whole
        // settle timeout on every run.
        async let disconnecting: Void = subject.disconnect()
        try? await Task.sleep(for: .milliseconds(30))
        await audio.unblockPermissionRequest()
        await disconnecting
        await subject.waitForTalkWorkToSettle()

        // Only the playback session from `connect` may have been activated;
        // arming a recording session for a session that is gone would leave the
        // microphone indicator on with nothing behind it.
        let recordingModes = await audio.activateRecordingModes()
        XCTAssertEqual(recordingModes, [false])
        XCTAssertEqual(subject.connectionState, .disconnected)
    }

    func testLeavingTheForegroundReleasesTalk() async {
        let (subject, transport, _) = await makeConnectedSubject()
        subject.talkMode = .latch
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        subject.requestTalking(true, channelID: channelID)
        await subject.waitForTalkWorkToSettle()
        XCTAssertEqual(subject.activeTalkChannelCount, 1)

        await subject.handleSceneActivation(isActive: false)

        // Nothing on a background screen can close a latched microphone.
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        let calls = await transport.talkCallsValue()
        XCTAssertEqual(calls.last?.enabled, false)
    }

    func testAFailedStopDoesNotLeaveOtherChannelWorkersRunning() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let first = try! XCTUnwrap(subject.configuration.channels.first?.id)
        let second = try! XCTUnwrap(subject.configuration.channels.dropFirst().first?.id)

        subject.requestTalking(true, channelID: first)
        subject.requestTalking(true, channelID: second)
        await subject.waitForTalkWorkToSettle()
        XCTAssertEqual(subject.activeTalkChannelCount, 2)

        // Hold the second channel's stop in flight while the first one fails.
        // The fail-safe tears the session down; the late worker must not write
        // into it afterwards, nor block the next session's first Talk.
        await transport.failTalkCalls(enabling: false, disabling: true)
        await transport.blockNextTalkCall()
        subject.requestTalking(false, channelID: second)
        let blocked = await transport.waitUntilBlocked()
        XCTAssertTrue(blocked)

        // Not `setTalking`: that waits for every worker, including the one this
        // test is deliberately holding, and would burn the settle timeout.
        subject.requestTalking(false, channelID: first)
        await waitUntil { subject.connectionState == .disconnected }

        await transport.unblock()
        await subject.waitForTalkWorkToSettle()

        // The late worker belongs to a session that no longer exists. Without
        // that binding its own stop also fails, and it tears the transport down
        // a second time — for a session already gone.
        let disconnects = await transport.disconnectCount()
        XCTAssertEqual(disconnects, 1, "Egy elavult worker másodszor is bontott.")

        // A new session must be able to talk immediately: a leftover worker
        // entry from the dead session would silently swallow the request.
        await transport.failTalkCalls(enabling: false, disabling: false)
        await subject.connect()
        XCTAssertEqual(subject.connectionState, .connected)
        await subject.setTalking(true, channelID: second)
        XCTAssertEqual(subject.activeTalkChannelCount, 1)
    }

    // MARK: - Configuration pushed by the server

    private func descriptor(
        _ channel: IntercomChannel,
        canTalk: Bool? = nil,
        canListen: Bool? = nil,
        name: String? = nil
    ) -> ChannelDescriptor {
        ChannelDescriptor(
            id: channel.id,
            name: name ?? channel.name,
            detail: channel.detail,
            colorHex: channel.colorHex,
            canTalk: canTalk ?? channel.canTalk,
            canListen: canListen ?? channel.canListen,
            defaultListening: channel.isListening,
            participantCount: channel.participantCount,
            role: .line,
            duckDecibels: 12,
            isPrivate: false
        )
    }

    func testRevokedTalkSilencesAMicrophoneThatIsOpen() async {
        let (subject, transport, _) = await makeConnectedSubject()
        subject.talkMode = .latch
        let channel = subject.configuration.channels[0]
        subject.requestTalking(true, channelID: channel.id)
        await subject.waitForTalkWorkToSettle()
        XCTAssertEqual(subject.activeTalkChannelCount, 1)

        // The production takes the line away while the microphone is open.
        // This is the case the whole push mechanism exists for.
        await subject.applyUpdatedChannels([
            descriptor(channel, canTalk: false),
            descriptor(subject.configuration.channels[1]),
            descriptor(subject.configuration.channels[2])
        ])

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        XCTAssertFalse(subject.configuration.channels[0].canTalk)
        let calls = await transport.talkCallsValue()
        XCTAssertEqual(calls.last?.enabled, false)
    }

    func testRevokedListenLeavesTheChannel() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let channel = subject.configuration.channels[0]
        XCTAssertTrue(channel.isListening)

        await subject.applyUpdatedChannels([
            descriptor(channel, canListen: false),
            descriptor(subject.configuration.channels[1]),
            descriptor(subject.configuration.channels[2])
        ])

        XCTAssertFalse(subject.configuration.channels[0].isListening)
        let calls = await transport.listenCallsValue()
        XCTAssertEqual(calls.last?.enabled, false)
    }

    func testARenamedChannelKeepsTheOperatorsOwnSettings() async {
        let (subject, _, _) = await makeConnectedSubject()
        let channel = subject.configuration.channels[2]
        XCTAssertFalse(channel.isListening)
        await subject.setVolume(0.5, channelID: channel.id)

        await subject.applyUpdatedChannels([
            descriptor(subject.configuration.channels[0]),
            descriptor(subject.configuration.channels[1]),
            descriptor(channel, name: "Rendező 2")
        ])

        // The server owns the name; Listen state and level belong to the
        // operator and must survive a rename.
        XCTAssertEqual(subject.configuration.channels[2].name, "Rendező 2")
        XCTAssertFalse(subject.configuration.channels[2].isListening)
        XCTAssertEqual(subject.configuration.channels[2].volume, 0.5)
    }

    func testADuplicateChannelInTheResponseIsRefusedNotFatal() async {
        let (subject, _, _) = await makeConnectedSubject()
        let channels = subject.configuration.channels
        let originalName = channels[0].name

        // The server names one channel twice. This used to trap in
        // `Dictionary(uniqueKeysWithValues:)` — a malformed response taking the
        // app off the air, mid-broadcast, with no diagnosis.
        await subject.applyUpdatedChannels([
            descriptor(channels[0], name: "Első"),
            descriptor(channels[0], name: "Második"),
            descriptor(channels[1]),
            descriptor(channels[2])
        ])

        // Nothing is applied: which of the two copies won would otherwise
        // depend on the order the server happened to send them in.
        XCTAssertEqual(subject.configuration.channels.count, channels.count)
        XCTAssertEqual(subject.configuration.channels[0].name, originalName)
        XCTAssertTrue(
            subject.events.entries.contains { $0.code == .invalidServerResponse },
            "A hibás választ nem naplózta, így senki nem tudja, mi történt."
        )
    }

    func testANewChannelFollowsTheServersDefault() async {
        let (subject, _, _) = await makeConnectedSubject()
        let newChannel = ChannelDescriptor(
            id: UUID(),
            name: "Hang",
            detail: "FOH",
            colorHex: "4FD6D2",
            canTalk: true,
            canListen: true,
            defaultListening: true,
            participantCount: 0,
            role: .line,
            duckDecibels: 12,
            isPrivate: false
        )

        await subject.applyUpdatedChannels(
            subject.configuration.channels.map { descriptor($0) } + [newChannel]
        )

        XCTAssertEqual(subject.configuration.channels.count, 4)
        // Granting access mid-show is the production saying "you need to hear
        // this", and the descriptor has to mean the same thing here as it does
        // at launch.
        XCTAssertTrue(subject.configuration.channels[3].isListening)
        XCTAssertEqual(subject.configuration.channels[3].name, "Hang")
    }

    func testANewChannelTheServerWantsMutedStaysMuted() async {
        let (subject, _, _) = await makeConnectedSubject()
        let quiet = ChannelDescriptor(
            id: UUID(),
            name: "Archív",
            detail: "Nem élő",
            colorHex: "B36BFF",
            canTalk: false,
            canListen: true,
            defaultListening: false,
            participantCount: 0,
            role: .line,
            duckDecibels: 12,
            isPrivate: false
        )

        await subject.applyUpdatedChannels(
            subject.configuration.channels.map { descriptor($0) } + [quiet]
        )

        XCTAssertFalse(subject.configuration.channels[3].isListening)
    }

    func testARemovedChannelDisappearsAndIsLeft() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let removed = subject.configuration.channels[0]

        await subject.applyUpdatedChannels([
            descriptor(subject.configuration.channels[1]),
            descriptor(subject.configuration.channels[2])
        ])

        XCTAssertEqual(subject.configuration.channels.count, 2)
        XCTAssertFalse(subject.configuration.channels.contains { $0.id == removed.id })
        let calls = await transport.listenCallsValue()
        XCTAssertTrue(calls.contains { $0.channelID == removed.id && !$0.enabled })
    }

    func testAStaleConfigurationEventReachesTheOwner() async {
        let (subject, transport, _) = await makeConnectedSubject()
        let versions = VersionRecorder()
        subject.onConfigurationStale = { version in await versions.record(version) }

        await transport.emit(.configurationStale(version: 7))

        await waitUntilAsync { await versions.values() == [7] }
    }

    // MARK: - Audio session events

    func testInterruptionStopsTalkingEverywhere() async {
        let (subject, transport, audio) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: channelID)

        // An incoming call takes the microphone: the user must never be shown
        // as on air while nothing is transmitted.
        await audio.emit(.interruptionBegan)

        // Wait on the transport, not on the optimistic UI flag: the view model
        // clears `isTalking` before the call goes out, so asserting on the flag
        // races the worker that actually closes the microphone.
        await waitUntilAsync { await transport.talkCallsValue().last?.enabled == false }
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
    }

    func testHeadsetDisconnectStopsTalking() async {
        let (subject, _, audio) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: channelID)

        await audio.emit(.routeChanged(reason: .deviceDisconnected, outputName: "Speaker"))

        // Falling back to the built-in mic and speaker on a live set means
        // feedback, so Talk is released rather than rerouted.
        await waitUntil { subject.activeTalkChannelCount == 0 }
        await waitUntil { subject.audioRouteName == "Speaker" }
    }

    func testHeadsetConnectKeepsTalking() async {
        let (subject, _, audio) = await makeConnectedSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: channelID)

        await audio.emit(.routeChanged(reason: .deviceConnected, outputName: "AirPods Pro"))

        await waitUntil { subject.audioRouteName == "AirPods Pro" }
        XCTAssertEqual(subject.activeTalkChannelCount, 1)
    }

    func testMediaServicesResetDisconnects() async {
        let (subject, _, audio) = await makeConnectedSubject()

        await audio.emit(.mediaServicesWereReset)

        await waitUntil { subject.connectionState == .disconnected }
        XCTAssertNotNil(subject.errorMessage)
    }

    // MARK: - Permissions

    func testTalkIsRefusedWithoutPermission() async {
        let configuration = IntercomConfiguration(
            displayName: "Teszt",
            productionID: UUID(),
            serverURL: URL(string: "wss://example.invalid"),
            channels: [
                IntercomChannel(name: "Program", detail: "Csak hallgatás", colorHex: "5B8CFF", canTalk: false)
            ]
        )
        let transport = TransportSpy()
        let subject = IntercomViewModel(
            configuration: configuration,
            transport: transport,
            audioSession: AudioSessionSpy(permissionGranted: true)
        )
        await subject.connect()

        await subject.setTalking(true, channelID: configuration.channels[0].id)

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        XCTAssertNotNil(subject.errorMessage)
        let talkCalls = await transport.talkCallsValue()
        XCTAssertTrue(talkCalls.isEmpty)
    }

    func testListenToggleIsRefusedWithoutPermission() async {
        let configuration = IntercomConfiguration(
            displayName: "Teszt",
            productionID: UUID(),
            serverURL: URL(string: "wss://example.invalid"),
            channels: [
                IntercomChannel(
                    name: "Rendező",
                    detail: "Zárt vonal",
                    colorHex: "F59E0B",
                    isListening: false,
                    canListen: false
                )
            ]
        )
        let transport = TransportSpy()
        let subject = IntercomViewModel(
            configuration: configuration,
            transport: transport,
            audioSession: AudioSessionSpy(permissionGranted: true)
        )
        await subject.connect()

        await subject.toggleListening(channelID: configuration.channels[0].id)

        XCTAssertFalse(subject.configuration.channels[0].isListening)
    }

    // MARK: - Background line (Push to Talk)

    func testConnectingHandsOneLineToTheSystem() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )

        await subject.connect()

        await waitUntil { ptt.joined.count == 1 }
        // The demo desk has no director line, so the first line the operator is
        // already listening to is the one that survives a locked screen.
        XCTAssertEqual(ptt.joined.first?.name, "Mindenki")
        XCTAssertEqual(subject.backgroundLine?.basis, .listenedLine)
    }

    func testDisconnectingGivesTheLineBack() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }

        await subject.disconnect()

        // A Push to Talk control left on the lock screen of a phone that is no
        // longer connected would invite an operator to talk into nothing.
        XCTAssertEqual(ptt.leaveCount, 1)
        XCTAssertNil(subject.backgroundLine)
    }

    func testSystemTransmissionOpensAndClosesTheLine() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }
        let line = try! XCTUnwrap(subject.backgroundLine?.channelID)

        await ptt.emit(.beganTransmitting(channelID: line, fromAccessoryButton: true))
        await waitUntil { subject.activeTalkChannelCount == 1 }

        await ptt.emit(.endedTransmitting(channelID: line))
        await waitUntil { subject.activeTalkChannelCount == 0 }
    }

    func testTheSystemHeldLineSurvivesLeavingTheForeground() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }
        let line = try! XCTUnwrap(subject.backgroundLine?.channelID)
        let other = try! XCTUnwrap(subject.configuration.channels.first { $0.id != line }?.id)

        // One line opened by the system, one opened in the app.
        await ptt.emit(.beganTransmitting(channelID: line, fromAccessoryButton: true))
        await waitUntil { subject.activeTalkChannelCount == 1 }
        await subject.setTalking(true, channelID: other)
        XCTAssertEqual(subject.activeTalkChannelCount, 2)

        await subject.handleSceneActivation(isActive: false)

        // Exactly the point of the feature: the pocket keeps the system-held
        // line, and only the line with no visible stop control is closed.
        XCTAssertEqual(subject.activeTalkChannelCount, 1)
        XCTAssertTrue(subject.configuration.channels.first { $0.id == line }?.isTalking == true)
        XCTAssertTrue(subject.configuration.channels.first { $0.id == other }?.isTalking == false)
        XCTAssertEqual(subject.connectionState, .connected, "a fail-safe nem sülhet el a működő funkcióra")
    }

    func testAnAppOpenedBackgroundLineIsStillClosedOnLeavingTheForeground() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }
        let line = try! XCTUnwrap(subject.backgroundLine?.channelID)

        // Opened in the app, not by the system: nothing on a background screen
        // can close it, so the old rule still applies.
        await subject.setTalking(true, channelID: line)
        await subject.handleSceneActivation(isActive: false)

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
    }

    func testWithoutPushToTalkNothingChanges() async {
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true)
        )
        await subject.connect()
        let line = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: line)

        await subject.handleSceneActivation(isActive: false)

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        XCTAssertNil(subject.backgroundLine)
    }

    func testARefusedBackgroundLineIsSaidOutLoud() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }

        await ptt.emit(.unavailable(reason: "Nincs jogosultság."))

        // Silence here is the whole failure mode: the operator would believe the
        // pocket works until the moment they needed it.
        await waitUntil { subject.backgroundLineWarning == "Nincs jogosultság." }
    }

    func testABuildWithoutThePushToTalkCapabilityDoesNotWarn() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }

        await ptt.emit(.unsupported(reason: "Nincs entitlement."))

        // A capability the operator was never given is not a malfunction.
        // Warning on every launch would teach them to ignore the warnings that
        // do matter.
        await waitUntil { subject.backgroundLine == nil }
        XCTAssertNil(subject.backgroundLineWarning)
    }

    func testTheSystemTakingTheLineAwayIsSaidOutLoud() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }
        let line = try! XCTUnwrap(subject.backgroundLine?.channelID)

        await ptt.emit(.left(channelID: line, wasOurDecision: false))

        await waitUntil { subject.backgroundLineWarning != nil }
        XCTAssertNil(subject.backgroundLine)
    }

    func testASuccessfulJoinClearsAWarningThatIsNoLongerTrue() async {
        let ptt = BackgroundTalkSpy()
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: AudioSessionSpy(permissionGranted: true),
            backgroundTalk: ptt
        )
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }
        let line = try! XCTUnwrap(subject.backgroundLine?.channelID)

        await ptt.emit(.left(channelID: line, wasOurDecision: false))
        await waitUntil { subject.backgroundLineWarning != nil }

        await ptt.emit(.joined(channelID: line, wasRestored: false))

        // Egy figyelmeztetés, ami tovább áll a képernyőn, mint ameddig
        // érvényes, ugyanúgy félrevezet, mint a hiányzó: a vonal él.
        await waitUntil { subject.backgroundLineWarning == nil }
    }

    // MARK: - Audio session ownership

    func testTheDefaultModeNeverSuppressesTheAudioSession() async {
        let ptt = BackgroundTalkSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: audio,
            backgroundTalk: ptt
        )

        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }
        await subject.disconnect()

        // Ez a teherhordó állítás: a Push to Talk bekapcsolása önmagában nem
        // változtat a ma működő hang-úton.
        XCTAssertEqual(subject.suppressedAudioSessionCalls, 0)
        let modes = await audio.activateRecordingModes()
        XCTAssertEqual(modes, [false], "a csatlakozás ugyanúgy aktivál, mint eddig")
    }

    func testTheHandoverModeLeavesAHeldSessionAlone() async {
        let ptt = BackgroundTalkSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: audio,
            backgroundTalk: ptt
        )
        subject.audioSessionOwnership = .systemOwnsDuringPushToTalk

        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }
        let line = try! XCTUnwrap(subject.backgroundLine?.channelID)

        // Beszéd egy tartott háttérvonalon: EZ az a pont, ahol az appnak nem
        // szabad magának aktiválnia — a munkamenetet a rendszer adja át.
        await subject.setTalking(true, channelID: line)

        XCTAssertGreaterThan(
            subject.suppressedAudioSessionCalls, 0,
            "a kihagyásnak látszania kell — enélkül a 'nem működik' és a 'nem is futott le' megkülönböztethetetlen"
        )
        let modes = await audio.activateRecordingModes()
        XCTAssertEqual(modes, [false], "felvételre nem mi aktiváltunk, hanem a rendszer adta volna át")
    }

    /// A bontás sorrendje szándékos, és ezt rögzíteni kell: előbb engedjük el a
    /// vonalat, és onnantól a munkamenet megint a miénk — tehát a lezárás NEM
    /// marad ki. Az első változatom ezt rosszul várta el; a teszt tévedett,
    /// nem a kód.
    func testDisconnectStillClosesTheSessionBecauseTheLineIsReleasedFirst() async {
        let ptt = BackgroundTalkSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(
            transport: TransportSpy(),
            audioSession: audio,
            backgroundTalk: ptt
        )
        subject.audioSessionOwnership = .systemOwnsDuringPushToTalk
        await subject.connect()
        await waitUntil { ptt.joined.count == 1 }

        await subject.disconnect()

        XCTAssertEqual(subject.suppressedAudioSessionCalls, 0)
        XCTAssertNil(subject.backgroundLine)
    }

    // MARK: - Network path

    private let wifiPath = NetworkPathSnapshot(
        isSatisfied: true, interface: .wifi, interfaceName: "en0", gateways: ["192.168.1.1"]
    )
    private let otherWifiPath = NetworkPathSnapshot(
        isSatisfied: true, interface: .wifi, interfaceName: "en0", gateways: ["10.0.0.1"]
    )
    private let cellularPath = NetworkPathSnapshot(
        isSatisfied: true, interface: .cellular, interfaceName: "pdp_ip0"
    )

    func testFirstPathReadingIsNotTreatedAsAHandover() async {
        let (subject, transport, _, _) = await makeNetworkSubject()

        // The baseline from `makeNetworkSubject` must not restart anything.
        let changes = await transport.networkChangesValue()
        XCTAssertTrue(changes.isEmpty)
        XCTAssertFalse(subject.events.entries.contains { $0.code == .networkChanged })
        XCTAssertEqual(subject.connectionState, .connected)
    }

    func testLosingTheNetworkShowsOfflineNotReconnecting() async {
        let (subject, transport, _, network) = await makeNetworkSubject()

        await deliver(.offline, via: network, to: subject)

        XCTAssertEqual(subject.connectionState, .offline)
        XCTAssertEqual(subject.connectionState.title, "Nincs hálózat")
        XCTAssertTrue(subject.isSessionActive, "Offline is still a session: no second connect.")
        let lost = subject.events.entries.first { $0.code == .networkLost }
        XCTAssertEqual(lost?.severity, .warning)
        let changes = await transport.networkChangesValue()
        XCTAssertEqual(changes, [.lost])
    }

    func testRoomsReconnectingWhileOfflineStillReadOffline() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        await deliver(.offline, via: network, to: subject)

        // Every room reports its own reconnect while there is no route. The
        // statistics event after it is a barrier: the stream is in order, so
        // once it has landed the state change has been applied too.
        await transport.emit(.connectionStateChanged(.reconnecting))
        await transport.emit(.statistics(IntercomStatistics(updatedAt: Date(timeIntervalSince1970: 7))))
        await waitUntil { subject.statistics?.updatedAt == Date(timeIntervalSince1970: 7) }

        XCTAssertEqual(subject.connectionState, .offline)
    }

    func testEveryRoomDownWhileOfflineDoesNotEndTheSession() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        await deliver(.offline, via: network, to: subject)

        await transport.emit(.connectionStateChanged(.disconnected))
        await transport.emit(.statistics(IntercomStatistics(updatedAt: Date(timeIntervalSince1970: 9))))
        await waitUntil { subject.statistics?.updatedAt == Date(timeIntervalSince1970: 9) }

        // `disconnected` here would stop the view model listening to the
        // transport at all, and the line could never come back on its own.
        XCTAssertEqual(subject.connectionState, .offline)
        XCTAssertTrue(subject.isSessionActive)
    }

    func testAHardFailureIsNotMaskedByOffline() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        await deliver(.offline, via: network, to: subject)

        await transport.emit(.connectionStateChanged(.failed(message: "Egy vonal nem állítható helyre.")))

        await waitUntil { subject.connectionState == .failed(message: "Egy vonal nem állítható helyre.") }
    }

    func testConnectIsIgnoredWhileOffline() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        await deliver(.offline, via: network, to: subject)
        let before = await transport.connectCount()

        await subject.connect()

        let after = await transport.connectCount()
        XCTAssertEqual(after, before)
        XCTAssertEqual(subject.connectionState, .offline)
    }

    func testNetworkLossReleasesTalkAndTheReconnectNeverReopensIt() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        subject.talkMode = .latch
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: channelID)
        XCTAssertEqual(subject.activeTalkChannelCount, 1)

        await deliver(.offline, via: network, to: subject)

        // Nothing leaves the phone without a path; the button must say so.
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        var calls = await transport.talkCallsValue()
        XCTAssertEqual(calls.last, .init(enabled: false, channelID: channelID))
        XCTAssertTrue(subject.events.entries.contains { $0.code == .talkStoppedBySystem })

        // The path returns and the transport reports every room back up.
        await transport.respondToNetworkChanges(with: .connected)
        await deliver(wifiPath, via: network, to: subject)
        await waitUntil { subject.connectionState == .connected }
        await subject.waitForTalkWorkToSettle()

        // Exactly the one press the operator made, and nothing since: a
        // reconnect restores the line, never the microphone.
        calls = await transport.talkCallsValue()
        XCTAssertEqual(calls.filter(\.enabled).count, 1, "\(calls)")
        XCTAssertEqual(calls.last?.enabled, false)
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
    }

    func testTalkWorksAgainOnceTheLineIsBack() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await transport.respondToNetworkChanges(with: .connected)
        await deliver(.offline, via: network, to: subject)
        await deliver(wifiPath, via: network, to: subject)
        await waitUntil { subject.connectionState == .connected }

        await subject.setTalking(true, channelID: channelID)

        XCTAssertEqual(subject.activeTalkChannelCount, 1)
        let calls = await transport.talkCallsValue()
        XCTAssertEqual(calls.last, .init(enabled: true, channelID: channelID))
    }

    func testTalkIsRefusedWhileOffline() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await deliver(.offline, via: network, to: subject)

        subject.requestTalking(true, channelID: channelID)
        await subject.waitForTalkWorkToSettle()

        XCTAssertEqual(subject.activeTalkChannelCount, 0)
        let calls = await transport.talkCallsValue()
        XCTAssertTrue(calls.isEmpty)
    }

    func testRestoredPathReadsReconnectingUntilTheTransportConfirms() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        await deliver(.offline, via: network, to: subject)

        await deliver(cellularPath, via: network, to: subject)

        // The rooms have not proved anything yet.
        XCTAssertEqual(subject.connectionState, .reconnecting)
        let restored = subject.events.entries.first { $0.code == .networkRestored }
        XCTAssertEqual(restored?.detail, "mobil")
        let changes = await transport.networkChangesValue()
        XCTAssertEqual(changes, [.lost, .restored(.cellular)])

        await transport.emit(.connectionStateChanged(.connected))
        await waitUntil { subject.connectionState == .connected }
    }

    func testHandoverIsLoggedWithBothSides() async {
        let (subject, transport, _, network) = await makeNetworkSubject()

        await deliver(cellularPath, via: network, to: subject)

        let entry = subject.events.entries.first { $0.code == .networkChanged }
        XCTAssertEqual(entry?.detail, "Wi-Fi → mobil")
        let changes = await transport.networkChangesValue()
        XCTAssertEqual(changes, [.switched(from: .wifi, to: .cellular)])
    }

    func testABurstOfPathChangesIsHandledOneAtATimeAndCollapsed() async {
        let (subject, transport, _, network) = await makeNetworkSubject()

        // Hold the transport inside the first reaction...
        await transport.blockNextNetworkChange()
        network.send(cellularPath)
        let entered = await transport.waitUntilNetworkBlocked()
        XCTAssertTrue(entered, "A hálózati reakció nem indult el.")

        // ...while the handover keeps flapping.
        await deliver(.offline, via: network, to: subject, settle: false)
        await deliver(wifiPath, via: network, to: subject, settle: false)
        await deliver(otherWifiPath, via: network, to: subject, settle: false)

        await transport.unblockNetworkChange()
        await subject.waitForNetworkWorkToSettle()

        // The first one, then only the newest of the burst.
        let changes = await transport.networkChangesValue()
        XCTAssertEqual(changes, [
            .switched(from: .wifi, to: .cellular),
            .switched(from: .wifi, to: .wifi)
        ])
        let concurrency = await transport.maximumNetworkConcurrency()
        XCTAssertEqual(concurrency, 1)
    }

    func testPathChangesWithoutASessionAreOnlyLogged() async {
        let transport = TransportSpy()
        let network = NetworkPathSpy()
        let subject = IntercomViewModel(
            transport: transport,
            audioSession: AudioSessionSpy(permissionGranted: true),
            networkMonitor: network
        )
        await deliver(wifiPath, via: network, to: subject)

        await deliver(cellularPath, via: network, to: subject)
        await deliver(.offline, via: network, to: subject)

        XCTAssertEqual(subject.connectionState, .disconnected)
        XCTAssertTrue(subject.events.entries.contains { $0.code == .networkLost })
        let changes = await transport.networkChangesValue()
        XCTAssertTrue(changes.isEmpty)
    }

    func testAMicrophoneThatWillNotStopOnNetworkLossStillTripsTheFailSafe() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        let channelID = try! XCTUnwrap(subject.configuration.channels.first?.id)
        await subject.setTalking(true, channelID: channelID)
        await transport.failTalkCalls(enabling: false, disabling: true)

        await deliver(.offline, via: network, to: subject)

        // The release on network loss goes through the same reconciler as any
        // other, so the existing invariant holds: an unconfirmed stop drops the
        // session rather than leaving a microphone open behind a dark button.
        XCTAssertEqual(subject.connectionState, .disconnected)
        let disconnects = await transport.disconnectCount()
        XCTAssertEqual(disconnects, 1)
        XCTAssertEqual(subject.activeTalkChannelCount, 0)
    }

    func testDisconnectingWhileOfflineEndsCleanly() async {
        let (subject, transport, _, network) = await makeNetworkSubject()
        await deliver(.offline, via: network, to: subject)

        await subject.disconnect()
        await deliver(wifiPath, via: network, to: subject)

        XCTAssertEqual(subject.connectionState, .disconnected)
        // Only the loss reached the transport; the return found no session.
        let changes = await transport.networkChangesValue()
        XCTAssertEqual(changes, [.lost])
    }

    // MARK: - Helpers

    /// Connected, with a Wi-Fi baseline already read.
    private func makeNetworkSubject() async -> (IntercomViewModel, TransportSpy, AudioSessionSpy, NetworkPathSpy) {
        let transport = TransportSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let network = NetworkPathSpy()
        let subject = IntercomViewModel(transport: transport, audioSession: audio, networkMonitor: network)
        await subject.connect()
        XCTAssertEqual(subject.connectionState, .connected)
        await deliver(wifiPath, via: network, to: subject)
        return (subject, transport, audio, network)
    }

    /// Sends one reading and waits until the view model has taken it and — by
    /// default — everything it started has finished. No fixed sleeps: the wait
    /// is on the reading itself, then on the work it queued.
    private func deliver(
        _ path: NetworkPathSnapshot,
        via network: NetworkPathSpy,
        to subject: IntercomViewModel,
        settle: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        network.send(path)
        await waitUntil(file: file, line: line) { subject.networkPath == path }
        if settle { await subject.waitForNetworkWorkToSettle() }
    }

    private func makeConnectedSubject() async -> (IntercomViewModel, TransportSpy, AudioSessionSpy) {
        let transport = TransportSpy()
        let audio = AudioSessionSpy(permissionGranted: true)
        let subject = IntercomViewModel(transport: transport, audioSession: audio)
        await subject.connect()
        XCTAssertEqual(subject.connectionState, .connected)
        return (subject, transport, audio)
    }

    /// Same as `waitUntil`, for a condition that has to be read off an actor.
    private func waitUntilAsync(
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Időtúllépés: a várt állapot nem állt be.", file: file, line: line)
    }

    /// The view model consumes events on a detached task, so assertions have to
    /// wait for the state to settle rather than assume it already has.
    private func waitUntil(
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Időtúllépés: a várt állapot nem állt be.", file: file, line: line)
    }
}

// MARK: - Doubles

/// Stands in for the system's Push to Talk service, which cannot run in a
/// simulator. Everything it records is a request the real service would have
/// received; everything `emit` pushes is a callback it would have made.
@MainActor
private final class BackgroundTalkSpy: BackgroundTalkControlling {
    struct Join: Equatable {
        let channelID: UUID
        let name: String
    }

    var isSupported = true
    private(set) var joined: [Join] = []
    private(set) var leaveCount = 0
    private(set) var transmitRequests: [Bool] = []
    private var continuation: AsyncStream<BackgroundTalkEvent>.Continuation?

    func prepare() async {}

    func join(channelID: UUID, name: String) async {
        joined.append(Join(channelID: channelID, name: name))
    }

    func leave() async { leaveCount += 1 }

    func setTransmitting(_ transmitting: Bool) { transmitRequests.append(transmitting) }

    func events() -> AsyncStream<BackgroundTalkEvent> {
        AsyncStream { self.continuation = $0 }
    }

    /// Waits for the view model's observing task to have asked for the stream.
    /// Yielding before that point would drop the event on the floor and the test
    /// would fail for a reason that has nothing to do with the code.
    func emit(_ event: BackgroundTalkEvent) async {
        let deadline = Date().addingTimeInterval(2)
        while continuation == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        continuation?.yield(event)
    }
}

private actor TransportSpy: IntercomTransport {
    struct TalkCall: Equatable {
        let enabled: Bool
        let channelID: UUID
    }

    private(set) var didConnect = false
    private(set) var talkCalls: [TalkCall] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var blockNext = false
    private var isBlocked = false
    private var failEnabling = false
    private var failDisabling = false
    private(set) var disconnects = 0

    struct TalkFailure: Error {}

    func failTalkCalls(enabling: Bool, disabling: Bool) {
        failEnabling = enabling
        failDisabling = disabling
    }

    func disconnectCount() -> Int { disconnects }
    private let stream: AsyncStream<IntercomTransportEvent>
    private let continuation: AsyncStream<IntercomTransportEvent>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    private(set) var connects = 0

    func connect(configuration _: IntercomConfiguration) async throws {
        didConnect = true
        connects += 1
    }

    func connectCount() -> Int { connects }
    func disconnect() async { disconnects += 1 }
    private(set) var listenCalls: [TalkCall] = []

    func setListening(_ enabled: Bool, channelID: UUID) async throws {
        listenCalls.append(TalkCall(enabled: enabled, channelID: channelID))
    }

    func listenCallsValue() -> [TalkCall] { listenCalls }
    private(set) var volumes: [UUID: Double] = [:]
    func setVolume(_ volume: Double, channelID: UUID) async throws { volumes[channelID] = volume }
    func volumeValue(_ channelID: UUID) -> Double? { volumes[channelID] }
    private(set) var ducks: [UUID: Double] = [:]
    func setDucking(_ multiplier: Double, channelID: UUID) async throws { ducks[channelID] = multiplier }
    func duckValue(_ channelID: UUID) -> Double? { ducks[channelID] }

    /// Suspends the next `setTalking` until `unblock()`, so a test can hold the
    /// transport open and act while a call is genuinely in flight.
    func blockNextTalkCall() { blockNext = true }

    /// Resolves once the transport is actually suspended inside `setTalking`.
    func waitUntilBlocked(timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isBlocked, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return isBlocked
    }

    func unblock() {
        blockNext = false
        isBlocked = false
        gate?.resume()
        gate = nil
    }

    func setTalking(_ enabled: Bool, channelID: UUID) async throws {
        if blockNext {
            blockNext = false
            isBlocked = true
            await withCheckedContinuation { continuation in gate = continuation }
        }
        talkCalls.append(TalkCall(enabled: enabled, channelID: channelID))
        if enabled ? failEnabling : failDisabling { throw TalkFailure() }
    }

    func events() async -> AsyncStream<IntercomTransportEvent> { stream }

    func emit(_ event: IntercomTransportEvent) { continuation.yield(event) }
    func connectedValue() -> Bool { didConnect }
    func talkCallsValue() -> [TalkCall] { talkCalls }

    // Network path

    private(set) var networkChanges: [NetworkPathChange] = []
    private var networkResponse: ConnectionState?
    private var blockNextNetwork = false
    private var isNetworkBlocked = false
    private var networkGate: CheckedContinuation<Void, Never>?
    private var networkRunning = 0
    private var networkMaximum = 0

    /// What the real transport would report once its reconnect work has run.
    func respondToNetworkChanges(with state: ConnectionState?) { networkResponse = state }
    func blockNextNetworkChange() { blockNextNetwork = true }

    func waitUntilNetworkBlocked(timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isNetworkBlocked, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return isNetworkBlocked
    }

    func unblockNetworkChange() {
        isNetworkBlocked = false
        networkGate?.resume()
        networkGate = nil
    }

    func handleNetworkChange(_ change: NetworkPathChange) async {
        networkRunning += 1
        networkMaximum = max(networkMaximum, networkRunning)
        defer { networkRunning -= 1 }
        networkChanges.append(change)
        if blockNextNetwork {
            blockNextNetwork = false
            isNetworkBlocked = true
            await withCheckedContinuation { continuation in networkGate = continuation }
        }
        if let networkResponse { continuation.yield(.connectionStateChanged(networkResponse)) }
    }

    func networkChangesValue() -> [NetworkPathChange] { networkChanges }
    func maximumNetworkConcurrency() -> Int { networkMaximum }
}

/// Path readings a test controls. The stream buffers, so a reading sent before
/// the view model starts listening is still delivered, in order.
private final class NetworkPathSpy: NetworkPathMonitoring, @unchecked Sendable {
    private let stream: AsyncStream<NetworkPathSnapshot>
    private let continuation: AsyncStream<NetworkPathSnapshot>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func paths() -> AsyncStream<NetworkPathSnapshot> { stream }
    func send(_ path: NetworkPathSnapshot) { continuation.yield(path) }
}

private actor AudioSessionSpy: AudioSessionControlling {
    let permissionGranted: Bool
    private(set) var didActivate = false
    private(set) var permissionRequests = 0
    private(set) var recordingModes: [Bool] = []
    private let stream: AsyncStream<AudioSessionEvent>
    private let continuation: AsyncStream<AudioSessionEvent>.Continuation

    init(permissionGranted: Bool) {
        self.permissionGranted = permissionGranted
        (stream, continuation) = AsyncStream.makeStream()
    }

    private var permissionGate: CheckedContinuation<Void, Never>?
    private var blockPermission = false
    private var isPrompting = false

    /// Holds the next permission request open, so a test can release the button
    /// while the system prompt is still on screen.
    func blockNextPermissionRequest() { blockPermission = true }

    func waitUntilPrompting(timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isPrompting, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return isPrompting
    }

    func unblockPermissionRequest() {
        blockPermission = false
        isPrompting = false
        permissionGate?.resume()
        permissionGate = nil
    }

    func requestMicrophonePermission() async -> Bool {
        permissionRequests += 1
        if blockPermission {
            blockPermission = false
            isPrompting = true
            await withCheckedContinuation { continuation in permissionGate = continuation }
        }
        return permissionGranted
    }

    func activate(recording: Bool) async throws {
        didActivate = true
        recordingModes.append(recording)
    }

    func permissionRequestCount() -> Int { permissionRequests }
    func activateRecordingModes() -> [Bool] { recordingModes }

    func deactivate() async {}
    func events() async -> AsyncStream<AudioSessionEvent> { stream }
    func currentOutputName() async -> String? { "Speaker" }

    func emit(_ event: AudioSessionEvent) { continuation.yield(event) }
    func activatedValue() -> Bool { didActivate }
}


/// Collects the versions handed to `onConfigurationStale`.
private actor VersionRecorder {
    private var recorded: [Int] = []
    func record(_ version: Int) { recorded.append(version) }
    func values() -> [Int] { recorded }
}
