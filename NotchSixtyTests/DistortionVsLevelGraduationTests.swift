import SwiftUI
import XCTest
@testable import NotchSixty

/// E11 S12b: `e11.distortion-vs-level` graduated. End to end through the production types with no flag override: the
/// draft toggle makes the series, captures stop it by the rule, the session survives a store round trip, the offer is
/// built but never applied, a protection-ceiling stop clears once protection allows the step (G6), and a shared-clock
/// step says why it has no multitone (G5). Plus the flags-off path.
@MainActor
final class DistortionVsLevelGraduationTests: XCTestCase {
    private let playbackSystemID = UUID()
    private let microphone = SpeakerOptimizerMicrophoneIdentity(
        deviceUID: "e11-s12b-mic", inputChannelIndex: 0, calibrationFingerprint: nil)
    private let source: MultichannelCalibrationSource = .speaker(.frontLeft)
    private let lanes = [AudioIOEngine.OutputProtectionLane(index: 0, label: "Front Left", isSub: false)]

    override func setUp() {
        super.setUp()
        FeatureFlags().resetOverrides()
    }

    override func tearDown() {
        FeatureFlags().resetOverrides()
        super.tearDown()
    }

    func testGraduatedFlagIsAvailableByDefault() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the nightly flags-off matrix forces graduated flags off; testFlagsOffPath covers that path")
        XCTAssertTrue(FeatureFlag.all.contains(.distortionVsLevel))
        XCTAssertTrue(FeatureFlag.distortionVsLevel.graduated)
        XCTAssertTrue(FeatureFlags().isEnabled(.distortionVsLevel))
    }

    func testFlagsOffPath() throws {
        let flags = FeatureFlags()
        flags.setEnabled(false, for: .distortionVsLevel)
        XCTAssertFalse(flags.isEnabled(.distortionVsLevel))
        // A stored series still loads and reports with the flag off.
        let session = try seriesSession(stopAfter: 2)
        XCTAssertNoThrow(try session.validateStructure())
        XCTAssertNotNil(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)
    }

    func testDraftToStoredSeriesToStopAndOfferNeverApplied() throws {
        var draft = SpeakerMeasurementLabProtocolDraft()
        draft.measuresDistortionVsLevel = true
        let series = try draft.makeProtocols()
        XCTAssertEqual(series.compactMap(\.excitationLevelDBFS), [-30, -24, -18, -12, -6])

        let session = try seriesSession(stopAfter: 3, series: series)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dvl-grad-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpeakerMeasurementLabSessionStore(rootDirectory: root)
        try store.save(session)
        let loaded = try XCTUnwrap(try store.load(session.id))
        XCTAssertEqual(loaded.levelSeriesStops, session.levelSeriesStops)

        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: loaded).first)
        XCTAssertEqual(report.stop?.reason, .thd)
        XCTAssertEqual(report.cleanLevelDBFS, -18)
        let dynamics = DynamicsConfiguration()
        let offer = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesProtection.offer(for: report, dynamics: dynamics, lanes: lanes))
        XCTAssertEqual(offer.ceilingDB, -18)
        XCTAssertNil(dynamics.outputProtection, "the offer applies nothing until the user accepts")
        XCTAssertFalse(SpeakerMeasurementLabLevelSeriesProtection.canClearStop(report, in: loaded, dynamics: dynamics, lanes: lanes),
                       "a measured THD stop never clears")
    }

    func testProtectionCeilingStopClearsOnlyOnceProtectionAllowsTheStep() throws {
        let series = try makeSeries()
        var session = try seriesSession(stopAfter: nil, series: series, capturedSteps: 2)
        var dynamics = DynamicsConfiguration()
        dynamics.limiter.enabled = true
        dynamics.limiter.ceilingDB = -20
        let stop = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesProtection.refusal(for: series[2], dynamics: dynamics, lanes: lanes))
        session.levelSeriesStops = [stop]
        try session.validateStructure()
        let evaluator = SpeakerMeasurementLabLevelSeriesEvaluator()
        var report = try XCTUnwrap(evaluator.reports(for: session).first)
        XCTAssertFalse(SpeakerMeasurementLabLevelSeriesProtection.canClearStop(report, in: session, dynamics: dynamics, lanes: lanes),
                       "still above the ceiling")

        dynamics.limiter.ceilingDB = -6
        XCTAssertTrue(SpeakerMeasurementLabLevelSeriesProtection.canClearStop(report, in: session, dynamics: dynamics, lanes: lanes))
        let cleared = try SpeakerMeasurementLabSessionOrchestrator().clearingProtectionStop(in: session, seriesID: stop.seriesID)
        XCTAssertNil(cleared.levelSeriesStops)
        XCTAssertEqual(cleared.captures.count, session.captures.count, "no capture is discarded")
        XCTAssertEqual(try SpeakerMeasurementLabSessionOrchestrator().nextPendingStep(for: cleared)?.labProtocol.id, series[2].id)
        report = try XCTUnwrap(evaluator.reports(for: cleared).first)
        XCTAssertNil(report.stop)

        // A THD stop is not touched by the clear.
        var thdStopped = session
        thdStopped.levelSeriesStops = [SpeakerMeasurementLabLevelSeriesStop(
            seriesID: stop.seriesID, protocolID: series[2].id, levelDBFS: -18, reason: .thd)]
        let kept = try SpeakerMeasurementLabSessionOrchestrator().clearingProtectionStop(in: thdStopped, seriesID: stop.seriesID)
        XCTAssertEqual(kept.levelSeriesStops?.first?.reason, .thd)
    }

    func testSharedClockStepSaysWhyThereIsNoMultitone() throws {
        var session = try seriesSession(stopAfter: nil, series: try makeSeries(), capturedSteps: 1)
        XCTAssertFalse(try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first).steps[0].sharedClockReference)
        let first = session.captures[0]
        session.captures[0].sharedClockReference = SpeakerMeasurementLabSharedClockReferenceEvidence(
            inputDeviceUID: "ref", inputChannelIndex: 1, outputReferenceDeviceUID: "out", sampleRate: 48_000,
            directArrivalSeconds: 0.003, transferFunction: first.transferFunction, quality: first.quality)
        session.captures[0].levelDistortion?.multitoneFrequencyHz = nil
        session.captures[0].levelDistortion?.multitoneDistortionAndNoiseDB = nil
        session.captures[0].levelDistortion?.multitoneTotalDistortionAndNoisePercent = nil
        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)
        XCTAssertTrue(report.steps[0].sharedClockReference)
        XCTAssertNil(report.steps[0].multitone)
        XCTAssertTrue(SpeakerLabLevelSeriesText.sharedClockNote.contains("shared-clock"))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ScrollView {
                    SpeakerLabLevelSeriesReportView(report: report, offer: nil, accept: { _ in }, canClearStop: true, clearStop: {})
                        .padding(28)
                },
                size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width)
        }
    }

    // MARK: Helpers

    private func makeSeries() throws -> [SpeakerMeasurementLabProtocol] {
        try SpeakerMeasurementLabLevelSeriesPolicy.makeProtocols(
            name: "On-Axis",
            request: SpeakerMeasurementLabRequest(
                mode: .wholeSpeakerOnAxis, target: .acousticSource(source),
                geometry: SpeakerMeasurementLabGeometry(distanceMeters: 1.0)))
    }

    /// The series with the first `capturedSteps` steps clean; with `stopAfter` (a step index) that step reads 10 % THD.
    private func seriesSession(
        stopAfter: Int?, series givenSeries: [SpeakerMeasurementLabProtocol]? = nil, capturedSteps: Int? = nil
    ) throws -> SpeakerMeasurementLabSession {
        let series = try givenSeries ?? makeSeries()
        var session = SpeakerMeasurementLabSession(
            playbackSystemID: playbackSystemID, routingSignature: "e11-s12b-route", microphone: microphone,
            sampleRate: 48_000, protocols: series, captures: [],
            createdAt: Date(timeIntervalSince1970: 1_796_000_000), modifiedAt: Date(timeIntervalSince1970: 1_796_000_000))
        let limit = capturedSteps ?? (stopAfter.map { $0 + 1 } ?? 0)
        for (index, step) in series.enumerated() where index < limit {
            for repeatIndex in 0..<step.request.repeatCount where session.levelSeriesStops == nil {
                let hot = stopAfter == index
                session = try SpeakerMeasurementLabSessionOrchestrator().appending(
                    capture(step, repeatIndex: repeatIndex, thdDB: hot ? -20 : -60), to: session,
                    for: SpeakerMeasurementLabSessionStep(labProtocol: step, repeatIndex: repeatIndex))
                if let stop = SpeakerMeasurementLabLevelSeriesEvaluator().stop(afterCaptureOf: step.id, in: session) {
                    session.levelSeriesStops = (session.levelSeriesStops ?? []) + [stop]
                }
            }
        }
        try session.validateStructure()
        return session
    }

    private func capture(_ step: SpeakerMeasurementLabProtocol, repeatIndex: Int, thdDB: Double) -> SpeakerMeasurementLabCapture {
        let grid = (0..<64).map { 100 * pow(100.0, Double($0) / 63.0) }
        let level = step.excitationLevelDBFS ?? -30
        let thdGrid = (0..<40).map { 30 * pow(10_000 / 30.0, Double($0) / 39.0) }
        return SpeakerMeasurementLabCapture(
            protocolID: step.id, repeatIndex: repeatIndex,
            capturedAt: Date(timeIntervalSince1970: 1_796_000_100 + Double(repeatIndex)),
            playbackSystemID: playbackSystemID, routingSignature: "e11-s12b-route", microphone: microphone,
            excitationLevelDBFS: level, sampleRate: 48_000, source: source,
            impulseResponse: [0, 0.1, 1, 0.2, 0],
            transferFunction: RoomCorrectionFrequencyResponse(
                frequenciesHz: grid,
                magnitudeDB: grid.map { 2 * exp(-0.5 * pow(log2($0 / 1_200) / 1.1, 2)) + Double(repeatIndex - 1) * 0.01 },
                phaseRadians: grid.map { 0.02 * log2($0 / 1_000) + Double(repeatIndex - 1) * 0.003 }),
            quality: RoomCorrectionMeasurementQuality(
                clipped: false, playbackPeakDBFS: level + 1, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
                estimatedSNRDB: 55, sweepComplete: true, directArrivalSeconds: 0.003 + Double(repeatIndex) * 0.00002,
                usableLowHz: 100, usableHighHz: 10_000, warnings: []),
            levelDistortion: SpeakerMeasurementLabLevelDistortion(
                thdFrequencyHz: thdGrid, thdDB: Array(repeating: thdDB, count: thdGrid.count),
                multitoneFrequencyHz: repeatIndex == 0 ? [100, 1_000, 10_000] : nil,
                multitoneDistortionAndNoiseDB: repeatIndex == 0 ? [thdDB - 5, thdDB - 5, thdDB - 5] : nil,
                multitoneTotalDistortionAndNoisePercent: repeatIndex == 0 ? 100 * pow(10, (thdDB - 5) / 20) : nil))
    }
}
