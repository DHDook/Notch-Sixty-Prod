import XCTest
@testable import NotchSixty

/// E39 S6b (G30 to G33): a guided setup that is cancelled, closed for later or set aside puts back the wiring, the output
/// group and the selected output it started from; the device left after a group is the one that plays; a resumed setup
/// keeps its leader; and a refused write changes nothing.
@MainActor
final class E39GroupRestoreTests: XCTestCase {
    private static let first = OfflineSetupRig.outputUID
    private static let second = "e39-second-dac"
    private static let third = "e39-third-dac"
    private let flags = FeatureFlags()

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
    }

    override func tearDown() async throws {
        flags.resetOverrides()
    }

    // MARK: Fixtures

    private enum Exit: CaseIterable { case cancel, closeForLater, setAside }
    private enum Start: CaseIterable { case multiWay, group, groupNotLedBySelection }
    private enum Middle: CaseIterable { case nothing, oneDevice, group }

    /// Everything the setup may touch.
    private struct Played: Equatable {
        var routing: SpeakerRoutingConfiguration?
        var group: OutputGroup?
        var active: OutputGroup?
        var selected: String?
        var device: String?
        var bass: BassManagementConfiguration
        var profile: OutputDeviceProfileConfiguration?
        var room: RoomCorrectionConfiguration
        var alignment: StereoBassAlignment?
        var arrangement: SystemArrangement?
    }

    private func played(_ rig: OfflineSetupRig) -> Played {
        Played(routing: rig.engine.speakerRoutingConfiguration, group: rig.engine.recovery.publishedOutputGroup,
               active: rig.engine.activeOutputGroup, selected: rig.engine.routeConfiguration.selectedOutputUID,
               device: rig.engine.measurementOutputDevice?.uid, bass: rig.engine.bassManagementConfiguration,
               profile: rig.engine.outputDeviceProfileConfiguration, room: rig.engine.roomCorrectionConfiguration,
               alignment: rig.engine.stereoAlignment,
               arrangement: rig.profiles.selectedSystemProfile?.state.systemArrangement)
    }

    private func assertSame(_ now: Played, _ before: Played, _ label: String) {
        XCTAssertEqual(now.routing, before.routing, "\(label): routing")
        XCTAssertEqual(now.group, before.group, "\(label): published group")
        XCTAssertEqual(now.active, before.active, "\(label): active group")
        XCTAssertEqual(now.selected, before.selected, "\(label): selected output")
        XCTAssertEqual(now.device, before.device, "\(label): the device that plays")
        XCTAssertEqual(now.bass, before.bass, "\(label): bass")
        XCTAssertEqual(now.profile, before.profile, "\(label): profile")
        XCTAssertEqual(now.room, before.room, "\(label): room correction")
        XCTAssertEqual(now.alignment, before.alignment, "\(label): alignment")
        XCTAssertEqual(now.arrangement, before.arrangement, "\(label): arrangement")
    }

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func member(_ uid: String, _ channels: Int) -> OutputGroupMember {
        OutputGroupMember(deviceUID: uid, detectedChannelCount: channels, channelsInUse: channels)
    }

    private func rig(catalog: OfflineMutableOutputCatalog? = nil) throws -> OfflineSetupRig {
        let rig = try OfflineSetupRig(
            rate: 48_000, seats: 1, outputChannels: 4,
            extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil),
                           (uid: Self.third, name: "Third DAC", channels: 2, rates: nil)], catalog: catalog)
        rig.calibration.groupLatencySeconds = { _ in nil }
        rig.model.outputGroupsEnabled = true
        return rig
    }

    private func stereo(_ uid: String, channels: Int = 2) -> SystemArrangement {
        SystemArrangement(
            outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: channels, channelsInUse: 2),
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(uid, 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep(uid, 1)))])
    }

    /// Mains on `mains`, a sub on `sub` (nil for full range), in a group of both.
    private func grouped(leader: String, mains: String, sub: String?) -> SystemArrangement {
        var a = stereo(mains)
        a.outputs.group = OutputGroup(members: [member(Self.first, 4), member(Self.second, 2)], leaderUID: leader)
        if let sub {
            a.bass = .dspToSubOutputs
            a.subwooferCount = 1
            a.subOutputs = [ep(sub, 0)]
        }
        return a
    }

    private func apply(_ arrangement: SystemArrangement, to rig: OfflineSetupRig) throws {
        let base = rig.profiles.captureSystemState()
        try SystemArrangementApplier.apply(
            arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base),
            profiles: rig.profiles, engine: rig.engine)
    }

    /// Woofers on outputs 1 and 2, tweeters on 3 and 4 of the first device.
    private func multiWay() throws -> SpeakerRoutingConfiguration {
        try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(Self.first, 0), ep(Self.first, 2)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(Self.first, 1), ep(Self.first, 3)])],
            crossoverHz: [2_000]))
    }

    private func enter(_ start: Start, _ rig: OfflineSetupRig) throws {
        switch start {
        case .multiWay:
            try rig.engine.replaceSpeakerRoutingConfiguration(try multiWay())
        case .group:
            try apply(grouped(leader: Self.first, mains: Self.first, sub: Self.second), to: rig)
            XCTAssertEqual(rig.engine.activeOutputGroup?.deviceUIDs, [Self.first, Self.second])
        case .groupNotLedBySelection:
            try apply(grouped(leader: Self.second, mains: Self.first, sub: Self.second), to: rig)
            XCTAssertEqual(rig.engine.outputGroupReferenceUID, Self.second)
        }
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.first)
    }

    private func edit(_ middle: Middle, _ rig: OfflineSetupRig, _ label: String) {
        let model = rig.model
        model.begin(preset: .full)
        switch middle {
        case .nothing: return
        case .oneDevice:
            if model.outputGroupIsMulti { model.removeOutputDevice(uid: Self.second) } else { model.chooseOutput(uid: Self.second) }
            model.next()
            model.chooseChannelCount(2)
            model.chooseBass(.dspMonoToMains)
        case .group:
            if !model.outputGroupIsMulti { model.addOutputDevice(uid: Self.second) }
            model.addOutputDevice(uid: Self.third)
            model.setOutputLeader(uid: Self.third)
            model.next()
            model.chooseBass(.dspToSubOutputs)
        }
        model.topologyPreset.crossoverHz = 110
        model.next()
        XCTAssertNotEqual(model.step, .topology, "\(label): \(model.message ?? "")")
    }

    private func leave(_ exit: Exit, _ rig: OfflineSetupRig) {
        switch exit {
        case .cancel: rig.model.cancel()
        case .closeForLater: rig.model.closeForLater()
        case .setAside: rig.model.begin(preset: .simple)
        }
    }

    // MARK: G30, G31: leaving the setup

    func testLeavingTheSetupPutsBackTheWiringGroupAndSelectedOutput() throws {
        for start in Start.allCases {
            for middle in Middle.allCases {
                for exit in Exit.allCases {
                    let label = "\(start), \(middle), \(exit)"
                    let rig = try rig()
                    defer { rig.tearDown() }
                    try enter(start, rig)
                    let before = played(rig)
                    edit(middle, rig, label)
                    leave(exit, rig)
                    XCTAssertNil(rig.model.restoreFailure, label)
                    assertSame(played(rig), before, label)
                }
            }
        }
    }

    /// G31: a leader chosen in the setup selects that device at once; Cancel selects the earlier one again.
    func testALeaderChangeThenCancelSelectsTheEarlierOutput() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        try enter(.group, rig)
        let before = played(rig)
        rig.model.begin(preset: .full)
        rig.model.setOutputLeader(uid: Self.second)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.second)
        rig.model.cancel()
        XCTAssertNil(rig.model.restoreFailure)
        assertSame(played(rig), before, "leader, cancel")
    }

    // MARK: G31: one device is left

    func testTheDeviceLeftByTheApplierIsTheOneThatPlays() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        try enter(.groupNotLedBySelection, rig)
        try apply(stereo(Self.second), to: rig)
        XCTAssertNil(rig.engine.activeOutputGroup)
        XCTAssertNil(rig.engine.speakerRoutingConfiguration)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.second)
        XCTAssertEqual(rig.engine.measurementOutputDevice?.uid, Self.second)
    }

    /// The Output Routing page as the app builds it.
    private func page(_ rig: OfflineSetupRig) -> OutputRoutingPageModel {
        let profiles = rig.profiles
        let model = OutputRoutingPageModel(
            load: { profiles.selectedOutputSetupDocument() },
            store: { try profiles.replaceSelectedOutputSetupDocument($0) })
        model.reload(devices: rig.engine.outputDevices)
        return model
    }

    func testRemovingADeviceOnThePageLeavesTheOneThatPlays() throws {
        for changesLeaderHere in [false, true] {
            let label = "leader changed on the page: \(changesLeaderHere)"
            let rig = try rig()
            defer { rig.tearDown() }
            try apply(grouped(leader: changesLeaderHere ? Self.first : Self.second, mains: Self.second, sub: nil), to: rig)
            let model = page(rig)
            if changesLeaderHere { model.setLeader(Self.second) }
            XCTAssertEqual(rig.engine.outputGroupReferenceUID, Self.second, label)
            XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.first, label)
            model.removeDevice(Self.first)
            XCTAssertNil(model.errorText, label)
            XCTAssertEqual(model.group?.deviceUIDs, [Self.second], label)
            XCTAssertNil(rig.engine.activeOutputGroup, label)
            XCTAssertNil(rig.engine.speakerRoutingConfiguration, "\(label): the group's own wiring went with it")
            XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.second, label)
            XCTAssertEqual(rig.engine.measurementOutputDevice?.uid, Self.second, label)
        }
    }

    func testRemovingADeviceOfARoutingOnlySystemKeepsTheWiringOnTheDeviceThatPlays() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.mainsPlusSub.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(Self.second, 0)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(Self.second, 1)])], subs: []))
        try rig.engine.replaceSpeakerRoutingConfiguration(routing)
        let model = page(rig)
        model.addDevice(Self.first)
        XCTAssertEqual(rig.engine.activeOutputGroup.map { Set($0.deviceUIDs) }, [Self.first, Self.second])
        model.removeDevice(Self.first)
        XCTAssertNil(model.errorText)
        XCTAssertNil(rig.engine.activeOutputGroup)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration?.outputEndpoints, routing.outputEndpoints)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.second)
        XCTAssertEqual(rig.engine.measurementOutputDevice?.uid, Self.second)
    }

    /// A crossover the user wired on the device that stays is never dropped: without it every driver gets the full range.
    func testLeavingAGroupKeepsAMultiWayRoutingOnTheDeviceThatStays() throws {
        for onPage in [false, true] {
            let label = "on the page: \(onPage)"
            let rig = try rig()
            defer { rig.tearDown() }
            try apply(grouped(leader: Self.second, mains: Self.first, sub: nil), to: rig)
            let crossover = try multiWay()
            try rig.engine.replaceSpeakerRoutingConfiguration(crossover)
            if onPage {
                let model = page(rig)
                model.setLeader(Self.first)
                model.removeDevice(Self.second)
                XCTAssertNil(model.errorText, label)
            } else {
                try apply(stereo(Self.first, channels: 4), to: rig)
            }
            XCTAssertNil(rig.engine.activeOutputGroup, label)
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration?.outputEndpoints, crossover.outputEndpoints, label)
            XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.first, label)
            XCTAssertFalse(rig.engine.bassManagementConfiguration.enabled, label)
        }
    }

    // MARK: G33: refused writes, disconnected devices, a playing engine

    private func setStorageWritable(_ writable: Bool, _ rig: OfflineSetupRig) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: rig.root.path)
    }

    /// Joining is refused at its last write (the routing), leaving at a stored one. Both put everything back; a retry works.
    func testARefusedApplyChangesNothingAndARetryWorks() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        try rig.engine.replaceSpeakerRoutingConfiguration(try multiWay())
        let before = played(rig)
        let group = grouped(leader: Self.first, mains: Self.first, sub: Self.second)
        try rig.engine.replaceHeadphoneDeviceProfileConfiguration(HeadphoneDeviceProfileConfiguration(enabled: true))
        XCTAssertThrowsError(try apply(group, to: rig))
        assertSame(played(rig), before, "refused join")
        try rig.engine.replaceHeadphoneDeviceProfileConfiguration(nil)
        try apply(group, to: rig)
        XCTAssertEqual(rig.engine.activeOutputGroup?.deviceUIDs, [Self.first, Self.second])

        try apply(grouped(leader: Self.second, mains: Self.first, sub: Self.second), to: rig)
        let playing = played(rig)
        XCTAssertEqual(playing.selected, Self.first)
        try setStorageWritable(false, rig)
        XCTAssertThrowsError(try apply(stereo(Self.second), to: rig))
        assertSame(played(rig), playing, "refused leave")
        try setStorageWritable(true, rig)
        try apply(stereo(Self.second), to: rig)
        XCTAssertNil(rig.engine.activeOutputGroup)
        XCTAssertNil(rig.engine.speakerRoutingConfiguration)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.second)
    }

    private func disconnect(_ uid: String, _ rig: OfflineSetupRig, _ catalog: OfflineMutableOutputCatalog) throws -> AudioOutputDevice {
        let device = try XCTUnwrap(catalog.devices.first { $0.uid == uid })
        catalog.devices.removeAll { $0.uid == uid }
        _ = try rig.engine.refreshOutputDevices()
        return device
    }

    private func connect(_ device: AudioOutputDevice, _ rig: OfflineSetupRig, _ catalog: OfflineMutableOutputCatalog) throws {
        catalog.devices.append(device)
        _ = try rig.engine.refreshOutputDevices()
    }

    func testADisconnectedDeviceIsNeverReplacedByAnother() throws {
        let catalog = OfflineMutableOutputCatalog()
        let rig = try rig(catalog: catalog)
        defer { rig.tearDown() }
        try apply(grouped(leader: Self.second, mains: Self.second, sub: nil), to: rig)
        let before = played(rig)
        let second = try disconnect(Self.second, rig, catalog)
        let missing = played(rig)
        let model = page(rig)
        model.removeDevice(Self.first)
        XCTAssertTrue(model.errorText?.contains(Self.second) == true, model.errorText ?? "no message")
        XCTAssertThrowsError(try apply(stereo(Self.second), to: rig)) { XCTAssertEqual($0 as? RemainingOutputIssue, .notConnected(Self.second)) }
        assertSame(played(rig), missing, "the device that stays is missing")
        try connect(second, rig, catalog)
        assertSame(played(rig), before, "connected again")
        page(rig).removeDevice(Self.first)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.second)
        XCTAssertNil(rig.engine.activeOutputGroup)
    }

    func testCancelNamesAnEarlierOutputThatIsNotConnected() throws {
        let catalog = OfflineMutableOutputCatalog()
        let rig = try rig(catalog: catalog)
        defer { rig.tearDown() }
        let crossover = try multiWay()
        try rig.engine.replaceSpeakerRoutingConfiguration(crossover)
        let bass = rig.engine.bassManagementConfiguration
        edit(.oneDevice, rig, "cancel")
        _ = try disconnect(Self.first, rig, catalog)
        rig.model.cancel()
        XCTAssertTrue(rig.model.restoreFailure?.contains(Self.first) == true, rig.model.restoreFailure ?? "no message")
        XCTAssertFalse(rig.model.restoredWithStop)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, crossover)
        XCTAssertEqual(rig.engine.bassManagementConfiguration, bass, "everything else went back")
    }

    private func play(_ uid: String, _ rig: OfflineSetupRig) throws {
        let device = try XCTUnwrap(rig.engine.outputDevices.first { $0.uid == uid })
        let session = try CoreAudioTransportSession(testingSelectedOutput: device, sampleRate: rig.rate)
        XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rig.rate)))
        try rig.engine.installTestingStereoSession(session)
        XCTAssertEqual(rig.engine.lifecycleState, .running)
    }

    /// A playing engine keeps its output, so Cancel stops it before the earlier output and speakers go back, and says so.
    func testCancelWhilePlayingStopsBeforeTheEarlierOutputGoesBack() throws {
        for close in [false, true] {
            let rig = try rig()
            defer { rig.tearDown() }
            let before = played(rig)
            rig.model.begin(preset: .full)
            rig.model.chooseOutput(uid: Self.second)
            rig.model.next()
            rig.model.chooseBass(.dspMonoToMains)
            rig.model.next()
            try play(Self.second, rig)
            if close { rig.model.closeForLater() } else { rig.model.cancel() }
            XCTAssertEqual(rig.engine.lifecycleState, .idle)
            XCTAssertTrue(rig.model.restoredWithStop)
            XCTAssertTrue(rig.model.restoreFailure?.contains("Processing was stopped") == true)
            assertSame(played(rig), before, "close: \(close)")
        }
    }

    // MARK: G32: resuming

    /// A new window on the same saved session.
    private func reopened(_ rig: OfflineSetupRig) -> SystemSetupFlowModel {
        let model = SystemSetupFlowModel(
            engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone, calibration: rig.calibration,
            sessions: SystemSetupSessionStore(directory: rig.root.appendingPathComponent("sessions")),
            roomProjectsDirectory: rig.root.appendingPathComponent("RoomCorrection"),
            abxDirectory: rig.root.appendingPathComponent("ABX"), abxSwitchHold: 0)
        model.outputGroupsEnabled = true
        return model
    }

    func testResumingKeepsTheChosenLeaderTheMeasurementsAndTheSpeakers() async throws {
        for measured in [false, true] {
            for start in Start.allCases {
                let label = "\(start), measured: \(measured)"
                let rig = try rig()
                defer { rig.tearDown() }
                try enter(start, rig)
                let before = played(rig)
                rig.model.begin(preset: .full)
                if !rig.model.outputGroupIsMulti { rig.model.addOutputDevice(uid: Self.second) }
                rig.model.setOutputLeader(uid: rig.model.outputGroup?.leaderUID == Self.second ? Self.first : Self.second)
                let leader = try XCTUnwrap(rig.model.outputGroup?.leaderUID)
                rig.model.next()
                rig.model.chooseBass(.dspToSubOutputs)
                rig.model.next()
                rig.model.selectMicrophone(uid: OfflineSetupRig.inputUID)
                rig.model.acceptSweepLevel(measuredSPLdBC: 75)
                rig.model.next()
                rig.model.next()
                XCTAssertEqual(rig.model.step, .measure, "\(label): \(rig.model.message ?? "")")
                if measured {
                    rig.model.prepareMeasure()
                    await rig.model.measureAll()
                    XCTAssertNil(rig.model.measureProgress.next, "\(label): \(rig.model.message ?? "")")
                }
                let ids = rig.model.choices.measurementIDs
                let chosen = played(rig)
                rig.model.closeForLater()
                assertSame(played(rig), before, "\(label): closed")

                let again = reopened(rig)
                again.begin(preset: .full)
                XCTAssertEqual(again.step, .measure, "\(label): \(again.message ?? "")")
                XCTAssertEqual(again.choices.outputUID, leader, label)
                XCTAssertEqual(again.outputGroup?.leaderUID, leader, label)
                XCTAssertEqual(again.choices.measurementIDs, ids, label)
                XCTAssertEqual(rig.engine.activeOutputGroup, chosen.active, "\(label): the chosen speakers play")
                XCTAssertEqual(rig.engine.speakerRoutingConfiguration?.outputEndpoints, chosen.routing?.outputEndpoints, label)
                XCTAssertEqual(rig.engine.bassManagementConfiguration, chosen.bass, label)
                again.rebuildArrangement()
                XCTAssertEqual(again.outputGroup?.leaderUID, leader, label)
                XCTAssertTrue(again.outputGroupIsMulti, "\(label): the next Speakers edit keeps the group")
                again.cancel()
                XCTAssertNil(again.restoreFailure, label)
                assertSame(played(rig), before, "\(label): cancelled after resuming")
            }
        }
    }

    func testResumingWithoutTheLeaderKeepsTheGroupAndNamesTheDevice() throws {
        let catalog = OfflineMutableOutputCatalog()
        let rig = try rig(catalog: catalog)
        defer { rig.tearDown() }
        try enter(.group, rig)
        rig.model.begin(preset: .full)
        rig.model.setOutputLeader(uid: Self.second)
        rig.model.next()
        rig.model.next()
        let chosen = rig.model.arrangement
        rig.model.closeForLater()
        let second = try disconnect(Self.second, rig, catalog)
        let before = played(rig)
        let again = reopened(rig)
        again.begin(preset: .full)
        XCTAssertEqual(again.step, .output)
        XCTAssertTrue(again.message?.contains(Self.second) == true, again.message ?? "no message")
        assertSame(played(rig), before, "nothing was applied")
        again.rebuildArrangement()
        XCTAssertEqual(again.outputGroup, chosen?.outputs.group, "the group and its channels are kept")
        XCTAssertNotNil(again.nextBlockedReason)
        try connect(second, rig, catalog)
        XCTAssertNil(again.nextBlockedReason)
        again.next()
        again.next()
        XCTAssertEqual(rig.engine.outputGroupReferenceUID, Self.second)
        again.cancel()
        XCTAssertNil(again.restoreFailure)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, Self.first)
    }

    /// "Not captured" is not "no routing": a session saved before S6b leaves the wiring, group and output alone.
    func testASessionSavedWithoutItsWiringLeavesTheWiringAlone() throws {
        for exit in [Exit.setAside, .cancel] {
            let rig = try rig()
            defer { rig.tearDown() }
            rig.model.begin(preset: .full)
            rig.model.next()
            let folder = rig.root.appendingPathComponent("sessions")
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("session-") })
            var session = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var flow = try XCTUnwrap(session["flow"] as? [String: Any])
            XCTAssertNotNil(flow.removeValue(forKey: "wiring"), "captured when the setup began")
            session["flow"] = flow
            try JSONSerialization.data(withJSONObject: session).write(to: file)
            try enter(.multiWay, rig)
            let before = played(rig)
            let model = reopened(rig)
            if exit == .cancel { model.begin(preset: .full); model.cancel() } else { model.begin(preset: .simple) }
            XCTAssertNil(model.restoreFailure)
            XCTAssertEqual(played(rig).routing, before.routing, "\(exit)")
            XCTAssertEqual(played(rig).group, before.group, "\(exit)")
            XCTAssertEqual(played(rig).selected, before.selected, "\(exit)")
        }
    }

    /// Closing already put the earlier settings back, so setting that setup aside later never undoes what was changed since.
    func testSettingAsideAClosedSetupKeepsTheCrossoverMadeSince() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        edit(.group, rig, "close")
        rig.model.closeForLater()
        try enter(.multiWay, rig)
        let before = played(rig)
        rig.model.begin(preset: .simple)
        XCTAssertNil(rig.model.restoreFailure)
        assertSame(played(rig), before, "set aside")
    }

    func testWithTheFlagOffCancelLeavesTheWiringAlone() throws {
        flags.setEnabled(false, for: .multiDAC)
        let rig = try rig()
        defer { rig.tearDown() }
        rig.model.outputGroupsEnabled = false
        try enter(.multiWay, rig)
        let before = played(rig)
        rig.model.begin(preset: .full)
        rig.model.next()
        XCTAssertNil(rig.model.flow.wiring)
        rig.model.next()
        rig.model.cancel()
        XCTAssertNil(rig.model.restoreFailure)
        XCTAssertEqual(played(rig).routing, before.routing)
        XCTAssertEqual(played(rig).selected, before.selected)
        XCTAssertEqual(played(rig).group, before.group)
    }
}
