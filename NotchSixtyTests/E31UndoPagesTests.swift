import Foundation
import XCTest
@testable import NotchSixty

/// E31 S4: undo and redo on the Headphones, Plug-ins and Room Correction pages. The pages observe their live value and
/// record each change; these tests drive the same `EditHistory` calls the pages make against fake live state.
@MainActor
final class E31UndoPagesTests: XCTestCase {
    /// A page whose live value is a plain `var`, edited and observed the way the Headphones and Room Correction pages do.
    @MainActor private final class Page<State: Equatable & Sendable> {
        var live: State
        let undoManager = UndoManager()
        let history = EditHistory<State>()
        var clock = Date(timeIntervalSince1970: 2_000)
        var describe: (State, State) -> (name: String, key: String?)?

        init(_ initial: State, describe: @escaping (State, State) -> (name: String, key: String?)?) {
            live = initial
            self.describe = describe
            undoManager.groupsByEvent = false
            history.now = { [unowned self] in self.clock }
            history.configure(
                undoManager: undoManager,
                live: { [unowned self] in self.live },
                apply: { [unowned self] in self.live = $0 }
            )
        }

        func edit(advance: TimeInterval = 1, _ change: (inout State) -> Void) {
            clock.addTimeInterval(advance)
            change(&live)
            history.observeEdit(describe: describe)
        }

        func undoAll() { while undoManager.canUndo { undoManager.undo() } }
        func redoAll() { while undoManager.canRedo { undoManager.redo() } }
    }

    private func headphonePage() -> Page<HeadphoneDeviceProfileConfiguration> {
        Page(HeadphoneDeviceProfileConfiguration()) { EditStepNaming.describe($0, $1, fallback: "Edit Headphones") }
    }

    // MARK: Headphones

    func testHeadphoneScriptedEditsUndoAllAndRedoAll() {
        let page = headphonePage()
        let original = page.live
        page.edit { $0.headroomAttenuationDB = 3 }
        let afterFirst = page.live
        page.edit { $0.spatialMode = .virtualSpeakers }
        page.edit { $0.crossfeed.amount = 0.5 }
        let final = page.live
        XCTAssertEqual(page.history.undoCount, 3)

        page.undoAll()
        XCTAssertEqual(page.live, original)
        XCTAssertEqual(page.history.redoCount, 3)
        page.redoAll()
        XCTAssertEqual(page.live, final)

        page.undoManager.undo()
        page.undoManager.undo()
        XCTAssertEqual(page.live, afterFirst)
    }

    func testHeadphoneStepNamedAfterTheField() {
        let page = headphonePage()
        page.edit { $0.headroomAttenuationDB = 3 }
        XCTAssertEqual(page.undoManager.undoActionName, "Headroom Attenuation DB")
        page.edit { $0.spatialMode = .virtualSpeakers; $0.programLayout = .stereo; $0.name = "Cans" }
        XCTAssertEqual(page.undoManager.undoActionName, "Edit Headphones")
    }

    func testHeadphoneSliderDragCoalescesIntoOneStep() {
        let page = headphonePage()
        for value in stride(from: 1.0, through: 5.0, by: 1.0) {
            page.edit(advance: 0.1) { $0.headroomAttenuationDB = value }
        }
        XCTAssertEqual(page.history.undoCount, 1)
        page.undoManager.undo()
        XCTAssertEqual(page.live.headroomAttenuationDB, HeadphoneDeviceProfileConfiguration().headroomAttenuationDB)
    }

    func testHeadphoneOutsideChangeClearsHistory() {
        let page = headphonePage()
        page.edit { $0.headroomAttenuationDB = 3 }
        // A profile switch replaces the draft and resets the history, as syncFromSelectedSystem does.
        page.live = HeadphoneDeviceProfileConfiguration(name: "Other")
        page.history.reset()
        XCTAssertEqual(page.history.undoCount, 0)
        XCTAssertFalse(page.undoManager.canUndo)
        XCTAssertEqual(page.live.name, "Other")
    }

    func testUndoDoesNotApplyOverAChangeMadeElsewhere() {
        let page = headphonePage()
        page.edit { $0.headroomAttenuationDB = 3 }
        page.live.name = "Changed elsewhere"  // no observeEdit: the page did not see it
        page.undoManager.undo()
        XCTAssertEqual(page.live.name, "Changed elsewhere")
        XCTAssertEqual(page.live.headroomAttenuationDB, 3)
        XCTAssertEqual(page.history.undoCount, 0)
    }

    // MARK: Room Correction

    private func roomState(
        project: UUID? = UUID(0), target: RoomCorrectionTargetCurve? = nil
    ) -> RoomCorrectionPageEditState {
        RoomCorrectionPageEditState(
            projectID: project,
            target: target,
            shaping: ChannelTargetShaping(),
            parameters: RoomCorrectionDesignParameters(
                correctionLowHz: 30, correctionHighHz: 20_000, smoothingOctaves: 1.0 / 6.0,
                maximumBoostDB: 4, maximumCutDB: 8, requestedTapCount: 4_096)
        )
    }

    func testRoomCorrectionScriptedEditsUndoAndRedoAll() {
        let curve = RoomCorrectionTargetCurve(
            name: "Flat", points: [.init(frequencyHz: 20, gainDB: 0), .init(frequencyHz: 20_000, gainDB: 0)])
        let page = Page(roomState(target: curve), describe: RoomCorrectionPageEditState.describe)
        let original = page.live
        page.edit { $0.parameters.maximumBoostDB = 6 }
        XCTAssertEqual(page.undoManager.undoActionName, "Maximum Boost")
        page.edit { $0.parameters.requestedTapCount = 8_192 }
        XCTAssertEqual(page.undoManager.undoActionName, "FIR Length")
        page.edit { $0.target?.points[1].gainDB = -3 }
        XCTAssertEqual(page.undoManager.undoActionName, "Target Curve")
        page.edit { $0.parameters.correctionLowHz = 40; $0.parameters.correctionHighHz = 10_000 }
        XCTAssertEqual(page.undoManager.undoActionName, "Edit Room Correction")
        let final = page.live

        page.undoAll()
        XCTAssertEqual(page.live, original)
        page.redoAll()
        XCTAssertEqual(page.live, final)
    }

    func testRoomCorrectionBoostDragCoalesces() {
        let page = Page(roomState(), describe: RoomCorrectionPageEditState.describe)
        for value in [4.5, 5.0, 5.5, 6.0] { page.edit(advance: 0.1) { $0.parameters.maximumBoostDB = value } }
        XCTAssertEqual(page.history.undoCount, 1)
        page.undoManager.undo()
        XCTAssertEqual(page.live.parameters.maximumBoostDB, 4)
    }

    func testRoomCorrectionProjectChangeClearsHistory() {
        let page = Page(roomState(), describe: RoomCorrectionPageEditState.describe)
        page.edit { $0.parameters.maximumCutDB = 10 }
        XCTAssertEqual(page.history.undoCount, 1)
        page.edit { $0.projectID = UUID(1) }
        XCTAssertEqual(page.history.undoCount, 0)
        XCTAssertFalse(page.undoManager.canUndo)
    }

    // MARK: Plug-ins (asynchronous apply)

    @MainActor private final class RackPage {
        var rack: AudioUnitRackConfiguration
        var applied: [AudioUnitRackConfiguration] = []
        var failNext = false
        let undoManager = UndoManager()
        let history = EditHistory<AudioUnitRackConfiguration>()

        init(_ rack: AudioUnitRackConfiguration) {
            self.rack = rack
            undoManager.groupsByEvent = false
            history.configure(
                undoManager: undoManager,
                live: { [unowned self] in self.rack },
                applyAsync: { [unowned self] target in
                    await Task.yield()
                    if self.failNext { throw AudioUnitRackMutationError.liveTransitionUnavailable }
                    self.applied.append(target)
                    self.rack = target
                }
            )
        }

        /// What `runMutation` does: change the rack, then record before and after with the rack wording.
        func mutate(_ change: (inout AudioUnitRackConfiguration) -> Void) {
            let before = rack
            change(&rack)
            let step = PluginRackEditNaming.describe(before, rack)
            history.record(before: before, after: rack, name: step.name, coalesceKey: step.key)
        }
    }

    private func occupiedRack() -> AudioUnitRackConfiguration {
        var rack = AudioUnitRackConfiguration()
        for index in 0..<2 {
            rack.slots[index].component = AudioUnitComponentIdentity(
                componentType: 1, componentSubType: UInt32(index + 1), componentManufacturer: 9)
            rack.slots[index].bypassed = false
        }
        return rack
    }

    func testRackUndoAndRedoApplyThroughTheAsyncMutation() async {
        let page = RackPage(occupiedRack())
        let original = page.rack
        page.mutate { $0.slots[0].bypassed = true }
        XCTAssertEqual(page.undoManager.undoActionName, "Bypass Plug-in")
        page.mutate { $0.slots.swapAt(0, 1) }
        XCTAssertEqual(page.undoManager.undoActionName, "Reorder Plug-ins")
        page.mutate { $0.slots[1].wetDryMix = 0.5 }
        XCTAssertEqual(page.undoManager.undoActionName, "Plug-in Mix")
        let final = page.rack

        for _ in 0..<3 {
            page.undoManager.undo()
            await page.history.settle()
        }
        XCTAssertEqual(page.rack, original)
        XCTAssertEqual(page.applied.count, 3)
        for _ in 0..<3 {
            page.undoManager.redo()
            await page.history.settle()
        }
        XCTAssertEqual(page.rack, final)
    }

    func testRedoOfWholeRackBypassRestoresRememberedFlags() {
        var rack = occupiedRack()
        rack.slots[1].bypassed = true  // slot 1 was already bypassed before the whole-rack bypass
        let host = AudioUnitHostController(rackConfiguration: rack)
        let result = AudioUnitRackBypass.bypassing(rack)

        // Redo lands the bypassed rack; the helper supplies the earlier flags.
        try? host.replaceRackConfiguration(result.configuration)
        let saved = PluginRackUndoBypass.savedFlags(previous: rack, applied: result.configuration)
        XCTAssertEqual(saved, result.saved)
        host.rememberRackBypass(saved: saved ?? [:])
        XCTAssertEqual(host.rackBypassSaved, result.saved)

        // Turning the bypass off restores slot 0 to on and keeps slot 1 bypassed.
        let restored = AudioUnitRackBypass.restoring(host.rackConfiguration, saved: host.rackBypassSaved)
        XCTAssertEqual(restored, rack)
        // An unrelated applied rack remembers nothing.
        XCTAssertNil(PluginRackUndoBypass.savedFlags(previous: rack, applied: occupiedRack()))
    }

    func testRackMixDragCoalesces() {
        let page = RackPage(occupiedRack())
        for mix in [0.9, 0.8, 0.7] {
            page.mutate { $0.slots[0].wetDryMix = mix }
        }
        XCTAssertEqual(page.history.undoCount, 1)
    }

    func testRackUndoFailureClearsHistory() async {
        let page = RackPage(occupiedRack())
        page.mutate { $0.slots[0].bypassed = true }
        page.failNext = true
        page.undoManager.undo()
        await page.history.settle()
        XCTAssertEqual(page.history.undoCount, 0)
        XCTAssertFalse(page.undoManager.canUndo)
        XCTAssertFalse(page.undoManager.canRedo)
    }

    func testRackHistoryDepthIsLowerForLargeState() {
        let page = RackPage(occupiedRack())
        page.history.maxSteps = 3
        for index in 1...6 { page.mutate { $0.slots[0].displayName = "Name \(index)" } }
        XCTAssertEqual(page.history.undoCount, 3)
    }

    // MARK: Naming

    func testHumanizedFieldNames() {
        XCTAssertEqual(EditStepNaming.humanized("crossoverFrequency"), "Crossover Frequency")
        XCTAssertEqual(EditStepNaming.humanized("enabled"), "Enabled")
    }

    func testFlagIsGraduatedInReleaseAndDebugAndALaunchArgumentTurnsItOff() {
        XCTAssertTrue(FeatureFlag.all.contains(.signalPath))
        XCTAssertTrue(FeatureFlag.signalPath.graduated)
        for policy in [FeatureFlags.OverridePolicy.launchArgumentOnly, .storedOverrides] {
            let on = FeatureFlags(policy: policy, arguments: ["App"], environment: [:])
            XCTAssertTrue(on.isEnabled(.signalPath))
            let off = FeatureFlags(policy: policy, arguments: ["App", "-NotchSixtyFeatures", "-e31.signal-path"], environment: [:])
            XCTAssertFalse(off.isEnabled(.signalPath))
        }
    }
}

private extension UUID {
    /// A fixed id for tests.
    init(_ n: UInt8) {
        self.init(uuid: (n, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    }
}
