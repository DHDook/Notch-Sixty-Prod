import Observation
import XCTest
@testable import NotchSixty

/// E39 S6b (G29): applying the speakers again ends a trial (alignment, bass, correction) made on an output group, and
/// nothing of it is written onto the new speakers. With `e39.multi-dac` off a stored group changes nothing.
@MainActor
final class E39GroupTrialTests: XCTestCase {
    private nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let first = OfflineSetupRig.outputUID
    private static let second = "e39-second-dac"
    private static let newCrossoverHz = 110.0
    private let flags = FeatureFlags()

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
    }

    override func tearDown() async throws {
        flags.resetOverrides()
    }

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func rig(rate: Double = 48_000) throws -> OfflineSetupRig {
        let rig = try OfflineSetupRig(rate: rate, seats: 1, outputChannels: 2,
                                      extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil)])
        rig.calibration.groupLatencySeconds = { _ in nil }
        rig.model.outputGroupsEnabled = true
        return rig
    }

    private func begin(_ rig: OfflineSetupRig) {
        rig.model.begin(preset: .full)
        rig.model.chooseOutput(uid: Self.first)
    }

    /// From the Output step to the Measure step.
    private func walk(_ rig: OfflineSetupRig, bass: BassHandling, _ label: String) {
        let model = rig.model
        model.next()
        model.chooseBass(bass)
        if bass == .dspToSubOutputs { model.chooseSubOutput(index: 0, endpoint: ep(Self.second, 0)) }
        model.next()
        model.selectMicrophone(uid: OfflineSetupRig.inputUID)
        model.acceptSweepLevel(measuredSPLdBC: 75)
        model.next()
        model.next()
        XCTAssertEqual(model.step, .measure, "\(label): \(model.message ?? "")")
        model.prepareMeasure()
    }

    private func measureAndAlign(_ rig: OfflineSetupRig, _ label: String) async {
        let model = rig.model
        await model.measureAll()
        XCTAssertNil(model.measureProgress.next, "\(label): \(model.message ?? "")")
        model.next()
        await model.computeAlignment()
        model.applyAlignment()
        XCTAssertTrue(model.choices.alignmentApplied, "\(label): \(model.message ?? "")")
        model.next()
        XCTAssertEqual(model.step, .bass, "\(label): \(model.message ?? "")")
    }

    private func applyBass(_ rig: OfflineSetupRig, _ label: String) async {
        rig.model.computeBass()
        await rig.model.applyBass()
        XCTAssertTrue(rig.model.choices.bassApplied, "\(label): \(rig.model.message ?? "")")
    }

    private func applyCorrection(_ rig: OfflineSetupRig, _ label: String) async {
        rig.model.next()
        rig.model.prepareCorrection()
        await rig.model.applyCorrection()
        XCTAssertTrue(rig.model.choices.correctionApplied, "\(label): \(rig.model.message ?? "")")
    }

    private func backToOutput(_ rig: OfflineSetupRig) {
        while rig.model.step != .output { rig.model.back() }
    }

    // MARK: Speakers applied again

    /// The bass step's Revert would overwrite the new crossover and leave the old bass lanes in room correction.
    func testMonoBassOnOneDeviceAfterAGroupsBassTrialKeepsTheNewCrossoverAtEveryRate() async throws {
        for rate in Self.rates {
            for withCorrection in [false, true] {
                let label = "\(rate) Hz, correction \(withCorrection)"
                let rig = try rig(rate: rate)
                defer { rig.tearDown() }
                let model = rig.model
                try apply(grouped(), rig) // the setup starts from a group
                let roomBefore = rig.engine.roomCorrectionConfiguration
                begin(rig)
                if model.outputGroup?.isSingleDevice != false { model.addOutputDevice(uid: Self.second) }
                walk(rig, bass: .dspToSubOutputs, label)
                XCTAssertTrue(rig.calibration.measuresOutputGroup, label)
                await measureAndAlign(rig, label)
                await applyBass(rig, label)
                XCTAssertNotNil(rig.engine.roomCorrectionConfiguration.lanes, label)
                if withCorrection { await applyCorrection(rig, label) }

                backToOutput(rig)
                model.removeOutputDevice(uid: Self.second)
                model.next()
                model.chooseBass(.dspMonoToMains)
                model.topologyPreset.crossoverHz = Self.newCrossoverHz
                model.next()
                XCTAssertNotEqual(model.step, .topology, "\(label): \(model.message ?? "")")
                XCTAssertFalse(model.choices.alignmentApplied, label)
                XCTAssertFalse(model.choices.bassApplied, label)
                XCTAssertFalse(model.choices.correctionApplied, label)
                XCTAssertEqual(rig.engine.roomCorrectionConfiguration, roomBefore, "\(label): the old lanes are gone")
                XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled, label)
                XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, Self.newCrossoverHz, label)

                // The old group's snapshots are dropped: Revert cannot write its lanes or calibration back.
                // (Mono bass Revert with nothing applied, disabled in the UI, goes to the setup's starting crossover.)
                let settled = rig.profiles.captureSystemState()
                model.revertAlignment()
                model.revertBass()
                XCTAssertEqual(rig.engine.roomCorrectionConfiguration, roomBefore, label)
                XCTAssertEqual(rig.profiles.captureSystemState().outputDeviceProfile, settled.outputDeviceProfile, label)
            }
        }
    }

    func testJoiningAGroupEndsTheOneDeviceTrial() async throws {
        for withBass in [false, true] {
            let label = "mono bass applied: \(withBass)"
            let rig = try rig()
            defer { rig.tearDown() }
            let model = rig.model
            let roomBefore = rig.engine.roomCorrectionConfiguration
            begin(rig)
            walk(rig, bass: .dspMonoToMains, label)
            XCTAssertFalse(rig.calibration.measuresOutputGroup, label)
            await measureAndAlign(rig, label)
            if withBass { await applyBass(rig, label) }

            backToOutput(rig)
            model.addOutputDevice(uid: Self.second)
            model.next()
            model.chooseBass(.dspToSubOutputs)
            model.chooseSubOutput(index: 0, endpoint: ep(Self.second, 0))
            model.topologyPreset.crossoverHz = Self.newCrossoverHz
            model.next()
            XCTAssertNotEqual(model.step, .topology, "\(label): \(model.message ?? "")")
            XCTAssertEqual(rig.engine.activeOutputGroup?.deviceUIDs, [Self.first, Self.second], label)
            XCTAssertTrue(rig.calibration.measuresOutputGroup, label)
            XCTAssertFalse(model.choices.alignmentApplied, label)
            XCTAssertFalse(model.choices.bassApplied, label)
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration, roomBefore, label)
            let routing = rig.engine.speakerRoutingConfiguration
            model.revertAlignment()
            model.revertBass()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing, label)
            XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, Self.newCrossoverHz, label)
            XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled, label)
        }
    }

    // MARK: Revert order

    /// Bass applied while the alignment is off, then the alignment: its Revert takes both off and leaves no bass values.
    func testRevertingAnAlignmentMadeOverBassLeavesNoBassValues() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        begin(rig)
        model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "revert order")
        let wired = rig.engine.speakerRoutingConfiguration
        await measureAndAlign(rig, "revert order")
        await applyBass(rig, "revert order")
        model.revertAlignment()
        XCTAssertFalse(model.choices.bassApplied)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, wired)

        await applyBass(rig, "bass again")
        // The rig's sub needs no gain, so a value stands in for what the bass step writes to it in a real room.
        var tuned = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        let sub = try XCTUnwrap(tuned.speakers.firstIndex { $0.source.kind == .sub })
        tuned.speakers[sub].ways[0].trimDB = -6
        try rig.profiles.replaceSelectedSystemSpeakerRouting(tuned)
        model.applyAlignment()
        XCTAssertTrue(model.choices.alignmentApplied, model.message ?? "")
        model.revertAlignment()
        XCTAssertFalse(model.choices.alignmentApplied)
        XCTAssertFalse(model.choices.bassApplied)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, wired)
    }

    // MARK: Undo and snapshots around a group's calibration (E31 S7)

    /// The Speakers page's history, driven as the page drives it.
    private func speakersHistory(_ rig: OfflineSetupRig) -> (EditHistory<SpeakersPageEditState>, UndoManager) {
        let undo = UndoManager()
        undo.groupsByEvent = false
        let history = EditHistory<SpeakersPageEditState>()
        history.configure(
            undoManager: undo,
            live: { SpeakersPageEditState.current(engine: rig.engine, profiles: rig.profiles) },
            apply: { try SpeakersPageEditState.apply($0, engine: rig.engine, profiles: rig.profiles) })
        return (history, undo)
    }

    func testUndoAndRedoCarryAGroupsAlignmentAtEveryRate() async throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let rig = try rig(rate: rate)
            defer { rig.tearDown() }
            begin(rig)
            rig.model.addOutputDevice(uid: Self.second)
            walk(rig, bass: .dspToSubOutputs, label)
            let wired = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            let group = try XCTUnwrap(rig.engine.activeOutputGroup, label)
            let (history, undo) = speakersHistory(rig)
            await measureAndAlign(rig, label)
            let aligned = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            XCTAssertNotEqual(aligned, wired, label)
            history.observeEdit(describe: SpeakersPageEditState.describe)
            XCTAssertTrue(undo.canUndo, label)

            undo.undo()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, wired, "\(label): undo takes the alignment off")
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.speakerRouting, wired, "\(label): and stores it")
            XCTAssertEqual(rig.engine.activeOutputGroup, group, label)
            XCTAssertTrue(rig.calibration.measuresOutputGroup, label)
            undo.redo()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, aligned, "\(label): redo puts it back")
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.speakerRouting, aligned, label)
            rig.model.revertAlignment()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, wired, "\(label): Revert still works after them")
        }
    }

    /// A snapshot holds the speaker routing (S6d), so a restore keeps a group's calibration, or puts back the saved one.
    func testASnapshotRestoreBringsBackAGroupsAlignment() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        begin(rig)
        rig.model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "snapshot")
        await measureAndAlign(rig, "snapshot")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("E39-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ConfigurationSnapshotStore(url: url)
        let snapshots = ConfigurationSnapshotService(engine: rig.engine, profiles: rig.profiles, store: store)
        let aligned = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        let group = try XCTUnwrap(rig.engine.activeOutputGroup)
        let crossover = rig.engine.bassManagementConfiguration.frequencyHz
        let saved = snapshots.save(named: "A")
        var bass = rig.engine.bassManagementConfiguration
        bass.frequencyHz = Self.newCrossoverHz
        try rig.profiles.replaceSelectedSystemBassManagement(bass)

        try snapshots.restore(saved.id)
        XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, crossover)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, aligned)
        // The restore publishes the arrangement's own copy of the group (with its channel counts, G52): same devices, same leader.
        XCTAssertEqual(rig.engine.activeOutputGroup?.deviceUIDs, group.deviceUIDs)
        XCTAssertEqual(rig.engine.activeOutputGroup?.leaderUID, group.leaderUID)
        rig.model.revertAlignment()
        XCTAssertFalse(rig.model.choices.alignmentApplied, rig.model.message ?? "")
        XCTAssertNotEqual(rig.engine.speakerRoutingConfiguration, aligned)
        try snapshots.restore(saved.id)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, aligned, "the saved calibration is back")
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.speakerRouting, aligned)
    }

    /// G57: a snapshot from before Bass was applied, restored after it, stores its levels with its own room correction.
    func testASnapshotFromBeforeTheBassStoresLevelsAndRoomLanesThatBelongTogether() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        begin(rig)
        rig.model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "bass snapshot")
        await measureAndAlign(rig, "bass snapshot")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("E39-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let snapshots = ConfigurationSnapshotService(
            engine: rig.engine, profiles: rig.profiles, store: ConfigurationSnapshotStore(url: url))
        let before = snapshots.save(named: "Before bass")
        let levels = rig.engine.speakerRoutingConfiguration, room = rig.engine.roomCorrectionConfiguration
        await applyBass(rig, "bass snapshot")
        let after = snapshots.save(named: "With bass")
        let bassLevels = rig.engine.speakerRoutingConfiguration, bassRoom = rig.engine.roomCorrectionConfiguration
        XCTAssertNotEqual(room, bassRoom)
        // A snapshot names its lanes and does not hold them, so the one with the bass is restored while they are installed.
        for (snapshot, routing, correction) in [(after, bassLevels, bassRoom), (before, levels, room)] {
            try snapshots.restore(snapshot.id)
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing, snapshot.name)
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration, correction, snapshot.name)
            let stored = rig.profiles.selectedSystemProfile?.state
            XCTAssertEqual(stored?.speakerRouting, routing, snapshot.name)
            XCTAssertEqual(stored?.roomCorrection, correction, snapshot.name)
            try assertRelaunches(rig, snapshot.name)
        }
    }

    // MARK: Saved with the Playback System (S6d)

    /// The next launch: a new engine and controller on the same profile file.
    private func assertRelaunches(_ rig: OfflineSetupRig, _ label: String) throws {
        let live = rig.engine
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: live.outputDevices))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: Self.first)
        let profiles = ProductProfileController(engine: engine, storageURL: rig.root.appendingPathComponent("profiles.json"))
        profiles.restoreSelectedLayers()
        XCTAssertNil(profiles.lastErrorDescription, label)
        XCTAssertNil(profiles.storedCrossoverBlock, label)
        XCTAssertNotNil(live.speakerRoutingConfiguration, label)
        XCTAssertEqual(engine.speakerRoutingConfiguration, live.speakerRoutingConfiguration, "\(label): speakers")
        XCTAssertEqual(engine.roomCorrectionConfiguration, live.roomCorrectionConfiguration, "\(label): correction")
        XCTAssertEqual(engine.bassManagementConfiguration, live.bassManagementConfiguration, "\(label): bass")
        XCTAssertEqual(engine.activeOutputGroup?.deviceUIDs, live.activeOutputGroup?.deviceUIDs, label)
        XCTAssertEqual(engine.activeOutputGroup?.leaderUID, live.activeOutputGroup?.leaderUID, label)
    }

    func testAGroupsCalibrationAndItsRevertSurviveARelaunchAtEveryRate() async throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let rig = try rig(rate: rate)
            defer { rig.tearDown() }
            begin(rig)
            rig.model.addOutputDevice(uid: Self.second)
            walk(rig, bass: .dspToSubOutputs, label)
            let wired = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            let roomBefore = rig.engine.roomCorrectionConfiguration
            try assertRelaunches(rig, "\(label), wired")
            await measureAndAlign(rig, label)
            XCTAssertNotEqual(rig.engine.speakerRoutingConfiguration, wired, label)
            try assertRelaunches(rig, "\(label), aligned")
            await applyBass(rig, label)
            try assertRelaunches(rig, "\(label), bass")
            await applyCorrection(rig, label)
            XCTAssertNotEqual(rig.engine.roomCorrectionConfiguration, roomBefore, label)
            try assertRelaunches(rig, "\(label), corrected")

            rig.model.revertCorrection()
            rig.model.revertAlignment()
            XCTAssertFalse(rig.model.choices.alignmentApplied, "\(label): \(rig.model.message ?? "")")
            XCTAssertFalse(rig.model.choices.bassApplied, label)
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, wired, label)
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration, roomBefore, label)
            try assertRelaunches(rig, "\(label), reverted")
        }
    }

    /// A calibration the profile file refuses is not left playing.
    func testACalibrationThatCannotBeStoredChangesNothing() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        begin(rig)
        rig.model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "refused store")
        await rig.model.measureAll()
        rig.model.next()
        await rig.model.computeAlignment()
        let routing = rig.engine.speakerRoutingConfiguration
        let stored = rig.profiles.selectedSystemProfile?.state
        let file = rig.root.appendingPathComponent("profiles.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file.appendingPathComponent("x"), withIntermediateDirectories: true)
        rig.model.applyAlignment()
        XCTAssertFalse(rig.model.choices.alignmentApplied)
        XCTAssertNotNil(rig.model.message)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state, stored)
        try FileManager.default.removeItem(at: file)
        rig.model.applyAlignment()
        XCTAssertTrue(rig.model.choices.alignmentApplied, rig.model.message ?? "")
        try assertRelaunches(rig, "stored again")
    }

    /// The file stops taking writes while the bass step is applied: the levels and the room lanes are stored together, so
    /// neither stays, and the step can be applied again once the file can be written.
    func testABassStepThatCannotBeStoredLeavesNothingBehind() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        begin(rig)
        rig.model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "half stored")
        await measureAndAlign(rig, "half stored")
        // The rig's sub needs no gain, so another value makes the bass step's levels a change.
        var tuned = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        tuned.speakers[try XCTUnwrap(tuned.speakers.firstIndex { $0.source.kind == .sub })].ways[0].trimDB = -6
        try rig.profiles.replaceSelectedSystemSpeakerRouting(tuned)
        let aligned = rig.engine.speakerRoutingConfiguration
        let room = rig.engine.roomCorrectionConfiguration
        rig.model.computeBass()
        let file = rig.root.appendingPathComponent("profiles.json")
        withObservationTracking { _ = rig.engine.roomCorrectionConfiguration } onChange: {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.createDirectory(at: file.appendingPathComponent("x"), withIntermediateDirectories: true)
        }
        let stored = rig.profiles.selectedSystemProfile?.state
        await rig.model.applyBass()
        XCTAssertNil(try? Data(contentsOf: file), "the file was blocked while the step was applied")
        XCTAssertFalse(rig.model.choices.bassApplied)
        XCTAssertNotNil(rig.model.message)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, aligned)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, room)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state, stored)
        rig.model.next()
        XCTAssertEqual(rig.model.step, .bass)

        try FileManager.default.removeItem(at: file)
        await rig.model.applyBass()
        XCTAssertTrue(rig.model.choices.bassApplied, rig.model.message ?? "")
        XCTAssertNotEqual(rig.engine.speakerRoutingConfiguration, aligned)
        XCTAssertNotEqual(rig.engine.roomCorrectionConfiguration, room)
        try assertRelaunches(rig, "bass applied again")
        rig.model.revertBass()
        XCTAssertFalse(rig.model.choices.bassApplied, rig.model.message ?? "")
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, aligned)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, room)
        try assertRelaunches(rig, "bass taken off")
    }

    /// The selected system stores a crossover the engine does not hold, while the engine still plays a measured group:
    /// measuring, applying and reverting are refused and nothing changes.
    func testNothingIsMeasuredOrAppliedWhileAStoredCrossoverIsNotLoaded() async throws {
        for (bassApplied, corrected) in [(false, false), (true, false), (true, true)] {
            let label = "bass applied \(bassApplied), corrected \(corrected)"
            let rig = try rig()
            defer { rig.tearDown() }
            let model = rig.model
            begin(rig)
            model.addOutputDevice(uid: Self.second)
            walk(rig, bass: .dspToSubOutputs, label)
            await measureAndAlign(rig, label)
            model.computeBass()
            if bassApplied { await applyBass(rig, label) }
            if corrected {
                await applyCorrection(rig, label)
                await model.openABX()
                let controller = try XCTUnwrap(model.abx, "\(label): \(model.message ?? "")")
                try rig.runABXTrials(correct: true)
                controller.submitPreference(.a)
                XCTAssertEqual(controller.phase, .finished, label)
            }
            let design = try XCTUnwrap(rig.profiles.measurementProfile, label)
            let snapshot = rig.profiles.measurementCalibrationSnapshot()
            XCTAssertNil(rig.calibration.outputGroupRefusal, label)

            // The system stores a high-pass the engine lacks. (Deleting the group's system no longer leads here: S6f, G62.)
            let measured = try XCTUnwrap(rig.engine.speakerRoutingConfiguration, label)
            var withCrossover = measured
            withCrossover.speakers[0].ways[0].highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 80)
            try rig.profiles.replaceSelectedSystemSpeakerRouting(withCrossover)
            try rig.engine.replaceSpeakerRoutingConfiguration(measured)
            let block = try XCTUnwrap(rig.profiles.storedCrossoverBlock, label)
            XCTAssertTrue(rig.calibration.measuresOutputGroup, label)
            let stored = rig.profiles.selectedSystemProfile?.state
            let routing = rig.engine.speakerRoutingConfiguration
            let room = rig.engine.roomCorrectionConfiguration
            let bass = rig.engine.bassManagementConfiguration
            let project = model.roomProjects.project
            func assertRefused(_ what: String) {
                XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing, "\(label), \(what)")
                XCTAssertEqual(rig.engine.roomCorrectionConfiguration, room, "\(label), \(what)")
                XCTAssertEqual(rig.engine.bassManagementConfiguration, bass, "\(label), \(what)")
                XCTAssertEqual(rig.profiles.selectedSystemProfile?.state, stored, "\(label), \(what)")
                XCTAssertEqual(model.roomProjects.project, project, "\(label), \(what)")
            }
            func assertThrowsBlock(_ what: String, _ body: () throws -> Void) {
                XCTAssertThrowsError(try body(), "\(label), \(what)") {
                    XCTAssertEqual($0 as? StoredCrossoverMissingError, block, "\(label), \(what)")
                }
                assertRefused(what)
            }
            XCTAssertEqual(rig.calibration.outputGroupRefusal, block.localizedDescription, label)
            assertThrowsBlock("route") { _ = try rig.engine.measurementRoutePlan() }
            assertThrowsBlock("lanes") { _ = try rig.profiles.measurementLaneRoutePlan() }
            assertThrowsBlock("sweep") { _ = try rig.calibration.prepareSeatPass(for: .speaker(.frontLeft)) }
            assertThrowsBlock("two-channel sweep") { try rig.microphone.beginMeasurement() }
            assertThrowsBlock("apply") { try rig.profiles.applyMeasurementProfile(design) }
            assertThrowsBlock("restore") { try rig.profiles.restoreMeasurementCalibration(snapshot) }

            let choices = model.choices
            var steps: [(String, () async -> Void)] = [
                ("alignment", { model.applyAlignment() }), ("revert alignment", { model.revertAlignment() }),
                ("bass", { await model.applyBass() }), ("prepare correction", { model.prepareCorrection() }),
                ("correction", { await model.applyCorrection() }), ("revert correction", { model.revertCorrection() })]
            if bassApplied { steps.append(("revert bass", { model.revertBass() })) }
            if corrected {
                steps.append(("keep A", { model.keepABXCandidate(.minimumPhase); XCTAssertNil(model.abx, label) }))
                steps.append(("cancelled verification", {
                    model.runVerification()
                    model.cancelVerification()
                    for _ in 0..<200 where model.isVerifying { try? await Task.sleep(for: .milliseconds(20)) }
                }))
            }
            for (name, step) in steps {
                model.message = nil
                await step()
                XCTAssertTrue((model.message ?? "").contains("is not loaded"), "\(label), \(name): \(model.message ?? "none")")
                XCTAssertEqual(model.choices.alignmentApplied, choices.alignmentApplied, "\(label), \(name)")
                XCTAssertEqual(model.choices.bassApplied, choices.bassApplied, "\(label), \(name)")
                XCTAssertEqual(model.choices.correctionApplied, choices.correctionApplied, "\(label), \(name)")
                assertRefused(name)
            }
        }
    }

    /// A setup change (S6f) is starting playback again: a group's sweeps, calibration and Revert are refused, because a
    /// rollback would drop them, and they work again afterwards.
    func testNothingIsMeasuredOrAppliedWhileASetupChangeRuns() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        begin(rig)
        rig.model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "running change")
        await measureAndAlign(rig, "running change")
        rig.model.computeBass()
        let design = try XCTUnwrap(rig.profiles.measurementProfile)
        let snapshot = rig.profiles.measurementCalibrationSnapshot()
        let routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        let room = rig.engine.roomCorrectionConfiguration
        let stored = rig.profiles.selectedSystemProfile?.state

        rig.engine.transport.setupChangeRunning = true
        let refused: [(String, () throws -> Void)] = [
            ("route", { _ = try rig.engine.measurementRoutePlan() }),
            ("sweep", { _ = try rig.calibration.prepareSeatPass(for: .speaker(.frontLeft)) }),
            ("two-channel sweep", { try rig.microphone.beginMeasurement() }),
            ("apply", { try rig.profiles.applyMeasurementProfile(design) }),
            ("bass", { try rig.profiles.applyGroupMeasurementProfile(design, roomCorrection: room) }),
            ("combined write", { try rig.profiles.replaceSelectedSystemGroupCalibration(routing: routing, roomCorrection: room) }),
            ("restore", { try rig.profiles.restoreMeasurementCalibration(snapshot) })]
        for (name, body) in refused {
            XCTAssertThrowsError(try body(), name) { XCTAssertEqual($0 as? SpeakerSetupRefusal, .changeRunning, name) }
        }
        await rig.model.applyBass()
        XCTAssertFalse(rig.model.choices.bassApplied)
        rig.model.revertAlignment()
        XCTAssertTrue(rig.model.choices.alignmentApplied)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, room)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state, stored)

        rig.engine.transport.setupChangeRunning = false
        await applyBass(rig, "after the change")
        try assertRelaunches(rig, "after the change")
    }

    /// Switching to another Playback System and back goes through S6f's path: the group's calibration comes back with it.
    func testAGroupsCalibrationComesBackAfterASystemSwitch() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let plain = rig.profiles.saveCurrentSystemProfile(named: "Plain")
        let group = rig.profiles.saveCurrentSystemProfile(named: "Group")
        begin(rig)
        rig.model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "switch")
        await measureAndAlign(rig, "switch")
        await applyBass(rig, "switch")
        await applyCorrection(rig, "switch")
        let routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        let room = rig.engine.roomCorrectionConfiguration
        let devices = rig.engine.activeOutputGroup?.deviceUIDs

        _ = rig.profiles.selectSystemProfile(plain)
        XCTAssertNil(rig.profiles.lastErrorDescription)
        XCTAssertNil(rig.engine.activeOutputGroup)
        XCTAssertNotEqual(rig.engine.speakerRoutingConfiguration, routing)
        XCTAssertNotEqual(rig.engine.roomCorrectionConfiguration, room)
        _ = rig.profiles.selectSystemProfile(group)
        XCTAssertNil(rig.profiles.lastErrorDescription)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, room)
        XCTAssertEqual(rig.engine.activeOutputGroup?.deviceUIDs, devices)
        XCTAssertNotNil(try rig.engine.measurementRoutePlan())
    }

    /// The system is deleted, or another one is selected, while the correction or the bass step is being designed. The
    /// next one plays the same group through its own loaded crossover, so nothing else would refuse the design.
    func testADesignIsNotAppliedWhenTheSystemChangesMeanwhile() async throws {
        for deleted in [true, false] {
            for correction in [true, false] {
                let label = "deleted \(deleted), correction \(correction)"
                let rig = try rig()
                defer { rig.tearDown() }
                let model = rig.model
                begin(rig)
                model.addOutputDevice(uid: Self.second)
                walk(rig, bass: .dspToSubOutputs, label)
                await measureAndAlign(rig, label)
                if correction { await applyBass(rig, label) }
                let own = try XCTUnwrap(rig.profiles.selectedSystemProfileID, label)
                let name = try XCTUnwrap(rig.profiles.selectedSystemProfile?.name, label)
                let other = rig.profiles.saveCurrentSystemProfile(named: "Measured")
                // Saving under a new name selects the new one; the setup goes on with the system it started with (G103).
                XCTAssertEqual(rig.profiles.selectSystemProfile(own), .applied, label)
                for _ in 0..<20 { await Task.yield() }
                if correction {
                    model.next()
                    model.prepareCorrection()
                } else {
                    model.computeBass()
                }
                let applied = { correction ? model.choices.correctionApplied : model.choices.bassApplied }

                let target = model.roomProjects.project?.modifiedAt
                let apply = Task { if correction { await model.applyCorrection() } else { await model.applyBass() } }
                await Task.yield()
                if correction {
                    for _ in 0..<10_000 where model.roomProjects.project?.modifiedAt == target { await Task.yield() }
                    XCTAssertNotEqual(model.roomProjects.project?.modifiedAt, target, "\(label): the design has started")
                }
                XCTAssertFalse(applied(), label)
                if deleted { rig.profiles.deleteSelectedSystemProfile() } else { _ = rig.profiles.selectSystemProfile(other) }
                XCTAssertEqual(rig.profiles.selectedSystemProfileID, other, "\(label): \(rig.profiles.lastErrorDescription ?? "")")
                XCTAssertNil(rig.profiles.storedCrossoverBlock, label)
                XCTAssertNotNil(rig.engine.activeOutputGroup, label)
                let stored = rig.profiles.selectedSystemProfile?.state
                let playing = rig.profiles.captureSystemState()

                await apply.value
                XCTAssertFalse(applied(), label)
                XCTAssertEqual(
                    model.message, SetupSystemChangedError(systemName: name, deleted: deleted).localizedDescription, label)
                XCTAssertEqual(rig.profiles.captureSystemState(), playing, label)
                XCTAssertEqual(rig.profiles.selectedSystemProfile?.state, stored, label)
            }
        }
    }

    /// With the flag off the same calls go to the output device profile, one undo step each way, group stored or not.
    func testUndoOfASingleDevicesCalibrationWithTheFlagOff() throws {
        flags.setEnabled(false, for: .multiDAC)
        let rig = try rig()
        defer { rig.tearDown() }
        try apply(stereo(Self.first), rig)
        rig.engine.setOutputGroup(grouped().outputs.group)
        XCTAssertNil(rig.engine.activeOutputGroup)
        let before = rig.profiles.selectedSystemOutputDeviceProfile
        let routing = rig.engine.speakerRoutingConfiguration
        let own = OutputDeviceProfileConfiguration(enabled: true, programLayout: .stereo, speakerAssignments: [
            SemanticSpeakerOutputAssignment(role: .frontLeft, destination: ep(Self.first, 0),
                                            calibration: SemanticSpeakerCalibration(trimDB: -3)),
            SemanticSpeakerOutputAssignment(role: .frontRight, destination: ep(Self.first, 1))])
        XCTAssertNotEqual(before, own)
        let snapshot = rig.profiles.measurementCalibrationSnapshot()
        let (history, undo) = speakersHistory(rig)
        try rig.engine.batchingGraphPublishes { try rig.profiles.applyMeasurementProfile(own) }
        history.observeEdit(describe: SpeakersPageEditState.describe)
        XCTAssertEqual(rig.profiles.selectedSystemOutputDeviceProfile, own)
        undo.undo()
        XCTAssertEqual(rig.profiles.selectedSystemOutputDeviceProfile, before)
        undo.redo()
        XCTAssertEqual(rig.profiles.selectedSystemOutputDeviceProfile, own)
        try rig.engine.batchingGraphPublishes { try rig.profiles.restoreMeasurementCalibration(snapshot) }
        XCTAssertEqual(rig.profiles.selectedSystemOutputDeviceProfile, before)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing, "the routing is never written")
    }

    // MARK: The same group again

    func testApplyingTheSameGroupAgainKeepsTheCorrectionWithoutTheBassGrids() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        begin(rig)
        model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "same group")
        await measureAndAlign(rig, "same group")
        await applyBass(rig, "same group")
        await applyCorrection(rig, "same group")
        let room = try XCTUnwrap(model.roomOnlyInstall)
        XCTAssertNotEqual(rig.engine.roomCorrectionConfiguration.lanes, room, "bass is composed in")
        while model.step != .topology { model.back() }
        model.next()
        XCTAssertNotEqual(model.step, .topology, model.message ?? "")
        XCTAssertFalse(model.choices.bassApplied)
        XCTAssertTrue(model.choices.correctionApplied)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.lanes, room)
    }

    /// The page shows the changed crossover, the engine still plays the earlier one: no later step opens until Next.
    func testAChangedCrossoverMustBeInUseBeforeALaterStepOpens() throws {
        for edit in ["frequency", "slope", "phase"] {
            let rig = try rig()
            defer { rig.tearDown() }
            let model = rig.model
            begin(rig)
            model.addOutputDevice(uid: Self.second)
            walk(rig, bass: .dspToSubOutputs, edit)
            model.open(.topology)
            XCTAssertEqual(model.step, .topology, edit)
            model.open(.microphone)
            XCTAssertEqual(model.step, .microphone, "\(edit): nothing changed, so it opens")
            model.open(.topology)
            let shown = model.topologyPreset
            switch edit {
            case "frequency": model.topologyPreset.crossoverHz += 20
            case "slope": model.topologyPreset.slope = try XCTUnwrap(CrossoverTopology.allCases.first { $0 != shown.slope })
            default: model.topologyPreset.phase.mode = try XCTUnwrap(CrossoverPhaseMode.allCases.first { $0 != shown.phase.mode })
            }
            model.open(.microphone)
            XCTAssertEqual(model.step, .topology, edit)
            XCTAssertTrue(model.message?.contains("Press Next on the Speakers step") == true, "\(edit): \(model.message ?? "")")
            model.topologyPreset = shown
            model.open(.microphone)
            XCTAssertEqual(model.step, .microphone, "\(edit): changed back")
            model.cancel()
        }
    }

    private func stereo(_ uid: String) -> SystemArrangement {
        SystemArrangement(
            outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(uid, 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep(uid, 1)))])
    }

    private func grouped() -> SystemArrangement {
        var both = stereo(Self.first)
        both.outputs.group = OutputGroup(
            members: [Self.first, Self.second].map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 2, channelsInUse: 2) },
            leaderUID: Self.first)
        both.bass = .dspToSubOutputs
        both.subwooferCount = 1
        both.subOutputs = [ep(Self.second, 0)]
        return both
    }

    private func apply(_ arrangement: SystemArrangement, base: PlaybackSystemState? = nil, _ rig: OfflineSetupRig) throws {
        let base = base ?? rig.profiles.captureSystemState()
        try SystemArrangementApplier.apply(
            arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base),
            profiles: rig.profiles, engine: rig.engine)
    }

    // MARK: A stored group with the flag off

    /// As before S6b: the routing goes only when the starting state had the group, and nothing publishes a group.
    func testOneDeviceAppliedOverAStoredGroupWithTheFlagOff() throws {
        for baseHasGroup in [true, false] {
            let label = "the starting state has the group: \(baseHasGroup)"
            let rig = try rig()
            defer { rig.tearDown() }
            let clean = rig.profiles.captureSystemState()
            try apply(grouped(), rig)
            let routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration, label)
            let published = rig.engine.recovery.publishedOutputGroup
            let selected = rig.engine.routeConfiguration.selectedOutputUID
            let base = baseHasGroup ? rig.profiles.captureSystemState() : clean
            XCTAssertEqual(base.systemArrangement?.outputs.group.isSingleDevice == false, baseHasGroup, label)

            flags.setEnabled(false, for: .multiDAC)
            defer { flags.setEnabled(true, for: .multiDAC) }
            // Bass management goes off with one device, which a routing that still reads the sub lane refuses.
            if baseHasGroup {
                try apply(stereo(Self.first), base: base, rig)
                XCTAssertNil(rig.engine.speakerRoutingConfiguration, label)
            } else {
                try? apply(stereo(Self.first), base: base, rig)
                XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing, label)
            }
            XCTAssertEqual(rig.engine.recovery.publishedOutputGroup, published, "\(label): nothing is published")
            XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, selected, label)
        }
    }

    /// A design is read from and written to the selected system's own profile on the selected output, whatever group is stored.
    func testAStoredGroupIsNotMeasuredWithTheFlagOffAtEveryRate() throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let rig = try OfflineSetupRig(rate: rate, seats: 1, extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil)])
            defer { rig.tearDown() }
            let own = OutputDeviceProfileConfiguration(enabled: true, programLayout: .stereo, speakerAssignments: [
                SemanticSpeakerOutputAssignment(role: .frontLeft, destination: ep(Self.first, 0)),
                SemanticSpeakerOutputAssignment(role: .frontRight, destination: ep(Self.first, 1))])
            flags.setEnabled(true, for: .multiDAC)
            try apply(grouped(), rig)
            XCTAssertTrue(rig.calibration.measuresOutputGroup, label)
            flags.setEnabled(false, for: .multiDAC)
            XCTAssertNotNil(rig.engine.speakerRoutingConfiguration, label)
            XCTAssertFalse(rig.calibration.measuresOutputGroup, label)
            XCTAssertNil(rig.calibration.outputGroupRefusal, label)
            XCTAssertEqual(rig.profiles.measurementProfile, rig.profiles.selectedSystemOutputDeviceProfile, label)
            XCTAssertEqual(rig.engine.measurementOutputDevice?.uid, Self.first, label)

            try rig.engine.replaceSpeakerRoutingConfiguration(nil)
            try rig.profiles.replaceSelectedSystemBassManagement(BassManagementConfiguration())
            try rig.profiles.applyMeasurementProfile(own)
            XCTAssertEqual(rig.profiles.selectedSystemOutputDeviceProfile, own, label)
            XCTAssertEqual(rig.calibration.profile, own, label)
            XCTAssertEqual(rig.profiles.measurementCalibrationSnapshot(), .profile(own), label)
            let output = try XCTUnwrap(rig.engine.selectedOutputDevice)
            XCTAssertEqual(
                try rig.profiles.measurementLaneRoutePlan(),
                try own.makeLivePlan(availableDevices: rig.engine.outputDevices, sampleRate: rate,
                                     selectedOutputUID: output.uid, bassManagementEnabled: false), label)
        }
    }

    func testAStoredGroupStaysAFeedSessionWithTheFlagOff() {
        XCTAssertFalse(SystemSetupAdaptiveSteps.isFeedSession(grouped(), outputGroups: true))
        XCTAssertTrue(SystemSetupAdaptiveSteps.isFeedSession(grouped(), outputGroups: false))
        XCTAssertTrue(SystemSetupAdaptiveSteps.isFeedSession(stereo(Self.first), outputGroups: true))
    }
}
