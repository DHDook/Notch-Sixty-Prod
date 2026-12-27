import CoreAudio
import XCTest
@testable import NotchSixty

/// E39 S6f part 3 (G103, G104): a setup run belongs to the Playback System it started with. Another system is selected (as
/// Follow macOS output, a Shortcut or the API do) during each action, on one device and on a group, stopped and playing:
/// the other system is never written, and the run's own system gets its trial or its earlier settings back.
@MainActor
final class SetupSystemBindingTests: XCTestCase {
    private enum Shape: CaseIterable { case oneDevice, group }

    private nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let first = OfflineSetupRig.outputUID
    private static let second = "e39-second-dac"
    private let flags = FeatureFlags()
    private var sessions: [CoreAudioTransportSession] = []
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
    }

    override func tearDown() async throws {
        engines.forEach { $0.stop() }
        engines = []
        sessions.forEach { $0.stop(fadeOut: false) }
        sessions = []
        flags.resetOverrides()
    }

    // MARK: Fixtures

    private final class Monitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
    }

    @MainActor private struct Case {
        var rig: OfflineSetupRig
        var shape: Shape
        /// The run's system, and the one something else selects.
        var own: UUID
        var other: UUID
        /// The settings before the setup.
        var before: PlaybackSystemState
        var model: SystemSetupFlowModel { rig.model }
        func stored(_ id: UUID) -> PlaybackSystemState? { rig.profiles.systemProfiles.first { $0.id == id }?.state }
    }

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    /// Left and right with one subwoofer: on the first device alone, or with the subwoofer on the second.
    private func arrangement(_ shape: Shape) -> SystemArrangement {
        let group = shape == .group
        var made = SystemArrangement(
            outputs: SystemOutputs(deviceUID: Self.first, detectedChannelCount: group ? 2 : 6, channelsInUse: group ? 2 : 3),
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(Self.first, 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep(Self.first, 1)))])
        if group {
            made.outputs.group = OutputGroup(
                members: [Self.first, Self.second].map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 2, channelsInUse: 2) },
                leaderUID: Self.first)
        }
        made.bass = .dspToSubOutputs
        made.subwooferCount = 1
        made.subOutputs = [group ? ep(Self.second, 0) : ep(Self.first, 2)]
        return made
    }

    private func apply(_ shape: Shape, crossoverHz: Double, _ rig: OfflineSetupRig) throws {
        let base = rig.profiles.captureSystemState()
        var preset = SystemSetupTopologyPreset.current(from: base)
        preset.crossoverHz = crossoverHz
        try SystemArrangementApplier.apply(
            arrangement(shape), base: base, topologyPreset: preset, profiles: rig.profiles, engine: rig.engine)
    }

    /// Two systems with a subwoofer: “Lounge” (selected, 95 Hz) and “Desk” (125 Hz).
    private func make(_ shape: Shape, rate: Double = 48_000, seats: Int = 1) throws -> Case {
        let rig = try OfflineSetupRig(
            rate: rate, seats: seats, outputChannels: shape == .group ? 2 : 6,
            extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil)], eventMonitor: Monitor())
        rig.calibration.groupLatencySeconds = { _ in nil }
        rig.model.outputGroupsEnabled = shape == .group
        engines.append(rig.engine)
        rig.profiles.renameSelectedSystemProfile(to: "Lounge")
        let own = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        try apply(shape, crossoverHz: 95, rig)
        let other = rig.profiles.saveCurrentSystemProfile(named: "Desk")
        try apply(shape, crossoverHz: 125, rig)
        XCTAssertEqual(rig.profiles.selectSystemProfile(own), .applied)
        XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, 95)
        XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled)
        let before = try XCTUnwrap(rig.profiles.selectedSystemProfile?.state)
        return Case(rig: rig, shape: shape, own: own, other: other, before: before)
    }

    private func driveToMeasured(_ c: Case, _ label: String) async {
        let model = c.model
        model.begin(preset: .full)
        model.chooseOutput(uid: Self.first)
        if c.shape == .oneDevice {
            model.chooseChannelCount(3)
        } else if model.outputGroup?.isSingleDevice != false {
            model.addOutputDevice(uid: Self.second)
        }
        model.next()
        model.chooseBass(.dspToSubOutputs)
        if c.shape == .group { model.chooseSubOutput(index: 0, endpoint: ep(Self.second, 0)) }
        model.next()
        model.selectMicrophone(uid: OfflineSetupRig.inputUID)
        model.acceptSweepLevel(measuredSPLdBC: 75)
        model.next()
        model.next()
        XCTAssertEqual(model.step, .measure, "\(label): \(model.message ?? "")")
        model.prepareMeasure()
        await model.measureAll()
        XCTAssertNil(model.measureProgress.next, "\(label): \(model.message ?? "")")
        model.next()
    }

    private func driveToBass(_ c: Case, _ label: String) async {
        await driveToMeasured(c, label)
        await c.model.computeAlignment()
        c.model.applyAlignment()
        XCTAssertTrue(c.model.choices.alignmentApplied, "\(label): \(c.model.message ?? "")")
        c.model.next()
    }

    private func driveToCorrection(_ c: Case, _ label: String) async {
        await driveToBass(c, label)
        c.model.computeBass()
        await c.model.applyBass()
        XCTAssertTrue(c.model.choices.bassApplied, "\(label): \(c.model.message ?? "")")
        c.model.next()
        XCTAssertEqual(c.model.step, .correction, "\(label): \(c.model.message ?? "")")
    }

    private func driveToApplied(_ c: Case, _ label: String) async {
        await driveToCorrection(c, label)
        c.model.prepareCorrection()
        await c.model.applyCorrection()
        XCTAssertTrue(c.model.choices.correctionApplied, "\(label): \(c.model.message ?? "")")
    }

    /// What the product does on a selection from outside the setup, with the turn in which the setup hears of it.
    private func select(_ id: UUID, _ c: Case, _ label: String, line: UInt = #line) async {
        XCTAssertEqual(c.rig.profiles.selectSystemProfile(id), .applied, "\(label): \(c.rig.profiles.lastErrorDescription ?? "")", line: line)
        for _ in 0..<20 { await Task.yield() }
    }

    /// Playback, without a Core Audio device: a routed session on a fake driver for a group, a stereo session for one device.
    private func play(_ c: Case) throws {
        let engine = c.rig.engine
        guard c.shape == .group else {
            let output = try XCTUnwrap(engine.selectedOutputDevice)
            let session = try CoreAudioTransportSession(testingSelectedOutput: output, sampleRate: c.rig.rate)
            sessions.append(session)
            XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: c.rig.rate)))
            session.markIOStartedForTesting()
            engine.transport.setSession(session)
            return
        }
        let driver = FakeSatelliteDriver()
        driver.devices = engine.outputDevices
        driver.buffer = 480
        engine.transport.routedSessionFactoryForTesting = { request in
            let channels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = channels.withUnsafeBufferPointer {
                N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            return try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: driver)
        }
        engine.recovery.groupRateController = SteadyRates(rate: c.rig.rate)
        engine.transport.setupChangeRestart = { [weak engine] in try? engine?.start() }
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .running)
    }

    private final class SteadyRates: OutputSampleRateControlling, @unchecked Sendable {
        let rate: Double
        init(rate: Double) { self.rate = rate }
        func availableRates(deviceID: AudioDeviceID) throws -> [Double] { [rate] }
        func nominalRate(deviceID: AudioDeviceID) throws -> Double { rate }
        func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {}
        func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? { nil }
    }

    /// The next launch, from the file: `id` is selected and holds `routing`, bass, profile and correction of `state`.
    private func assertRelaunches(_ c: Case, selected id: UUID, as state: PlaybackSystemState, _ label: String, line: UInt = #line) throws {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: c.rig.engine.outputDevices))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: Self.first)
        let profiles = ProductProfileController(engine: engine, storageURL: c.rig.root.appendingPathComponent("profiles.json"))
        XCTAssertEqual(profiles.selectedSystemProfileID, id, label, line: line)
        profiles.restoreSelectedLayers()
        XCTAssertNil(profiles.lastErrorDescription, label, line: line)
        XCTAssertNil(profiles.storedCrossoverBlock, label, line: line)
        XCTAssertEqual(engine.bassManagementConfiguration, state.bassManagement, "\(label): bass", line: line)
        XCTAssertEqual(engine.outputDeviceProfileConfiguration, state.outputDeviceProfile, "\(label): profile", line: line)
        XCTAssertEqual(engine.roomCorrectionConfiguration, state.roomCorrection, "\(label): correction", line: line)
        XCTAssertEqual(engine.speakerRoutingConfiguration, state.speakerRouting, "\(label): routing", line: line)
    }

    /// A design or a compiled group made again is equal in everything but the ids it was given.
    private func plain(_ room: RoomCorrectionConfiguration?) -> RoomCorrectionConfiguration? {
        var room = room
        room?.lanes?.design.id = Self.anyID
        return room
    }

    private func plain(_ routing: SpeakerRoutingConfiguration?) -> SpeakerRoutingConfiguration? {
        guard var routing else { return nil }
        for i in routing.speakers.indices {
            routing.speakers[i].id = Self.anyID
            for j in routing.speakers[i].ways.indices { routing.speakers[i].ways[j].id = Self.anyID }
        }
        return routing
    }

    private static let anyID = UUID()

    private func reopened(_ c: Case) -> SystemSetupFlowModel {
        let model = SystemSetupFlowModel(
            engine: c.rig.engine, profiles: c.rig.profiles, microphone: c.rig.microphone, calibration: c.rig.calibration,
            sessions: SystemSetupSessionStore(directory: c.rig.root.appendingPathComponent("sessions")),
            roomProjectsDirectory: c.rig.root.appendingPathComponent("RoomCorrection"),
            abxDirectory: c.rig.root.appendingPathComponent("ABX"), abxSwitchHold: 0)
        model.outputGroupsEnabled = c.shape == .group
        return model
    }

    private func wait(_ label: String, seconds: Double = 60, line: UInt = #line, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done(), "\(label): not reached in \(seconds) s", line: line)
    }

    // MARK: Every action, with everything applied

    func testNoActionWritesAnotherSystem() async throws {
        try requireGraduated(.multiDAC)
        for shape in Shape.allCases {
            for playing in [false, true] {
                let label = "\(shape), playing \(playing)"
                let c = try make(shape)
                defer { c.rig.tearDown() }
                await driveToApplied(c, label)
                let model = c.model
                if playing { try play(c) }
                let trial = try XCTUnwrap(c.stored(c.own))
                XCTAssertNotEqual(trial.roomCorrection, c.before.roomCorrection, label)
                let choices = model.choices

                await select(c.other, c, label)
                let reason = SetupSystemChangedError(systemName: "Lounge").localizedDescription
                XCTAssertEqual(model.message, reason, label)
                XCTAssertEqual(model.nextBlockedReason, reason, label)
                let desk = c.stored(c.other), live = c.rig.profiles.captureSystemState()
                XCTAssertEqual(live.bassManagement.frequencyHz, 125, label)
                let output = c.rig.engine.routeConfiguration.selectedOutputUID
                let project = model.roomProjects.project?.modifiedAt
                let state = c.rig.engine.lifecycleState

                let actions: [(String, () async throws -> Void)] = [
                    ("work out the alignment", { await model.computeAlignment() }),
                    ("apply the alignment", { model.applyAlignment() }),
                    ("revert the alignment", { model.revertAlignment() }),
                    ("work out the bass", { model.computeBass() }),
                    ("apply the bass", { await model.applyBass() }),
                    ("revert the bass", { model.revertBass() }),
                    ("apply the mono bass", { model.applyMonoBass() }),
                    ("revert the mono bass", { model.revertMonoBass() }),
                    ("use the suggested crossover", { await model.useCrossoverSuggestion() }),
                    ("prepare the correction", { model.prepareCorrection() }),
                    ("apply the correction", { await model.applyCorrection() }),
                    ("revert the correction", { model.revertCorrection() }),
                    ("compare blind", { await model.openABX() }),
                    ("keep A", { model.keepABXCandidate(.minimumPhase) }),
                    ("keep B", { model.keepABXCandidate(.mixedPhase) }),
                    ("verify", { model.runVerification() }),
                    ("measure", { await model.measureAll() }),
                    ("measure a seat again", { await model.remeasure(seatID: c.rig.calibration.seats.first?.id ?? UUID()) }),
                    ("add a seat", { model.addSeat() }),
                    ("noise", { model.toggleNoise() }),
                    ("choose the output", { model.chooseOutput(uid: Self.second) }),
                    ("add an output", { model.addOutputDevice(uid: Self.second) }),
                    ("remove an output", { model.removeOutputDevice(uid: Self.second) }),
                    ("next", { model.next() }),
                    ("save", { model.save() })]
                for (name, action) in actions {
                    model.message = nil
                    try await action()
                    XCTAssertEqual(c.stored(c.other), desk, "\(label), \(name): the other system")
                    XCTAssertEqual(c.stored(c.own), trial, "\(label), \(name): the run's own system")
                    XCTAssertEqual(c.rig.profiles.captureSystemState(), live, "\(label), \(name): what plays")
                    XCTAssertEqual(c.rig.engine.routeConfiguration.selectedOutputUID, output, "\(label), \(name)")
                    XCTAssertEqual(c.rig.engine.lifecycleState, state, "\(label), \(name)")
                    XCTAssertEqual(model.roomProjects.project?.modifiedAt, project, "\(label), \(name)")
                    XCTAssertFalse(model.isVerifying || model.isMeasuring || model.noiseIsPlaying, "\(label), \(name)")
                    XCTAssertNil(model.abx, "\(label), \(name)")
                    XCTAssertTrue(model.isRunning, "\(label), \(name)")
                    XCTAssertEqual(c.rig.profiles.systemProfiles.count, 2, "\(label), \(name)")
                    if !["use the suggested crossover", "measure a seat again", "add an output", "remove an output"].contains(name) {
                        XCTAssertEqual(model.message, reason, "\(label), \(name)")
                    }
                }
                XCTAssertThrowsError(try model.editStereoAlignment { _ in }, label)
                XCTAssertEqual(model.choices.alignmentApplied, choices.alignmentApplied, label)
                XCTAssertEqual(model.choices.bassApplied, choices.bassApplied, label)
                XCTAssertEqual(model.choices.correctionApplied, choices.correctionApplied, label)
                XCTAssertEqual(c.rig.profiles.selectedSystemProfileID, c.other, label)

                // Its own system again: the message goes, and the same buttons act on it.
                await select(c.own, c, label)
                XCTAssertNil(model.anotherSystemReason, label)
                XCTAssertNotEqual(model.message, reason, label)
                XCTAssertEqual(c.stored(c.own), trial, "\(label): the trial is still on")
                model.revertCorrection()
                XCTAssertFalse(model.choices.correctionApplied, "\(label): \(model.message ?? "")")
                await model.applyCorrection()
                XCTAssertTrue(model.choices.correctionApplied, "\(label): \(model.message ?? "")")
                XCTAssertEqual(plain(c.stored(c.own)?.roomCorrection), plain(trial.roomCorrection), label)
                XCTAssertEqual(c.stored(c.other), desk, label)
                model.cancel()
                XCTAssertNil(model.restoreFailure, label)
                c.rig.engine.transport.setSession(nil)
            }
        }
    }

    // MARK: Cancel and Close

    /// Both give the own system what they give it when it is selected, and leave the other one and what plays alone.
    func testCancelAndCloseWhileAwayPutTheOwnSystemBack() async throws {
        try requireGraduated(.multiDAC)
        for shape in Shape.allCases {
            for playing in [false, true] {
                for close in [false, true] {
                    let label = "\(shape), playing \(playing), close \(close)"
                    let c = try make(shape)
                    defer { c.rig.tearDown() }
                    await driveToApplied(c, label)
                    let model = c.model
                    if playing { try play(c) }
                    let trial = try XCTUnwrap(c.stored(c.own))
                    await select(c.other, c, label)
                    let desk = try XCTUnwrap(c.stored(c.other)), live = c.rig.profiles.captureSystemState()
                    let state = c.rig.engine.lifecycleState

                    if close { model.closeForLater() } else { model.cancel() }
                    XCTAssertNil(model.restoreFailure, label)
                    XCTAssertFalse(model.isRunning && !close, label)
                    XCTAssertEqual(c.stored(c.other), desk, "\(label): the other system")
                    XCTAssertEqual(c.rig.profiles.captureSystemState(), live, "\(label): what plays, its high-pass included")
                    XCTAssertEqual(c.rig.engine.lifecycleState, state, label)
                    let own = try XCTUnwrap(c.stored(c.own))
                    XCTAssertEqual(own.bassManagement, c.before.bassManagement, "\(label): the bass-managed high-pass is back")
                    XCTAssertEqual(own.outputDeviceProfile, c.before.outputDeviceProfile, label)
                    XCTAssertEqual(own.speakerRouting, c.before.speakerRouting, label)
                    XCTAssertEqual(own.systemArrangement, c.before.systemArrangement, label)
                    XCTAssertEqual(own.roomCorrection, c.before.roomCorrection, label)
                    try assertRelaunches(c, selected: c.other, as: desk, "\(label), relaunch on the other")

                    await select(c.own, c, label)
                    XCTAssertNil(model.reapplyTask, "\(label): a closed run does not put its trial back")
                    XCTAssertFalse(model.isReapplying, label)
                    XCTAssertEqual(c.rig.engine.bassManagementConfiguration, c.before.bassManagement, label)
                    XCTAssertEqual(c.rig.engine.speakerRoutingConfiguration, c.before.speakerRouting, label)
                    XCTAssertEqual(c.rig.engine.roomCorrectionConfiguration, c.before.roomCorrection, label)
                    try assertRelaunches(c, selected: c.own, as: c.before, "\(label), relaunch on its own")
                    c.rig.engine.transport.setSession(nil)
                    c.rig.engine.stop()
                    let resumed = reopened(c)
                    resumed.begin()
                    guard close else {
                        XCTAssertNil(resumed.reapplyTask, "\(label): a cancelled run is gone")
                        resumed.cancel()
                        continue
                    }
                    await resumed.reapplyTask?.value
                    XCTAssertEqual(resumed.message, "Your trial settings are back.", label)
                    XCTAssertTrue(resumed.choices.correctionApplied, "\(label): \(resumed.message ?? "")")
                    XCTAssertEqual(plain(c.stored(c.own)?.roomCorrection), plain(trial.roomCorrection), label)
                    XCTAssertEqual(c.stored(c.other), desk, label)
                    resumed.cancel()
                    XCTAssertEqual(c.stored(c.own)?.bassManagement, c.before.bassManagement, label)
                }
            }
        }
    }

    /// The old Cancel while the own system is selected gives the same stored state, so the two ways cannot drift apart.
    func testCancelWhileAwayStoresWhatCancelStoresAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        for shape in Shape.allCases {
            for rate in Self.rates {
                let label = "\(shape), \(rate) Hz"
                var ends: [PlaybackSystemState?] = []
                for away in rate == 48_000 ? [false, true] : [true] {
                    let c = try make(shape, rate: rate)
                    defer { c.rig.tearDown() }
                    await driveToBass(c, label)
                    c.model.computeBass()
                    await c.model.applyBass()
                    XCTAssertTrue(c.model.choices.bassApplied, "\(label): \(c.model.message ?? "")")
                    XCTAssertNotEqual(c.stored(c.own), c.before, label)
                    if away { await select(c.other, c, label) }
                    c.model.cancel()
                    if away { await select(c.own, c, label) }
                    XCTAssertEqual(c.stored(c.own)?.bassManagement, c.before.bassManagement, label)
                    // Cancel on its own system leaves a group's measured levels in the routing until S6g (G30, G46).
                    if away || shape == .oneDevice {
                        XCTAssertEqual(c.stored(c.own)?.speakerRouting, c.before.speakerRouting, label)
                    }
                    XCTAssertEqual(c.stored(c.own)?.outputDeviceProfile, c.before.outputDeviceProfile, label)
                    ends.append(c.rig.profiles.captureSystemState())
                }
                guard ends.count == 2 else { continue }
                XCTAssertEqual(ends[0]?.bassManagement, ends[1]?.bassManagement, label)
                XCTAssertEqual(ends[0]?.outputDeviceProfile, ends[1]?.outputDeviceProfile, label)
                XCTAssertEqual(ends[0]?.roomCorrection, ends[1]?.roomCorrection, label)
                if shape == .oneDevice { XCTAssertEqual(ends[0]?.speakerRouting, ends[1]?.speakerRouting, label) }
                XCTAssertEqual(ends[0]?.systemArrangement, ends[1]?.systemArrangement, label)
            }
        }
    }

    func testTheEarlierSettingsThatCannotBeSavedAreNamed() async throws {
        let c = try make(.oneDevice)
        defer { c.rig.tearDown() }
        await driveToBass(c, "failed save")
        let trial = c.stored(c.own)
        await select(c.other, c, "failed save")
        let live = c.rig.profiles.captureSystemState()
        struct Full: LocalizedError { var errorDescription: String? { "The disk is full." } }
        c.rig.engine.transport.setupWriteObserverForTesting = { if $0 == "profile file" { throw Full() } }
        c.model.cancel()
        c.rig.engine.transport.setupWriteObserverForTesting = nil
        let failure = c.model.restoreFailure ?? ""
        XCTAssertTrue(failure.contains("“Lounge” still has the settings of this setup"), failure)
        XCTAssertTrue(failure.contains("The disk is full."), failure)
        XCTAssertEqual(c.stored(c.own), trial, "memory matches the file")
        XCTAssertEqual(c.rig.profiles.captureSystemState(), live)
        XCTAssertFalse(c.model.isRunning)
    }

    func testARunWhoseSystemWasDeletedCanOnlyBeClosed() async throws {
        try requireGraduated(.multiDAC)
        for close in [false, true] {
            let c = try make(.group)
            defer { c.rig.tearDown() }
            await driveToBass(c, "deleted")
            c.rig.profiles.deleteSelectedSystemProfile()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(c.rig.profiles.selectedSystemProfileID, c.other)
            let live = c.rig.profiles.captureSystemState(), desk = c.stored(c.other)
            XCTAssertEqual(c.model.message, SetupSystemChangedError(systemName: "Lounge", deleted: true).localizedDescription)
            c.model.applyAlignment()
            c.model.revertAlignment()
            await c.model.applyBass()
            if close { c.model.closeForLater() } else { c.model.cancel() }
            XCTAssertNil(c.model.restoreFailure)
            XCTAssertEqual(c.rig.profiles.captureSystemState(), live)
            XCTAssertEqual(c.stored(c.other), desk)
            XCTAssertEqual(c.rig.profiles.systemProfiles.map(\.id), [c.other])
            try assertRelaunches(c, selected: c.other, as: try XCTUnwrap(desk), "deleted, close \(close)")
        }
    }

    func testARenamedSystemIsNamedByItsNewName() async throws {
        let c = try make(.oneDevice)
        defer { c.rig.tearDown() }
        c.model.begin(preset: .full)
        c.rig.profiles.renameSelectedSystemProfile(to: "Den")
        await select(c.other, c, "renamed")
        XCTAssertEqual(c.model.message, SetupSystemChangedError(systemName: "Den").localizedDescription)
        c.model.cancel()
        XCTAssertNil(c.model.restoreFailure)
    }

    // MARK: A wait that ends on another system

    /// The switch happens while the alignment, the bass or the correction is being worked out or written.
    func testADesignInProgressWritesNothingAfterASwitchOrACancel() async throws {
        try requireGraduated(.multiDAC)
        enum Interruption: CaseIterable { case switched, switchedAndBack, cancelled }
        for shape in Shape.allCases {
            for stage in SystemSetupDesignStage.inOrder {
                for how in Interruption.allCases {
                    let label = "\(shape), \(stage), \(how)"
                    let c = try make(shape)
                    defer { c.rig.tearDown() }
                    let model = c.model
                    switch stage {
                    case .alignment: await driveToMeasured(c, label)
                    case .bass: await driveToBass(c, label); model.computeBass()
                    case .correction: await driveToCorrection(c, label); model.prepareCorrection()
                    }
                    let started = model.roomProjects.project?.modifiedAt
                    let work = Task {
                        switch stage {
                        case .alignment: await model.computeAlignment(); model.applyAlignment()
                        case .bass: await model.applyBass()
                        case .correction: await model.applyCorrection()
                        }
                    }
                    await Task.yield()
                    if stage == .correction {
                        await wait(label) { model.roomProjects.project?.modifiedAt != started }
                    }
                    if how == .cancelled { model.cancel() } else {
                        XCTAssertEqual(c.rig.profiles.selectSystemProfile(c.other), .applied, label)
                    }
                    let live = c.rig.profiles.captureSystemState(), desk = c.stored(c.other), own = c.stored(c.own)
                    if how == .switchedAndBack { XCTAssertEqual(c.rig.profiles.selectSystemProfile(c.own), .applied, label) }
                    await work.value
                    XCTAssertEqual(c.stored(c.other), desk, "\(label): the other system")
                    guard how != .switchedAndBack else {
                        // It can have read the other system's lanes, rates or seats, so it is not applied.
                        XCTAssertFalse(stage == .alignment ? model.choices.alignmentApplied
                                       : stage == .bass ? model.choices.bassApplied : model.choices.correctionApplied, label)
                        XCTAssertEqual(c.stored(c.own), own, label)
                        if stage != .alignment {
                            XCTAssertEqual(model.message, SetupSystemSwitchedMeanwhileError().localizedDescription, label)
                        }
                        XCTAssertEqual(c.stored(c.own)?.roomCorrection, c.rig.engine.roomCorrectionConfiguration, label)
                        XCTAssertEqual(c.rig.engine.bassManagementConfiguration, c.stored(c.own)?.bassManagement, label)
                        model.cancel()
                        XCTAssertEqual(c.stored(c.own)?.bassManagement, c.before.bassManagement, label)
                        continue
                    }
                    XCTAssertEqual(c.rig.profiles.captureSystemState(), live, "\(label): what plays")
                    XCTAssertEqual(c.stored(c.own), own, "\(label): the run's own system")
                    if how == .switched {
                        XCTAssertEqual(model.message, SetupSystemChangedError(systemName: "Lounge").localizedDescription, label)
                        model.cancel()
                        XCTAssertEqual(c.stored(c.own)?.bassManagement, c.before.bassManagement, label)
                    }
                }
            }
        }
    }

    /// Verification that ends after a switch takes nothing off and passes nothing; it can be run again.
    func testACheckThatHeardAnotherSystemIsDiscarded() async throws {
        for back in [false, true] {
            for cancelled in [false, true] {
                let label = "back \(back), cancelled \(cancelled)"
                let c = try make(.oneDevice)
                defer { c.rig.tearDown() }
                await driveToApplied(c, label)
                let model = c.model
                model.next()
                XCTAssertEqual(model.step, .verify, "\(label): \(model.message ?? "")")
                let trial = c.stored(c.own)
                model.runVerification()
                XCTAssertTrue(model.isVerifying, label)
                XCTAssertEqual(c.rig.profiles.selectSystemProfile(c.other), .applied)
                let desk = c.stored(c.other), live = c.rig.profiles.captureSystemState()
                if back { XCTAssertEqual(c.rig.profiles.selectSystemProfile(c.own), .applied) }
                if cancelled { model.cancelVerification() }
                await wait(label) { !model.isVerifying }
                for _ in 0..<20 { await Task.yield() }
                XCTAssertEqual(c.stored(c.other), desk, label)
                XCTAssertEqual(c.stored(c.own), trial, "\(label): the correction stays")
                XCTAssertNil(model.choices.verificationPassed, label)
                XCTAssertTrue(model.choices.correctionApplied, label)
                if !back { XCTAssertEqual(c.rig.profiles.captureSystemState(), live, label) }
                model.cancel()
            }
        }
    }

    // MARK: G104, a resumed run

    /// Another system is selected before, during and after each stage of putting a trial back.
    func testAResumedTrialNeverReachesAnotherSystemAndIsFinishedOnItsOwn() async throws {
        try requireGraduated(.multiDAC)
        for shape in Shape.allCases {
            for applied in 0...2 {
                for cancelled in [false, true] {
                    let label = "\(shape), switched with \(applied) stages back, cancelled \(cancelled)"
                    let c = try make(shape)
                    defer { c.rig.tearDown() }
                    await driveToApplied(c, label)
                    let trial = try XCTUnwrap(c.stored(c.own))
                    c.model.closeForLater()
                    XCTAssertEqual(c.stored(c.own)?.bassManagement, c.before.bassManagement, label)

                    let resumed = reopened(c)
                    resumed.begin()
                    let count = {
                        [resumed.choices.alignmentApplied, resumed.choices.bassApplied, resumed.choices.correctionApplied].filter { $0 }.count
                    }
                    await wait(label) { resumed.isReapplying && count() >= applied }
                    XCTAssertEqual(count(), applied, "\(label): the switch comes while the next stage is worked out")
                    XCTAssertTrue(resumed.isReapplying, label)
                    XCTAssertEqual(c.rig.profiles.selectSystemProfile(c.other), .applied, label)
                    let desk = c.stored(c.other), live = c.rig.profiles.captureSystemState(), partly = c.stored(c.own)
                    await wait(label) { !resumed.isReapplying }
                    for _ in 0..<50 { await Task.yield() }
                    XCTAssertEqual(c.stored(c.other), desk, "\(label): the other system")
                    XCTAssertEqual(c.rig.profiles.captureSystemState(), live, "\(label): what plays")
                    XCTAssertEqual(c.stored(c.own), partly, "\(label): its own system waits")
                    XCTAssertEqual(count(), applied, label)
                    XCTAssertEqual(resumed.choices.trialToReapply, Array(SystemSetupDesignStage.inOrder.dropFirst(applied)), label)
                    XCTAssertEqual(resumed.message, SetupSystemChangedError(systemName: "Lounge").localizedDescription, label)

                    if cancelled {
                        resumed.cancel()
                        XCTAssertNil(resumed.restoreFailure, label)
                        await select(c.own, c, label)
                        XCTAssertNil(resumed.choices.trialToReapply.flatMap { _ in resumed.isReapplying ? true : nil }, label)
                        XCTAssertEqual(c.stored(c.own)?.roomCorrection, c.before.roomCorrection, label)
                        XCTAssertEqual(c.stored(c.own)?.speakerRouting, c.before.speakerRouting, label)
                        XCTAssertEqual(c.stored(c.own)?.outputDeviceProfile, c.before.outputDeviceProfile, label)
                        continue
                    }
                    await select(c.own, c, label)
                    await wait(label) { resumed.choices.trialToReapply == nil && !resumed.isReapplying }
                    XCTAssertEqual(resumed.message, "Your trial settings are back.", label)
                    XCTAssertEqual(count(), 3, label)
                    let own = try XCTUnwrap(c.stored(c.own))
                    XCTAssertEqual(plain(own.roomCorrection), plain(trial.roomCorrection), label)
                    XCTAssertEqual(plain(own.speakerRouting), plain(trial.speakerRouting), label)
                    XCTAssertEqual(own.outputDeviceProfile, trial.outputDeviceProfile, label)
                    XCTAssertEqual(c.stored(c.other), desk, label)
                    try assertRelaunches(c, selected: c.own, as: own, label)
                    resumed.cancel()
                }
            }
        }
    }

    /// Closed again before all of the trial was back: the next resume puts all of it back.
    func testAResumedTrialClosedHalfwayIsWholeAtTheNextResume() async throws {
        try requireGraduated(.multiDAC)
        let c = try make(.group)
        defer { c.rig.tearDown() }
        await driveToApplied(c, "halfway")
        let trial = try XCTUnwrap(c.stored(c.own))
        c.model.closeForLater()
        let half = reopened(c)
        half.begin()
        await wait("halfway") { half.choices.alignmentApplied }
        XCTAssertTrue(half.isReapplying)
        half.closeForLater()
        let closed = c.stored(c.own)
        await half.reapplyTask?.value
        XCTAssertEqual(c.stored(c.own), closed, "nothing arrives after Close")
        XCTAssertEqual(c.stored(c.own)?.roomCorrection, c.before.roomCorrection)
        let whole = reopened(c)
        whole.begin()
        await whole.reapplyTask?.value
        XCTAssertEqual(whole.message, "Your trial settings are back.")
        XCTAssertEqual(plain(c.stored(c.own)?.speakerRouting), plain(trial.speakerRouting))
        XCTAssertEqual(plain(c.stored(c.own)?.roomCorrection), plain(trial.roomCorrection))
        whole.cancel()
    }

    /// E39 S6g: Close while the resume is still putting the speakers in use. The kept measurements are the run's only ones.
    func testCloseWhileAResumeStartsPlaybackKeepsTheMeasurements() async throws {
        try requireGraduated(.multiDAC)
        let label = "close during a resume"
        let c = try make(.group)
        defer { c.rig.tearDown() }
        await driveToApplied(c, label)
        c.model.closeForLater()
        XCTAssertNil(c.model.restoreFailure)
        let kept = c.rig.root.appendingPathComponent("sessions/KeptCampaigns/\(c.own.uuidString.lowercased()).json")
        let archive = try Data(contentsOf: kept)

        // The other device leads by now, and it plays: the resume needs a stop and a start.
        var swapped = arrangement(.group)
        swapped.outputs.group.leaderUID = Self.second
        swapped.speakers = [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(Self.second, 0))),
                            ArrangedSpeaker(role: .frontRight, feed: .direct(ep(Self.second, 1)))]
        swapped.subOutputs = [ep(Self.first, 0)]
        let base = c.rig.profiles.captureSystemState()
        try SystemArrangementApplier.apply(
            swapped, base: base, topologyPreset: .current(from: base), profiles: c.rig.profiles, engine: c.rig.engine)
        let between = try XCTUnwrap(c.stored(c.own))
        try play(c)
        let release = MainActorBox(false)
        c.rig.engine.transport.setupChangeStart = { _ in
            while !release.value { try? await Task.sleep(for: .milliseconds(1)) }
        }
        let resumed = reopened(c)
        resumed.begin()
        XCTAssertTrue(resumed.isChangingSetup, "\(label): \(resumed.message ?? "")")
        resumed.closeForLater()
        release.value = true
        await wait(label) { !resumed.isChangingSetup }
        XCTAssertNil(resumed.restoreFailure)
        XCTAssertEqual(c.stored(c.own), between, label)
        XCTAssertEqual(try Data(contentsOf: kept), archive, "\(label): untouched")

        let again = reopened(c)
        again.begin()
        await wait(label) { !again.isChangingSetup }
        await again.reapplyTask?.value
        XCTAssertTrue(again.choices.correctionApplied, "\(label): \(again.message ?? "")")
        again.cancel()
        await wait(label) { !again.isChangingSetup }
        XCTAssertEqual(c.stored(c.own), between, label)
    }

    /// E39 S6i, G108: a device is off at the resume. The measurements wait for it, also over another Close.
    func testARunWhoseDeviceIsOffKeepsItsMeasurementsForTheNextResume() async throws {
        try requireGraduated(.multiDAC)
        for closesAgain in [false, true] {
            let label = "closes again \(closesAgain)"
            let c = try make(.group)
            defer { c.rig.tearDown() }
            await driveToMeasured(c, label)
            let step = c.model.step
            XCTAssertGreaterThan(step.index, SystemSetupStep.measure.index, label)
            c.model.closeForLater()
            c.rig.unplugged.uids = [Self.second]
            _ = try c.rig.engine.refreshOutputDevices()

            var resumed = reopened(c)
            resumed.begin()
            XCTAssertLessThanOrEqual(resumed.step.index, SystemSetupStep.topology.index, label)
            XCTAssertTrue(resumed.message?.contains("Your measurements are kept") == true, resumed.message ?? "")
            if closesAgain {
                resumed.closeForLater()
                resumed = reopened(c)
                resumed.begin()
                XCTAssertTrue(resumed.message?.contains("Your measurements are kept") == true, resumed.message ?? "")
                resumed.closeForLater()
                resumed = reopened(c)
            }
            c.rig.unplugged.uids = []
            _ = try c.rig.engine.refreshOutputDevices()
            if closesAgain { resumed.begin() } else {
                resumed.next()
                if resumed.step == .topology { resumed.next() }
            }
            await wait(label) { !resumed.isChangingSetup }
            XCTAssertEqual(resumed.step, step, "\(label): \(resumed.message ?? "")")
            XCTAssertNil(resumed.measureProgress.next, "\(label): everything is measured")
            XCTAssertFalse(resumed.choices.measurementIDs.isEmpty, label)
            await resumed.computeAlignment()
            XCTAssertNotNil(resumed.alignment, "\(label): \(resumed.message ?? "")")
            resumed.cancel()
            await wait(label) { !resumed.isChangingSetup }
            XCTAssertNil(resumed.restoreFailure, label)
            XCTAssertEqual(c.stored(c.own), c.before, label)
        }
    }

    /// The app ends, without Close, while another system is selected and part of the trial is back: the next resume puts all
    /// of it back, not only the stages that were still waiting.
    func testAResumedTrialInterruptedByAQuitIsWholeAtTheNextResume() async throws {
        try requireGraduated(.multiDAC)
        for shape in Shape.allCases {
            for applied in 1...2 {
                let label = "\(shape), quit with \(applied) stages back"
                let c = try make(shape)
                defer { c.rig.tearDown() }
                await driveToApplied(c, label)
                let trial = try XCTUnwrap(c.stored(c.own))
                c.model.closeForLater()
                var half: SystemSetupFlowModel? = reopened(c)
                weak let gone = half
                half?.begin()
                let count = { [weak half] in
                    guard let choices = half?.choices else { return -1 }
                    return [choices.alignmentApplied, choices.bassApplied, choices.correctionApplied].filter { $0 }.count
                }
                await wait(label) { [weak half] in half?.isReapplying == true && count() >= applied }
                XCTAssertEqual(c.rig.profiles.selectSystemProfile(c.other), .applied, label)
                await wait(label) { [weak half] in half?.isReapplying == false }
                XCTAssertEqual(half?.choices.trialToReapply, Array(SystemSetupDesignStage.inOrder.dropFirst(applied)), label)
                await half?.reapplyTask?.value
                half = nil
                for _ in 0..<50 { await Task.yield() }
                XCTAssertNil(gone, "\(label): nothing of the old run is left to go on with it")
                await select(c.own, c, label)

                let whole = reopened(c)
                whole.begin()
                XCTAssertEqual(whole.choices.trialToReapply, SystemSetupDesignStage.inOrder, label)
                await whole.reapplyTask?.value
                XCTAssertEqual(whole.message, "Your trial settings are back.", label)
                XCTAssertEqual(plain(c.stored(c.own)?.speakerRouting), plain(trial.speakerRouting), label)
                XCTAssertEqual(plain(c.stored(c.own)?.roomCorrection), plain(trial.roomCorrection), label)
                XCTAssertEqual(c.stored(c.own)?.outputDeviceProfile, trial.outputDeviceProfile, label)
                whole.cancel()
            }
        }
    }

    // MARK: The crossover check after a design's last wait

    /// The system stores a high-pass the engine does not hold, from the moment the design has started.
    private func losesItsCrossover(_ c: Case) throws -> StoredCrossoverMissingError {
        let playing = c.rig.engine.speakerRoutingConfiguration
        var stored = playing ?? SpeakerRoutingTemplate.mainsPlusSub.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(Self.first, 0)]), .init(lane: 1, name: "Right", endpoints: [ep(Self.first, 1)])],
            crossoverHz: [])!
        stored.speakers[0].ways[0].highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 80)
        var state = try XCTUnwrap(c.stored(c.own))
        state.speakerRouting = stored
        try c.rig.profiles.storeSystemState(state, for: c.own, keepOnFailure: false)
        return try XCTUnwrap(c.rig.profiles.storedCrossoverBlock)
    }

    func testADesignIsNotAppliedWhenTheCrossoverIsLostMeanwhile() async throws {
        try requireGraduated(.multiDAC)
        enum Path: CaseIterable { case bass, lanes, timingOnly, filter }
        for shape in Shape.allCases {
            for path in Path.allCases where !(shape == .group && path == .filter) { // a group always has lanes
                let label = "\(shape), \(path)"
                let c = try make(shape, seats: path == .timingOnly ? 3 : 1)
                defer { c.rig.tearDown() }
                let model = c.model
                if path == .bass {
                    await driveToBass(c, label)
                    model.computeBass()
                } else {
                    if path == .timingOnly { model.timingOnlyEnabled = true }
                    await driveToCorrection(c, label)
                    if path == .timingOnly {
                        while model.step != .measure { model.back() }
                        model.addSeat()
                        model.addSeat()
                        await model.measureAll()
                        while model.step != .correction { model.next() }
                        model.chooseCorrectionKind(.timingOnly)
                    }
                    // With no output device profile there are no lanes: the project's filter is designed. It is refused over
                    // joint bass, so that goes first.
                    if path == .filter { model.revertBass() }
                    if path == .filter { try c.rig.profiles.replaceSelectedSystemOutputDeviceProfile(nil) }
                    model.prepareCorrection()
                }
                let project = model.roomProjects.project?.modifiedAt
                let work = Task { if path == .bass { await model.applyBass() } else { await model.applyCorrection() } }
                await Task.yield()
                if path == .lanes || path == .filter {
                    await wait(label) { model.roomProjects.project?.modifiedAt != project }
                }
                let block = try losesItsCrossover(c)
                let live = c.rig.profiles.captureSystemState(), stored = c.stored(c.own)
                await work.value
                XCTAssertEqual(model.message, block.localizedDescription, label)
                XCTAssertFalse(path == .bass ? model.choices.bassApplied : model.choices.correctionApplied, label)
                XCTAssertEqual(c.rig.profiles.captureSystemState(), live, "\(label): what plays")
                XCTAssertEqual(c.stored(c.own), stored, "\(label): what is stored")
            }
        }
    }
}
