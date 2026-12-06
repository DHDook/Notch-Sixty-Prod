import Foundation
import XCTest
@testable import NotchSixty

/// E31 S5: undo and redo on Active Acoustics and on the speaker protection values (limiter ceilings, power limits).
/// Drives the same `EditHistory` calls the pages make against real controllers (no Core Audio session runs offline).
@MainActor
final class E31UndoProtectedTests: XCTestCase {
    // MARK: Active Acoustics

    private struct AcousticsRig {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let ambient: AmbientCompensationController
        let quietZone: ActiveQuietZoneController
    }

    private func makeAcoustics() -> AcousticsRig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        _ = profiles.saveCurrentSystemProfile(named: "Desk")
        let calibration = RoomCorrectionCalibrationController(engine: engine)
        let projects = RoomCorrectionProjectController(
            profiles: profiles, store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("rc", isDirectory: true)))
        let ambient = AmbientCompensationController(engine: engine, profiles: profiles, microphone: calibration, projects: projects)
        let quietZone = ActiveQuietZoneController(engine: engine, profiles: profiles, ambient: ambient)
        return AcousticsRig(engine: engine, profiles: profiles, ambient: ambient, quietZone: quietZone)
    }

    @MainActor private final class AcousticsPage {
        let rig: AcousticsRig
        let undoManager = UndoManager()
        let history = EditHistory<ActiveAcousticsEditState>()
        var clock = Date(timeIntervalSince1970: 5_000)

        init(rig: AcousticsRig) {
            self.rig = rig
            undoManager.groupsByEvent = false
            history.now = { [unowned self] in self.clock }
            history.configure(
                undoManager: undoManager,
                live: { [unowned self] in ActiveAcousticsEditState.current(ambient: self.rig.ambient, quietZone: self.rig.quietZone) },
                apply: { [unowned self] in
                    try ActiveAcousticsEditState.apply($0, ambient: self.rig.ambient, quietZone: self.rig.quietZone)
                })
        }

        var state: ActiveAcousticsEditState {
            ActiveAcousticsEditState.current(ambient: rig.ambient, quietZone: rig.quietZone)
        }

        func edit(_ change: () throws -> Void) rethrows {
            clock.addTimeInterval(1)
            try change()
            history.observeEdit(describe: ActiveAcousticsEditState.describe)
        }

        func undoAll() { while undoManager.canUndo { undoManager.undo() } }
        func redoAll() { while undoManager.canRedo { undoManager.redo() } }
    }

    private func assertDisarmedAndSilent(_ rig: AcousticsRig, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(rig.quietZone.arm.isArmed, "undo never arms", file: file, line: line)
        XCTAssertFalse(rig.quietZone.configuration.enabled, file: file, line: line)
        XCTAssertFalse(rig.engine.activeQuietZoneRuntimeTarget.active, "the ANC inject stays silent", file: file, line: line)
    }

    func testScriptedEditsUndoAllAndRedoAllGiveEqualStates() throws {
        let rig = makeAcoustics()
        let page = AcousticsPage(rig: rig)
        let start = page.state
        try page.edit { try rig.ambient.setStrength(0.4) }
        try page.edit { try rig.ambient.setLevelCompensationEnabled(false) }
        try page.edit { try rig.ambient.setTiming(attackSeconds: 8, releaseSeconds: 30) }
        try page.edit {
            var zone = rig.quietZone.configuration
            zone.maximumAggregateSourcePeakDBFS = -24
            try rig.quietZone.replaceConfiguration(zone)
        }
        let end = page.state
        XCTAssertEqual(page.undoManager.undoActionName, "Quiet Zone Settings")
        XCTAssertEqual(page.history.undoCount, 4)

        page.undoAll()
        XCTAssertEqual(page.state, start)
        XCTAssertEqual(rig.quietZone.configuration.maximumAggregateSourcePeakDBFS, ActiveQuietZoneConfiguration().maximumAggregateSourcePeakDBFS)
        page.redoAll()
        XCTAssertEqual(page.state, end)
        assertDisarmedAndSilent(rig)
    }

    func testStrengthDragCoalescesAndIsNamed() throws {
        let rig = makeAcoustics()
        let page = AcousticsPage(rig: rig)
        for value in [0.7, 0.6, 0.5] {
            page.clock.addTimeInterval(0.1)
            try rig.ambient.setStrength(value)
            page.history.observeEdit(describe: ActiveAcousticsEditState.describe)
        }
        XCTAssertEqual(page.history.undoCount, 1)
        XCTAssertEqual(page.undoManager.undoActionName, "Adaptation Strength")
    }

    func testUndoAndRedoNeverArmAndTheInjectStaysSilent() throws {
        let rig = makeAcoustics()
        let page = AcousticsPage(rig: rig)
        try page.edit {
            var zone = rig.quietZone.configuration
            zone.targetReductionDB = 9
            try rig.quietZone.replaceConfiguration(zone)
        }
        // A value that says "enabled" is never what the history holds, and applying one cannot turn output on.
        XCTAssertFalse(page.state.quietZone.enabled)
        var forced = page.state
        forced.quietZone.targetReductionDB = 3
        forced.quietZone.enabled = true
        try ActiveAcousticsEditState.apply(forced, ambient: rig.ambient, quietZone: rig.quietZone)
        assertDisarmedAndSilent(rig)
        XCTAssertEqual(rig.quietZone.configuration.targetReductionDB, 3)
        page.history.reset()

        try page.edit { try rig.ambient.setStrength(0.2) }
        page.undoAll()
        assertDisarmedAndSilent(rig)
        page.redoAll()
        assertDisarmedAndSilent(rig)
    }

    func testUndoOfACeilingChangePublishesTheOldCeilingThroughTheNormalPath() throws {
        let rig = makeAcoustics()
        let page = AcousticsPage(rig: rig)
        let original = rig.quietZone.configuration.maximumPerSourceTonePeakDBFS
        try page.edit {
            var zone = rig.quietZone.configuration
            zone.maximumPerSourceTonePeakDBFS = -30
            try rig.quietZone.replaceConfiguration(zone)
        }
        XCTAssertEqual(rig.quietZone.configuration.maximumPerSourceTonePeakDBFS, -30)
        page.undoManager.undo()
        XCTAssertEqual(rig.quietZone.configuration.maximumPerSourceTonePeakDBFS, original)
        // The persisted system profile holds it too (the same path the cards use).
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.activeQuietZone?.maximumPerSourceTonePeakDBFS, original)
    }

    func testARefusedRestoreLeavesTheLiveValueAndSaysWhy() throws {
        let rig = makeAcoustics()
        let page = AcousticsPage(rig: rig)
        let live = page.state
        var invalid = live
        invalid.quietZone.maximumAggregateSourcePeakDBFS = 0  // above the hard ceiling: validation refuses it
        XCTAssertThrowsError(try ActiveAcousticsEditState.apply(invalid, ambient: rig.ambient, quietZone: rig.quietZone))
        XCTAssertEqual(page.state, live)

        // Through the history: an entry whose "before" cannot be restored is refused, announced, and the live value kept.
        var changed = live
        changed.strength = 0.3
        try rig.ambient.setStrength(0.3)
        page.history.record(before: invalid, after: changed, name: "Quiet Zone Settings")
        let heard = expectation(forNotification: .editHistoryRefused, object: nil) { note in
            (note.userInfo?["reason"] as? String)?.contains("Could not undo Quiet Zone Settings") == true
        }
        // The live value equals "after", so the undo is attempted, refused, and the history is cleared.
        page.undoManager.undo()
        wait(for: [heard], timeout: 1)
        XCTAssertEqual(page.state, changed)
        XCTAssertNotNil(page.history.lastRefusal)
        XCTAssertEqual(page.history.undoCount, 0)
        assertDisarmedAndSilent(rig)
    }

    func testSwitchingThePlaybackSystemIsNotAnEdit() {
        let rig = makeAcoustics()
        var a = ActiveAcousticsEditState.current(ambient: rig.ambient, quietZone: rig.quietZone)
        var b = a
        b.systemID = UUID()
        XCTAssertNil(ActiveAcousticsEditState.describe(a, b))
        a.strength = 0.1
        XCTAssertNotNil(ActiveAcousticsEditState.describe(a, a))
    }

    // MARK: Speaker protection

    private func protectedRouting(ceiling: Double) -> SpeakerRoutingConfiguration {
        var way = RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: 0))
        way.name = "Way"
        way.limiter = RoutingLimiter(ceilingDB: ceiling)
        way.powerLimit = RoutingPowerLimit(levelDB: -12, timeConstantMilliseconds: 500)
        return SpeakerRoutingConfiguration(
            enabled: false,
            speakers: [RoutedSpeaker(name: "Left", source: RoutingSource(kind: .program, index: 0), ways: [way])])
    }

    func testUndoOfALimiterCeilingChangeRestoresTheOldCeilingAndRedoTheNewOne() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        try rig.engine.replaceSpeakerRoutingConfiguration(protectedRouting(ceiling: -1))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let history = EditHistory<SpeakersPageEditState>()
        history.configure(
            undoManager: undoManager,
            live: { SpeakersPageEditState.current(engine: rig.engine, profiles: rig.profiles) },
            apply: { try SpeakersPageEditState.apply($0, engine: rig.engine, profiles: rig.profiles) })

        var config = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        config.speakers[0].ways[0].limiter?.ceilingDB = -6
        try rig.engine.replaceSpeakerRoutingConfiguration(config)
        history.observeEdit(describe: SpeakersPageEditState.describe)
        XCTAssertEqual(undoManager.undoActionName, "Speaker Protection")

        undoManager.undo()
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration?.speakers[0].ways[0].limiter?.ceilingDB, -1)
        undoManager.redo()
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration?.speakers[0].ways[0].limiter?.ceilingDB, -6)
    }

    func testARefusedProtectionRestoreLeavesTheLiveValueAndSaysWhy() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        try rig.engine.replaceSpeakerRoutingConfiguration(protectedRouting(ceiling: -6))
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let history = EditHistory<SpeakersPageEditState>()
        history.configure(
            undoManager: undoManager,
            live: { SpeakersPageEditState.current(engine: rig.engine, profiles: rig.profiles) },
            apply: { try SpeakersPageEditState.apply($0, engine: rig.engine, profiles: rig.profiles) })
        let live = SpeakersPageEditState.current(engine: rig.engine, profiles: rig.profiles)

        // The older value turned the routing on with bass management on and no subwoofer source: the engine would refuse it now.
        var before = live
        before.routing?.enabled = true
        before.routing?.speakers[0].ways[0].limiter?.ceilingDB = -1
        before.bass.enabled = true
        history.record(before: before, after: live, name: "Speaker Protection")

        let heard = expectation(forNotification: .editHistoryRefused, object: nil) { note in
            (note.userInfo?["reason"] as? String)?.contains("Could not undo Speaker Protection") == true
        }
        undoManager.undo()
        wait(for: [heard], timeout: 1)
        XCTAssertEqual(SpeakersPageEditState.current(engine: rig.engine, profiles: rig.profiles), live)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration?.speakers[0].ways[0].limiter?.ceilingDB, -6)
        XCTAssertEqual(history.undoCount, 0)
    }
}
