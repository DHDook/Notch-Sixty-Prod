import Foundation
import XCTest
@testable import NotchSixty

/// E31 S4 part 2: undo and redo on the Speakers & Room page. The first group drives the same `EditHistory` calls the page
/// makes against a real engine and profile controller (no Core Audio session runs offline); the second checks the wording.
@MainActor
final class E31UndoSpeakersTests: XCTestCase {
    private func way(_ channel: UInt32, trim: Double = 0) -> RoutedWay {
        var w = RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: channel))
        w.name = "Way \(channel)"
        w.trimDB = trim
        return w
    }

    private func routing() -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(
            enabled: false,
            speakers: [RoutedSpeaker(name: "Left", source: RoutingSource(kind: .program, index: 0), ways: [way(0)])])
    }

    /// The page, with the engine and profile controller as live state.
    @MainActor private final class Page {
        let rig: OfflineSetupRig
        let undoManager = UndoManager()
        let history = EditHistory<SpeakersPageEditState>()
        var clock = Date(timeIntervalSince1970: 3_000)

        init(rig: OfflineSetupRig) {
            self.rig = rig
            undoManager.groupsByEvent = false
            history.now = { [unowned self] in self.clock }
            history.configure(
                undoManager: undoManager,
                live: { [unowned self] in SpeakersPageEditState.current(engine: self.rig.engine, profiles: self.rig.profiles) },
                apply: { [unowned self] in
                    try SpeakersPageEditState.apply($0, engine: self.rig.engine, profiles: self.rig.profiles)
                })
        }

        var state: SpeakersPageEditState {
            SpeakersPageEditState.current(engine: rig.engine, profiles: rig.profiles)
        }

        func edit(advance: TimeInterval = 1, _ change: () throws -> Void) rethrows {
            clock.addTimeInterval(advance)
            try change()
            history.observeEdit(describe: SpeakersPageEditState.describe)
        }

        func undoAll() { while undoManager.canUndo { undoManager.undo() } }
        func redoAll() { while undoManager.canRedo { undoManager.redo() } }
    }

    func testScriptedEditsUndoAllAndRedoAllGiveEqualStates() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = Page(rig: rig)
        let start = page.state

        try page.edit { try rig.engine.replaceSpeakerRoutingConfiguration(routing()) }
        let afterMatrix = page.state
        try page.edit {
            var bass = rig.engine.bassManagementConfiguration
            bass.frequencyHz = 100
            try rig.profiles.replaceSelectedSystemBassManagement(bass)
        }
        try page.edit {
            var config = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            config.speakers[0].ways[0].delayMilliseconds = 2.5
            try rig.engine.replaceSpeakerRoutingConfiguration(config)
        }
        try page.edit {
            var config = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            config.speakers[0].ways[0].polarityInverted = true
            try rig.engine.replaceSpeakerRoutingConfiguration(config)
        }
        let end = page.state
        XCTAssertEqual(page.history.undoCount, 4)

        page.undoAll()
        XCTAssertEqual(page.state, start)
        XCTAssertEqual(page.history.redoCount, 4)
        page.redoAll()
        XCTAssertEqual(page.state, end)

        // Undo one step at a time passes through the earlier states.
        page.undoManager.undo()
        page.undoManager.undo()
        page.undoManager.undo()
        XCTAssertEqual(page.state.routing, afterMatrix.routing)
        XCTAssertEqual(page.state.bass, afterMatrix.bass)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.bassManagement, afterMatrix.bass, "stored state follows")
    }

    func testArrangementUndoRestoresTheArrangement() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = Page(rig: rig)
        let start = page.state
        let arrangement = SystemSetupArrangementPlanner.arrangement(
            deviceUID: "dev", detectedChannelCount: 2, channelsInUse: 2, choices: SystemSetupSpeakerChoices())
        try page.edit { try rig.profiles.replaceSelectedSystemArrangement(arrangement) }
        XCTAssertEqual(page.state.arrangement, arrangement)
        page.undoManager.undo()
        XCTAssertEqual(page.state, start)
        XCTAssertNil(rig.profiles.selectedSystemProfile?.state.systemArrangement)
        page.undoManager.redo()
        XCTAssertEqual(page.state.arrangement, arrangement)
        XCTAssertEqual(page.undoManager.undoActionName, "Speaker Arrangement")
    }

    func testLevelDragCoalescesAndIsNamed() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        try rig.engine.replaceSpeakerRoutingConfiguration(routing())
        let page = Page(rig: rig)
        for trim in [-1.0, -2.0, -3.0] {
            try page.edit(advance: 0.1) {
                var config = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
                config.speakers[0].ways[0].trimDB = trim
                try rig.engine.replaceSpeakerRoutingConfiguration(config)
            }
        }
        XCTAssertEqual(page.history.undoCount, 1)
        XCTAssertEqual(page.undoManager.undoActionName, "Speaker Level")
        page.undoManager.undo()
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration?.speakers[0].ways[0].trimDB, 0)
    }

    func testBassEditsAreNamedAfterTheField() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = Page(rig: rig)
        try page.edit {
            var bass = rig.engine.bassManagementConfiguration
            bass.frequencyHz = 120
            try rig.profiles.replaceSelectedSystemBassManagement(bass)
        }
        XCTAssertEqual(page.undoManager.undoActionName, "Crossover Frequency")
        try page.edit {
            var bass = rig.engine.bassManagementConfiguration
            bass.subGainDB = -3
            try rig.profiles.replaceSelectedSystemBassManagement(bass)
        }
        XCTAssertEqual(page.undoManager.undoActionName, "Subwoofer Level")
    }

    func testPolarityAndDelayNames() {
        var a = routing()
        var b = a
        b.speakers[0].ways[0].polarityInverted = true
        let before = SpeakersPageEditState(systemID: nil, routing: a, bass: BassManagementConfiguration())
        var after = before
        after.routing = b
        XCTAssertEqual(SpeakersPageEditState.describe(before, after)?.name, "Speaker Polarity")
        a = b
        b.speakers[0].ways[0].delayMilliseconds = 1
        after.routing = b
        var middle = before
        middle.routing = a
        XCTAssertEqual(SpeakersPageEditState.describe(middle, after)?.name, "Speaker Delay")
    }

    func testChangeOutsideThePageClearsTheHistory() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = Page(rig: rig)
        try page.edit { try rig.engine.replaceSpeakerRoutingConfiguration(routing()) }
        XCTAssertEqual(page.history.undoCount, 1)
        // Something else changes the matrix without the page observing it; the undo must not overwrite it.
        var other = routing()
        other.speakers[0].name = "Other"
        try rig.engine.replaceSpeakerRoutingConfiguration(other)
        page.undoManager.undo()
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, other)
        XCTAssertEqual(page.history.undoCount, 0)
    }

    func testSwitchingSystemIsNotAnEdit() {
        let a = SpeakersPageEditState(systemID: UUID(), bass: BassManagementConfiguration())
        var b = a
        b.systemID = UUID()
        XCTAssertNil(SpeakersPageEditState.describe(a, b))
    }

    func testRefusedUndoPutsEverythingBackAndClearsHistory() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = Page(rig: rig)
        try page.edit { try rig.engine.replaceSpeakerRoutingConfiguration(routing()) }
        let live = page.state
        var bad = live
        bad.bass.frequencyHz = 5  // outside the allowed range: the engine refuses it
        XCTAssertThrowsError(try SpeakersPageEditState.apply(bad, engine: rig.engine, profiles: rig.profiles))
        XCTAssertEqual(page.state, live)
    }
}
