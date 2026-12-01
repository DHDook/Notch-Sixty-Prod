import SwiftUI
import XCTest
@testable import NotchSixty

/// E12 S18 part 4: with `e12.system-pages` on, one capture (the shared multichannel calibration controller the
/// Measure tab hosts) is read by the Calibrate pages and carried to an installed, verified correction, with no
/// second capture screen. Runs the production controllers against the synthetic 2.1 reference room.
@MainActor
final class MeasureToVerifiedCorrectionTests: XCTestCase {
    private let flags = FeatureFlags()

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off, and off wins over a test override")
        flags.resetOverrides()
        flags.setEnabled(true, for: .systemPages)
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    func testOneCaptureReachesAVerifiedCorrectionAtEveryRate() async throws {
        for rate in SystemSetupEndToEndTests.rates {
            let rig = try OfflineSetupRig(rate: rate)
            defer { rig.tearDown() }
            let label = "\(rate) Hz"
            let model = rig.model
            rig.chooseTwoPointOneThroughWizard()
            model.selectMicrophone(uid: OfflineSetupRig.inputUID)
            model.acceptSweepLevel(measuredSPLdBC: 75)
            model.next()
            model.next()
            XCTAssertEqual(model.step, .measure, "\(label): \(model.message ?? "")")

            // The capture: three seats through the shared calibration controller (the Measure tab's campaign).
            model.prepareMeasure()
            model.addSeat()
            model.addSeat()
            await model.measureAll()
            XCTAssertGreaterThan(rig.calibration.completedMeasurementCount, 0, label)
            XCTAssertEqual(rig.calibration.completedMeasurementCount, rig.calibration.totalMeasurementCount, label)

            // Calibrate > Alignment reads that same store: "Use measurements" re-reads it, nothing is re-captured.
            let stored = rig.calibration.completedMeasurementCount
            rig.calibration.prepareForUse()
            XCTAssertEqual(rig.calibration.completedMeasurementCount, stored, label)
            XCTAssertEqual(rig.transports.made, 9, "\(label): one capture only")

            model.next()
            await model.computeAlignment()
            XCTAssertNotNil(model.alignment, "\(label): \(model.message ?? "")")
            model.applyAlignment()
            model.next()
            model.computeBass()
            await model.applyBass()
            XCTAssertTrue(model.choices.bassApplied, label)
            // The trial room hears the subwoofer too, as in SystemSetupEndToEndTests.
            if let bass = model.bass, bass.mode == .jointOptimised {
                let layout = SyntheticReferenceRoom(rate: rate, seatCount: 3, sourcesPerSeat: 3)
                let range = PhysicalSubwooferCalibration.gainRangeDB
                rig.trialPlayer.subPaths = bass.rows.compactMap { row in
                    guard case .subwoofer(let index) = row.source else { return nil }
                    return OfflineTrialSweepPlayer.SubPath(
                        lane: 2 + Int(index), room: layout.room(measurement: 2, outputChannel: 2),
                        gainDB: min(range.upperBound, max(range.lowerBound, row.gainDB)),
                        delaySeconds: min(PhysicalSubwooferCalibration.delayRangeMilliseconds.upperBound,
                                          max(0, row.delayMilliseconds)) / 1_000,
                        inverted: row.polarityInverted)
                }
            }
            model.next()
            model.prepareCorrection()
            await model.applyCorrection()
            XCTAssertTrue(model.choices.correctionApplied, "\(label): \(model.message ?? "")")
            rig.trialPlayer.mainDelaySeconds = rig.engine.roomCorrectionConfiguration.lanes?.laneDelays
                .first { $0.lane == 0 }?.seconds ?? 0
            model.next()
            model.runVerification()
            for _ in 0..<600 where model.isVerifying { try? await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(model.choices.verificationPassed, true, "\(label): \(model.message ?? "")")
            XCTAssertEqual(rig.transports.made, 9, "\(label): verification and design made no further capture")
        }
    }

    /// The capture half and the apply half of Speaker tuning drive one set of controllers, so a baseline captured on
    /// Measure is the one Calibrate > Alignment applies from (G131).
    func testSpeakerTuningCaptureAndApplyShareOneSession() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let holder = SpeakerTuningSessionHolder()
        let first = holder.session(engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone)
        let second = holder.session(engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone)
        XCTAssertTrue(first === second)

        XCTAssertTrue(CalibrationWorkspaceMode.tuningCapture.showsTuning)
        XCTAssertFalse(CalibrationWorkspaceMode.tuningCapture.showsTuningApply)
        XCTAssertTrue(CalibrationWorkspaceMode.designOnly.showsTuningApply)
        XCTAssertFalse(CalibrationWorkspaceMode.designOnly.showsTuning)
        XCTAssertFalse(CalibrationWorkspaceMode.captureOnly.showsTuningApply)
        XCTAssertTrue(CalibrationWorkspaceMode.full.showsTuning && CalibrationWorkspaceMode.full.showsTuningApply)
    }

    func testCalibrateAlignmentHostsApplyCardsAndFits() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let holder = SpeakerTuningSessionHolder()
        let session = holder.session(engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone)
        let navigation = ProductionNavigation()
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for mode in [CalibrationWorkspaceMode.tuningCapture, .designOnly] {
                let page = HostedPage(
                    ProductionMultichannelCalibrationWorkspace(
                        engine: rig.engine, calibration: rig.calibration, microphone: rig.microphone,
                        profiles: rig.profiles, mode: mode, navigation: navigation, tuning: session),
                    size: size)
                for c in page.controls {
                    let frame = c.view.convert(c.view.bounds, to: page.hosting)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(c.label) past the page at \(size.width)")
                }
            }
        }
    }

    func testSummaryCurvesUseTheSetupGraph() throws {
        let curve = try XCTUnwrap(SystemCalibrationCurve(
            frequenciesHz: [20, 200, 2_000, 20_000], beforeDB: [6, -3, 2, 0], afterDB: [1, 0, -1, 0]))
        let graph = SystemCalibrationCurveView.graph(for: SystemCalibrationSeatCurve(seat: "Seat 1", curve: curve))
        XCTAssertEqual(graph.curves.map(\.id), ["before", "after"])
        XCTAssertEqual(graph.lowHz, 20)
        XCTAssertEqual(graph.highHz, 20_000)
        XCTAssertEqual(graph.curves[1].levelsDB, [1, 0, -1, 0])
    }
}

/// E12 S18 part 5: `e12.system-pages` is graduated (default on, available, never armed); the flags-off path stays
/// reachable through the launch argument and a debug override.
@MainActor
final class SystemPagesGraduationTests: XCTestCase {
    func testFlagIsGraduatedAndStaysRegistered() {
        XCTAssertTrue(FeatureFlag.systemPages.graduated)
        XCTAssertTrue(FeatureFlag.all.contains(FeatureFlag.systemPages))
    }

    func testReleaseDefaultsOnAndLaunchArgumentSwitchesItOff() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "sp-grad-\(UUID().uuidString)"))
        let on = FeatureFlags(known: FeatureFlag.all, defaults: store, policy: .launchArgumentOnly, arguments: [], environment: [:])
        XCTAssertTrue(on.isEnabled(.systemPages))
        let off = FeatureFlags(known: FeatureFlag.all, defaults: store, policy: .launchArgumentOnly,
                               arguments: ["-NotchSixtyFeatures", "-e12.system-pages"], environment: [:])
        XCTAssertFalse(off.isEnabled(.systemPages))
    }

    func testFlagsOffPathStaysReachableThroughOverride() throws {
        let flags = FeatureFlags()
        flags.resetOverrides()
        defer { flags.resetOverrides() }
        flags.setEnabled(false, for: .systemPages)
        XCTAssertFalse(flags.isEnabled(.systemPages))
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "off wins over a test override under the flags-off matrix")
        flags.setEnabled(true, for: .systemPages)
        XCTAssertTrue(flags.isEnabled(.systemPages))
    }
}
