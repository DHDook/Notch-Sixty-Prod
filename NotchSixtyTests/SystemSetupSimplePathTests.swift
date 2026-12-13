import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S22: the Simple setup is a step preset of the one guided-setup flow. It needs no microphone and measures nothing;
/// the full flow opened afterwards keeps every choice.
@MainActor
final class SystemSetupSimplePathTests: XCTestCase {
    private func state() -> PlaybackSystemState { PlaybackSystemState(associatedOutputUID: "uid-a", outputGainDB: -3) }

    private func runningSimpleFlow() throws -> SystemSetupFlow {
        var flow = SystemSetupFlow()
        try flow.start(snapshot: state(), preset: .simple)
        return flow
    }

    func testSimplePresetHasNoMeasureOrMicrophoneStep() {
        XCTAssertEqual(SystemSetupPreset.simple.steps, [.output, .topology, .levels, .save])
        XCTAssertEqual(SystemSetupPreset.full.steps, SystemSetupStep.allCases.filter { $0 != .levels })
        for step in [SystemSetupStep.microphone, .measure, .alignment, .bass, .correction, .verify] {
            XCTAssertFalse(SystemSetupPreset.simple.steps.contains(step), "\(step)")
        }
    }

    func testSimpleFlowWalksOutputSpeakersLevelsDoneAndLevelsCanBeSkipped() throws {
        var flow = try runningSimpleFlow()
        flow.choices.outputUID = "out"
        flow.choices.sampleRate = 48_000
        try flow.next()
        XCTAssertEqual(flow.step, .topology)
        flow.choices.topology = .stereo
        try flow.next()
        XCTAssertEqual(flow.step, .levels)
        XCTAssertTrue(flow.canSkip(.levels))
        try flow.skip()
        XCTAssertEqual(flow.step, .save)
        XCTAssertFalse(flow.savesAsNotVerified, "nothing is measured, so the profile is not labelled Not verified")
    }

    func testOpeningTheFullSetupKeepsChoicesAndMakesStepsReachable() throws {
        var flow = try runningSimpleFlow()
        flow.choices.outputUID = "out"
        flow.choices.sampleRate = 96_000
        try flow.openFullSetup()
        XCTAssertEqual(flow.preset, .full)
        XCTAssertEqual(flow.choices.outputUID, "out")
        XCTAssertEqual(flow.following(.topology), .microphone)
        XCTAssertTrue(flow.skipped.contains(.levels))
    }

    func testPresetSurvivesSessionRoundTripAndOldSessionsLoadAsFull() throws {
        let simple = try runningSimpleFlow()
        let data = try JSONEncoder().encode(simple)
        XCTAssertEqual(try JSONDecoder().decode(SystemSetupFlow.self, from: data).preset, .simple)
        var full = SystemSetupFlow()
        try full.start(snapshot: state())
        XCTAssertEqual(try JSONDecoder().decode(SystemSetupFlow.self, from: JSONEncoder().encode(full)).preset, .full)
    }

    func testLevelPlanKeepsTheByEarToneInsideTheSafeRange() {
        var plan = SystemSetupLevelPlan()
        plan.enterByEarRange()
        XCTAssertEqual(plan.levelDB, -30)
        plan.lowerByEar()
        XCTAssertEqual(plan.levelDB, -30, "never below the by-ear floor")
        for _ in 0..<20 { plan.raise() }
        XCTAssertEqual(plan.levelDB, SystemSetupLevelPlan.ceilingDB)
        XCTAssertLessThanOrEqual(plan.levelDB, -6)
    }

    // MARK: Production model

    func testSimpleStereoPlusSubAppliesCrossoverWithNoMicrophoneAndFullKeepsIt() throws {
        for rate in [44_100.0, 96_000, 384_000] {
            let rig = try OfflineSetupRig(rate: rate, seats: 1, outputChannels: 6)
            defer { rig.tearDown() }
            let model = rig.model
            let label = "\(rate) Hz"
            model.begin(preset: .simple)
            XCTAssertEqual(model.visibleSteps, [.output, .topology, .levels, .save], label)
            model.chooseOutput(uid: OfflineSetupRig.outputUID)
            model.next()
            XCTAssertEqual(model.step, .topology, label)
            model.chooseSimpleSpeakers(withSub: true)
            XCTAssertTrue(model.simpleHasSub, label)
            XCTAssertEqual(model.topologyPreset.crossoverHz, 80, "the crossover defaults to 80 Hz")
            model.topologyPreset.crossoverHz = 100
            model.next()
            XCTAssertEqual(model.step, .levels, "\(label): \(model.message ?? "")")
            XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, 100, label)
            XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled, label)
            // The tone uses the engine's live graph only (offline there is none, so it is refused) and never opens the microphone.
            let lane = try XCTUnwrap(model.noiseChannels.first?.index, label)
            model.playByEarTone(lane: lane)
            XCTAssertGreaterThanOrEqual(model.level.levelDB, -30, label)
            XCTAssertLessThanOrEqual(model.level.levelDB, -6, label)
            XCTAssertFalse(model.levelMonitor.isRunning, "\(label): the simple setup never uses the microphone")
            model.stopNoise()
            model.skip()
            XCTAssertEqual(model.step, .save, label)
            XCTAssertFalse(model.nextBlockedReason != nil, "\(label): \(model.nextBlockedReason ?? "")")
            model.save()
            XCTAssertNotNil(model.savedProfileName, "\(label): \(model.message ?? "")")
            XCTAssertTrue(model.simpleFinished, label)
            XCTAssertTrue(model.summary?.lines.contains { $0.contains("Crossover: 100 Hz") } == true, label)

            let saved = try XCTUnwrap(rig.profiles.selectedSystemProfile?.state, label)
            model.beginFullAfterSimple()
            XCTAssertEqual(model.preset, .full, label)
            XCTAssertEqual(model.step, .output, label)
            XCTAssertEqual(model.arrangement, saved.systemArrangement, label)
            XCTAssertEqual(model.topologyPreset.crossoverHz, 100, "\(label): the crossover is kept")
        }
    }

    // MARK: A saved run of the other preset must not take over (E38 S25 fix)

    func testSavedFullSessionDoesNotTakeOverSimpleAndItsSettingsAreRestored() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
        defer { rig.tearDown() }
        let model = rig.model
        model.begin(preset: .full)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.closeForLater()
        var restored = 0
        model.restoreOverride = { _ in restored += 1; return nil }
        model.begin(preset: .simple)
        XCTAssertEqual(model.preset, .simple)
        XCTAssertEqual(model.step, .output)
        XCTAssertEqual(model.visibleSteps, [.output, .topology, .levels, .save])
        for step in [SystemSetupStep.microphone, .measure, .alignment, .bass, .correction, .verify] {
            XCTAssertFalse(model.visibleSteps.contains(step), "\(step)")
        }
        XCTAssertEqual(restored, 1, "the set-aside run's settings are put back")
        XCTAssertEqual(model.message, "Your unfinished full setup was set aside.")
    }

    func testSavedFullSessionStillResumesForFull() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
        defer { rig.tearDown() }
        let model = rig.model
        model.begin(preset: .full)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        let step = model.step
        model.closeForLater()
        model.begin(preset: .full)
        XCTAssertEqual(model.preset, .full)
        XCTAssertEqual(model.step, step)
        XCTAssertNotEqual(model.step, .output)
    }

    func testSavedSimpleSessionDoesNotTakeOverFull() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
        defer { rig.tearDown() }
        let model = rig.model
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.closeForLater()
        model.begin(preset: .full)
        XCTAssertEqual(model.preset, .full)
        XCTAssertEqual(model.step, .output)
        XCTAssertTrue(model.visibleSteps.contains(.measure))
        XCTAssertEqual(model.message, "Your unfinished simple setup was set aside.")
    }

    func testSimpleStereoTrimGoesThroughTheProductionApplierAndFullKeepsIt() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2)
        defer { rig.tearDown() }
        let model = rig.model
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.chooseSimpleSpeakers(withSub: false)
        XCTAssertFalse(model.simpleHasSub)
        model.next()
        XCTAssertEqual(model.step, .levels)
        XCTAssertTrue(model.simpleCanTrim)
        model.nudgeSimpleTrim(.left, byDB: 2)
        model.nudgeSimpleTrim(.right, byDB: -1)
        XCTAssertEqual(model.simpleTrimDB(.left), 2)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.systemArrangement?.stereoAlignment?.left.trimDB, 2)
        model.nudgeSimpleTrim(.left, byDB: 100)
        XCTAssertEqual(model.simpleTrimDB(.left), SpeakerFeedCalibration.trimRangeDB.upperBound, "clamped to the feed range")
        model.nudgeSimpleTrim(.left, byDB: -100)
        model.nudgeSimpleTrim(.left, byDB: 22)
        XCTAssertEqual(model.simpleTrimDB(.left), 2)
        model.next()
        XCTAssertEqual(model.step, .save)
        model.save()
        model.beginFullAfterSimple()
        XCTAssertEqual(model.arrangement?.stereoAlignment?.left.trimDB, 2)
        XCTAssertEqual(model.arrangement?.stereoAlignment?.right.trimDB, -1)
    }

    // MARK: Screen fit (AGENTS.md section 13)

    /// Every laid-out view lies inside the page width (SwiftUI plain buttons are not AppKit controls, so walk all views).
    private func assertFits(_ view: some View, width: CGFloat, height: CGFloat, label: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let page = HostedPage(view.frame(width: width, alignment: .topLeading), size: CGSize(width: width, height: height))
        var views = 0
        func walk(_ v: NSView) {
            let frame = v.convert(v.bounds, to: page.hosting)
            if !(v is NSScroller), frame.width > 0 {
                views += 1
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(label): \(type(of: v)) left of the page at \(width)", file: file, line: line)
                XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(label): \(type(of: v)) past the page width at \(width)", file: file, line: line)
            }
            v.subviews.forEach(walk)
        }
        walk(page.hosting)
        XCTAssertGreaterThan(views, 1, "\(label) lays out views", file: file, line: line)
    }

    func testBannerAndSimpleStepsFitAt1280x800And1920x1000() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 6)
        defer { rig.tearDown() }
        rig.model.begin(preset: .simple)
        rig.model.chooseOutput(uid: OfflineSetupRig.outputUID)
        rig.model.chooseSimpleSpeakers(withSub: true)
        for (width, height) in [(CGFloat(1_280), CGFloat(800)), (1_920, 1_000)] {
            let banner = SystemSetupEntryCard(availability: .offer, start: {}, startSimple: {}, openHeadphones: {})
            assertFits(banner, width: width, height: height, label: "banner")
            assertFits(SystemSetupSimpleSpeakersStep(model: rig.model), width: width, height: height, label: "speakers")
            assertFits(SystemSetupLevelsByEarStep(model: rig.model), width: width, height: height, label: "levels")
            assertFits(SystemSetupSimpleDoneStep(model: rig.model), width: width, height: height, label: "done")
        }
    }
}
