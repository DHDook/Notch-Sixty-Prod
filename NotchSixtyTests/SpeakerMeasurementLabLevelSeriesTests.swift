import SwiftUI
import XCTest
@testable import NotchSixty

/// E11 S12: distortion and compression against level. The plan and stop limits come from the core (owner rules of 7 Dec
/// 2026); the acquisition split and THD/multitone analysis run on a synthetic tanh speaker at the eight standard rates;
/// the stop rule, closed steps, protection refusal and the protection offer are pure functions of the session.
@MainActor
final class SpeakerMeasurementLabLevelSeriesTests: XCTestCase {
    let playbackSystemID = UUID(uuidString: "E1100000-AAAA-BBBB-CCCC-DDDDDDDDDDDD")!
    let microphone = SpeakerOptimizerMicrophoneIdentity(
        deviceUID: "e11-s12-mic", inputChannelIndex: 0, calibrationFingerprint: nil)
    let source: MultichannelCalibrationSource = .speaker(.frontLeft)
    static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    // MARK: Plan and protocols

    func testPlanFollowsTheOwnerRules() throws {
        XCTAssertEqual(try MeasurementCore.levelPlan(), [-30, -24, -18, -12, -6])
        let rules = MeasurementCore.LevelSeriesRules.standard
        XCTAssertEqual(rules.startDBFS, -30)
        XCTAssertEqual(rules.stepDB, 6)
        XCTAssertEqual(rules.capDBFS, N60_MEASURE_LEVEL_CAP_DBFS)
        XCTAssertEqual(rules.thdStopPercent, 3)
        XCTAssertEqual(rules.compressionStopDB, 1)
        XCTAssertEqual(MeasurementCore.LevelSeriesRules.hardCapDBFS, N60_MEASURE_LEVEL_CAP_DBFS)
        XCTAssertTrue(SpeakerMeasurementLabLevelSeriesPolicy.isPlannedLevel(-6))
        XCTAssertFalse(SpeakerMeasurementLabLevelSeriesPolicy.isPlannedLevel(-5))
        XCTAssertFalse(SpeakerMeasurementLabLevelSeriesPolicy.isPlannedLevel(-27))
        XCTAssertEqual(
            SpeakerLabLevelSeriesText.planSummary(rules),
            "-30 dBFS to -6 dBFS in 6 dB steps; stops at 3 % THD or 1 dB compression")
    }

    func testDraftAddsOneAscendingSeriesAndOtherModesNever() throws {
        var draft = SpeakerMeasurementLabProtocolDraft()
        draft.measuresDistortionVsLevel = true
        let series = try draft.makeProtocols()
        XCTAssertEqual(series.compactMap(\.excitationLevelDBFS), [-30, -24, -18, -12, -6])
        XCTAssertEqual(Set(series.compactMap(\.levelSeriesID)).count, 1)
        XCTAssertTrue(series.allSatisfy { $0.levelSeriesID != nil && $0.request.mode == .wholeSpeakerOnAxis })
        XCTAssertEqual(series.first?.name, "On-Axis · -30 dBFS")

        draft.applyModeDefaults(.wholeSpeakerOffAxis)
        XCTAssertFalse(draft.measuresDistortionVsLevel)
        XCTAssertNil(try draft.makeProtocols().first?.levelSeriesID)

        // A series step above the cap, off the plan or off-axis is refused; an ordinary protocol keeps -12 dBFS.
        var above = series[4]
        above.excitationLevelDBFS = -5
        XCTAssertThrowsError(try above.validateForAcquisition())
        var offPlan = series[0]
        offPlan.excitationLevelDBFS = -27
        XCTAssertThrowsError(try offPlan.validateForAcquisition())
        var offAxis = series[0]
        offAxis.request.mode = .wholeSpeakerOffAxis
        XCTAssertThrowsError(try offAxis.validateForAcquisition())
        var ordinary = series[4]
        ordinary.levelSeriesID = nil
        XCTAssertThrowsError(try ordinary.validateForAcquisition())
    }

    func testFlagIsRegisteredAndGraduated() {
        XCTAssertTrue(FeatureFlag.all.contains(.distortionVsLevel))
        XCTAssertEqual(FeatureFlag.distortionVsLevel.id, "e11.distortion-vs-level")
        XCTAssertEqual(FeatureFlag.distortionVsLevel.epic, "E11")
        XCTAssertTrue(FeatureFlag.distortionVsLevel.graduated)
    }

    // MARK: Acquisition at the eight rates (reference-lab case: a tanh speaker)

    func testExcitationSplitsAndTHDTracksATanhSpeakerAtEveryRate() throws {
        // tanh(a x) / a ~ x - a^2 x^3 / 3: H3 / H1 = (a A)^2 / 12 for a sine of peak A (first-order regime).
        let a = 3.09
        let level = -12.0
        let amplitude = pow(10, level / 20)
        let expectedPercent = 100 * pow(a * amplitude, 2) / 12
        for rate in Self.rates {
            let program = try sweepProgram(rate: rate, level: level)
            let excitation = try SpeakerMeasurementLabLevelSeriesExcitation.make(program: program, repeatIndex: 0)
            let period = Int(n60_measure_multitone_period(rate))
            XCTAssertEqual(excitation.sweepCaptureFrameCount, program.captureFrameCount)
            XCTAssertEqual(
                excitation.outputSamples.count,
                program.sweepSamples.count + program.tailFrames
                    + SpeakerMeasurementLabLevelSeriesPolicy.multitonePlayedPeriods * period, "\(rate)")
            XCTAssertEqual(
                excitation.multitoneStartFrame,
                program.leadInFrames + program.sweepSamples.count + program.tailFrames + period)
            XCTAssertLessThanOrEqual(
                excitation.outputSamples.map { abs($0) }.max() ?? 1, Float(amplitude) * 1.001, "peak at \(rate)")
            XCTAssertNil(try SpeakerMeasurementLabLevelSeriesExcitation.make(program: program, repeatIndex: 1)
                .multitoneStartFrame)

            let clean = try excitation.analyze(rawCapture: capture(excitation, program, a: nil), program: program)
            let bent = try excitation.analyze(rawCapture: capture(excitation, program, a: a), program: program)

            let cleanTHD = inBand(clean).map(\.percent)
            let bentTHD = inBand(bent).map(\.percent)
            XCTAssertFalse(bentTHD.isEmpty, "\(rate)")
            XCTAssertLessThan(cleanTHD.max() ?? 1, 0.1, "linear THD at \(rate)")
            let median = bentTHD.sorted()[bentTHD.count / 2]
            XCTAssertEqual(median, expectedPercent, accuracy: expectedPercent * 0.35, "tanh THD at \(rate)")

            let cleanDN = try XCTUnwrap(clean.multitoneTotalDistortionAndNoisePercent)
            let bentDN = try XCTUnwrap(bent.multitoneTotalDistortionAndNoisePercent)
            XCTAssertFalse(bent.multitoneFrequencyHz?.isEmpty ?? true)
            XCTAssertLessThan(cleanDN, 0.1, "linear multitone at \(rate)")
            XCTAssertGreaterThan(bentDN, 1, "tanh multitone at \(rate)")

            // The ordinary sweep analysis sees exactly the program's capture length.
            let raw = MultichannelCalibrationCapture(samples: capture(excitation, program, a: nil))
            XCTAssertEqual(excitation.sweepCapture(raw).samples.count, program.captureFrameCount)
        }
    }

    // MARK: Stop rule and closed steps

    func testTHDStopClosesTheStepAndEverythingAbove() throws {
        let series = try makeSeries()
        var session = makeSession(series)
        session = try appendStep(series[0], to: session, thdDB: -60)
        session = try appendStep(series[1], to: session, thdDB: -55)
        XCTAssertNil(session.levelSeriesStops)

        // First repeat of -18 dBFS reads 10 % THD: the series stops there.
        session = try append(series[2], repeatIndex: 0, to: session, thdDB: -20)
        let stop = try XCTUnwrap(session.levelSeriesStops?.first)
        XCTAssertEqual(stop.reason, .thd)
        XCTAssertEqual(stop.levelDBFS, -18)
        XCTAssertTrue(series[2...].allSatisfy(session.isClosedByLevelSeriesStop))
        XCTAssertFalse(session.isClosedByLevelSeriesStop(series[1]))

        let progress = try SpeakerMeasurementLabSessionOrchestrator().progress(for: session)
        XCTAssertTrue(progress.complete)
        XCTAssertNil(progress.nextStep)
        XCTAssertThrowsError(try SpeakerMeasurementLabSessionOrchestrator().appending(
            capture(series[3], repeatIndex: 0, thdDB: -60), to: session,
            for: SpeakerMeasurementLabSessionStep(labProtocol: series[3], repeatIndex: 0)))

        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)
        XCTAssertTrue(report.finished)
        XCTAssertEqual(report.cleanLevelDBFS, -24)
        XCTAssertEqual(report.verdict?.stoppedForTHD, true)
        XCTAssertEqual(report.steps.map(\.closed), [false, false, true, true, true])
        XCTAssertEqual(SpeakerLabLevelSeriesText.cleanLevel(report), "-24 dBFS")

        // Retrying the stop step reopens the series.
        let retried = try SpeakerMeasurementLabSessionOrchestrator().retryLatestCapture(in: session, protocolID: series[2].id)
        XCTAssertNil(retried.levelSeriesStops)
        XCTAssertEqual(try SpeakerMeasurementLabSessionOrchestrator().nextPendingStep(for: retried)?.labProtocol.id, series[2].id)
    }

    func testCompressionAgainstTheLowestStepStopsTheSeries() throws {
        let series = try makeSeries()
        var session = makeSession(series)
        session = try appendStep(series[0], to: session, thdDB: -60)
        session = try appendStep(series[1], to: session, thdDB: -60, deltaDB: -0.4)
        XCTAssertNil(session.levelSeriesStops, "0.4 dB is below the 1 dB limit")
        session = try appendStep(series[2], to: session, thdDB: -60, deltaDB: -1.6)
        let stop = try XCTUnwrap(session.levelSeriesStops?.first)
        XCTAssertEqual(stop.reason, .compression)
        XCTAssertEqual(stop.levelDBFS, -18)

        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)
        XCTAssertEqual(report.cleanLevelDBFS, -24)
        let compressed = try XCTUnwrap(report.steps[2].assessment)
        XCTAssertEqual(compressed.maxCompressionDB, 1.6, accuracy: 0.1)
        XCTAssertTrue(compressed.stoppedForCompression)
        XCTAssertEqual(report.steps[1].assessment?.maxCompressionDB ?? 0, 0.4, accuracy: 0.1)
    }

    func testAMissingAnalysisStopsToBeSafe() throws {
        let series = try makeSeries()
        var session = makeSession(series)
        session = try appendStep(series[0], to: session, thdDB: -60)
        session = try append(series[1], repeatIndex: 0, to: session, thdDB: nil)
        XCTAssertEqual(session.levelSeriesStops?.first?.reason, .analysisFailed)
        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)
        XCTAssertEqual(report.cleanLevelDBFS, -30)
    }

    func testCleanSeriesReachesTheCap() throws {
        let series = try makeSeries()
        var session = makeSession(series)
        for step in series { session = try appendStep(step, to: session, thdDB: -60, deltaDB: -0.2) }
        XCTAssertNil(session.levelSeriesStops)
        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)
        XCTAssertEqual(report.cleanLevelDBFS, -6)
        XCTAssertEqual(report.verdict?.reachedCap, true)
    }

    func testStoredSeriesRoundTripsAndInvalidStopsAreRejected() throws {
        let series = try makeSeries()
        var session = makeSession(series)
        session = try appendStep(series[0], to: session, thdDB: -60)
        session = try append(series[1], repeatIndex: 0, to: session, thdDB: -20)
        let decoded = try JSONDecoder().decode(
            SpeakerMeasurementLabSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded, session)
        XCTAssertNoThrow(try decoded.validateStructure())

        var tampered = session
        tampered.levelSeriesStops = [SpeakerMeasurementLabLevelSeriesStop(
            seriesID: try XCTUnwrap(series[0].levelSeriesID), protocolID: series[0].id, levelDBFS: -30, reason: .thd)]
        XCTAssertThrowsError(try tampered.validateStructure(), "captures above the stop")

        var refusedButPlayed = session
        refusedButPlayed.levelSeriesStops = [SpeakerMeasurementLabLevelSeriesStop(
            seriesID: try XCTUnwrap(series[1].levelSeriesID), protocolID: series[1].id, levelDBFS: -24,
            reason: .protectionCeiling)]
        XCTAssertThrowsError(try refusedButPlayed.validateStructure(), "a refused step has no capture")

        var shuffled = makeSession(Array(series.reversed()))
        shuffled.captures = []
        XCTAssertThrowsError(try shuffled.validateStructure(), "steps are stored ascending")
    }

    // MARK: Protection

    func testStepsAboveTheProtectionCeilingAreRefused() throws {
        let series = try makeSeries()
        let lanes = [
            AudioIOEngine.OutputProtectionLane(index: 0, label: "Left", isSub: false),
            AudioIOEngine.OutputProtectionLane(index: 1, label: "Right", isSub: false),
        ]
        var dynamics = DynamicsConfiguration()
        XCTAssertTrue(series.allSatisfy {
            SpeakerMeasurementLabLevelSeriesProtection.refusal(for: $0, dynamics: dynamics, lanes: lanes) == nil
        }, "limiter off: only the -1 dBFS hard limit, above the -6 dBFS cap")

        dynamics.limiter.enabled = true
        dynamics.limiter.ceilingDB = -10
        XCTAssertEqual(refused(series, dynamics, lanes), [-6])

        dynamics.outputProtection = OutputProtectionSettings(
            independent: true, lanes: [0: OutputProtectionSettings.Lane(ceilingDB: -15)])
        XCTAssertEqual(refused(series, dynamics, lanes), [-12, -6])
        dynamics.outputProtection?.independent = false
        XCTAssertEqual(refused(series, dynamics, lanes), [-6], "a linked program lane follows the program ceiling")

        let stop = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesProtection.refusal(for: series[4], dynamics: dynamics, lanes: lanes))
        XCTAssertEqual(stop.reason, .protectionCeiling)
        var session = makeSession(series)
        session = try appendStep(series[0], to: session, thdDB: -60)
        session.levelSeriesStops = [stop]
        XCTAssertNoThrow(try session.validateStructure())
        XCTAssertTrue(session.isClosedByLevelSeriesStop(series[4]))
        XCTAssertFalse(session.isClosedByLevelSeriesStop(series[3]))
    }

    func testOfferIsBuiltButNeverApplied() throws {
        let series = try makeSeries()
        var session = makeSession(series)
        session = try appendStep(series[0], to: session, thdDB: -60)
        session = try appendStep(series[1], to: session, thdDB: -60)
        let lanes = [AudioIOEngine.OutputProtectionLane(index: 0, label: "Front Left", isSub: false)]
        let dynamics = DynamicsConfiguration()

        // A clean level below the -20 dB ceiling range is never offered (a higher ceiling would not be clean).
        let lowStop = try append(series[2], repeatIndex: 0, to: session, thdDB: -20)
        let lowReport = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: lowStop).first)
        XCTAssertEqual(lowReport.cleanLevelDBFS, -24)
        XCTAssertNil(SpeakerMeasurementLabLevelSeriesProtection.offer(for: lowReport, dynamics: dynamics, lanes: lanes))

        session = try appendStep(series[2], to: session, thdDB: -60)
        session = try append(series[3], repeatIndex: 0, to: session, thdDB: -20)
        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)

        let offer = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesProtection.offer(for: report, dynamics: dynamics, lanes: lanes))
        XCTAssertEqual(offer.ceilingDB, -18)
        XCTAssertEqual(offer.laneIndex, 0)
        XCTAssertTrue(offer.needsLimiter)
        XCTAssertTrue(offer.turnsOnIndependent)
        XCTAssertNil(dynamics.outputProtection, "building the offer changes nothing")
        XCTAssertTrue(SpeakerLabLevelSeriesText.offerMessage(offer).contains("-18 dBFS"))

        let accepted = offer.applied(to: dynamics)
        XCTAssertEqual(accepted.outputProtection?.lane(0).ceilingDB, -18)
        XCTAssertEqual(accepted.outputProtection?.independent, true)
        XCTAssertEqual(accepted.limiter, dynamics.limiter, "accepting never turns the limiter on")

        XCTAssertNil(SpeakerMeasurementLabLevelSeriesProtection.offer(for: report, dynamics: accepted, lanes: lanes),
                     "already that low")
        XCTAssertNil(SpeakerMeasurementLabLevelSeriesProtection.offer(for: report, dynamics: dynamics, lanes: []),
                     "no protection lane")
    }

    // MARK: Screen fit (AGENTS.md section 13)

    func testReportFitsAtBothReferenceSizes() throws {
        let series = try makeSeries()
        var session = makeSession(series)
        for step in series.prefix(3) { session = try appendStep(step, to: session, thdDB: -50, deltaDB: -0.3) }
        session = try append(series[3], repeatIndex: 0, to: session, thdDB: -20)
        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session).first)
        let offer = SpeakerMeasurementLabLevelSeriesProtection.Offer(
            laneIndex: 0, laneLabel: "Front Left", ceilingDB: -18, needsLimiter: true, turnsOnIndependent: true)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ScrollView { SpeakerLabLevelSeriesReportView(report: report, offer: offer, accept: { _ in }).padding(28) },
                size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width, "series card wider than \(size.width)")
        }
    }

    // MARK: Helpers

    func refused(
        _ series: [SpeakerMeasurementLabProtocol], _ dynamics: DynamicsConfiguration,
        _ lanes: [AudioIOEngine.OutputProtectionLane]
    ) -> [Double] {
        series.compactMap {
            SpeakerMeasurementLabLevelSeriesProtection.refusal(for: $0, dynamics: dynamics, lanes: lanes)?.levelDBFS
        }
    }

    func sweepProgram(rate: Double, level: Double) throws -> RoomCorrectionSweepProgram {
        try RoomCorrectionSweepGenerator().makeProgram(settings: RoomCorrectionSweepSettings(
            sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: 20_000, durationSeconds: 2, levelDBFS: level,
            leadInSeconds: 0.1, tailSeconds: 0.5, fadeSeconds: 0.02))
    }

    /// What a microphone would capture: lead-in silence, the played samples through `tanh(a x) / a` (or a wire), then the
    /// transport's tail.
    private func capture(
        _ excitation: SpeakerMeasurementLabLevelSeriesExcitation, _ program: RoomCorrectionSweepProgram, a: Double?
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: program.leadInFrames)
        samples.reserveCapacity(program.leadInFrames + excitation.outputSamples.count + program.tailFrames)
        for x in excitation.outputSamples {
            samples.append(a.map { Float(tanh($0 * Double(x)) / $0) } ?? x)
        }
        samples.append(contentsOf: [Float](repeating: 0, count: program.tailFrames))
        return samples
    }

    private func inBand(_ result: SpeakerMeasurementLabLevelDistortion) -> [(frequency: Double, percent: Double)] {
        zip(result.thdFrequencyHz, result.thdDB)
            .filter { $0.0 >= 100 && $0.0 <= 5_000 }
            .map { ($0.0, 100 * pow(10, $0.1 / 20)) }
    }

    func makeSeries() throws -> [SpeakerMeasurementLabProtocol] {
        try SpeakerMeasurementLabLevelSeriesPolicy.makeProtocols(
            name: "On-Axis",
            request: SpeakerMeasurementLabRequest(
                mode: .wholeSpeakerOnAxis, target: .acousticSource(source),
                geometry: SpeakerMeasurementLabGeometry(distanceMeters: 1.0)))
    }

    func makeSession(_ protocols: [SpeakerMeasurementLabProtocol]) -> SpeakerMeasurementLabSession {
        SpeakerMeasurementLabSession(
            playbackSystemID: playbackSystemID, routingSignature: "e11-s12-route", microphone: microphone,
            sampleRate: 48_000, protocols: protocols, captures: [],
            createdAt: Date(timeIntervalSince1970: 1_796_000_000), modifiedAt: Date(timeIntervalSince1970: 1_796_000_000))
    }

    /// Every repeat of `step`, each followed by the controller's stop check.
    func appendStep(
        _ step: SpeakerMeasurementLabProtocol, to session: SpeakerMeasurementLabSession, thdDB: Double?,
        deltaDB: Double = 0
    ) throws -> SpeakerMeasurementLabSession {
        var updated = session
        for repeatIndex in 0..<step.request.repeatCount where updated.levelSeriesStops == nil {
            updated = try append(step, repeatIndex: repeatIndex, to: updated, thdDB: thdDB, deltaDB: deltaDB)
        }
        return updated
    }

    /// One capture appended through the orchestrator, then the stop rule, as `finishMeasurementIfComplete` does.
    func append(
        _ step: SpeakerMeasurementLabProtocol, repeatIndex: Int, to session: SpeakerMeasurementLabSession,
        thdDB: Double?, deltaDB: Double = 0, imd: MeasurementCore.TwoToneResult? = nil,
        dfd: MeasurementCore.TwoToneResult? = nil
    ) throws -> SpeakerMeasurementLabSession {
        var updated = try SpeakerMeasurementLabSessionOrchestrator().appending(
            capture(step, repeatIndex: repeatIndex, thdDB: thdDB, deltaDB: deltaDB, imd: imd, dfd: dfd), to: session,
            for: SpeakerMeasurementLabSessionStep(labProtocol: step, repeatIndex: repeatIndex))
        if let stop = SpeakerMeasurementLabLevelSeriesEvaluator().stop(afterCaptureOf: step.id, in: updated) {
            updated.levelSeriesStops = (updated.levelSeriesStops ?? []) + [stop]
            try updated.validateStructure()
        }
        return updated
    }

    /// A qualified on-axis capture (the level-dependence test shape) whose transfer is `deltaDB` lower than the lowest
    /// step everywhere, with a flat THD curve of `thdDB` (nil: the distortion analysis failed).
    func capture(
        _ step: SpeakerMeasurementLabProtocol, repeatIndex: Int, thdDB: Double?, deltaDB: Double = 0,
        imd: MeasurementCore.TwoToneResult? = nil, dfd: MeasurementCore.TwoToneResult? = nil
    ) -> SpeakerMeasurementLabCapture {
        let grid = (0..<64).map { 100 * pow(100.0, Double($0) / 63.0) }
        let level = step.excitationLevelDBFS ?? -30
        let thdGrid = (0..<40).map { 30 * pow(10_000 / 30.0, Double($0) / 39.0) }
        return SpeakerMeasurementLabCapture(
            protocolID: step.id, repeatIndex: repeatIndex,
            capturedAt: Date(timeIntervalSince1970: 1_796_000_100 + Double(repeatIndex)),
            playbackSystemID: playbackSystemID, routingSignature: "e11-s12-route", microphone: microphone,
            excitationLevelDBFS: level, sampleRate: 48_000, source: source,
            impulseResponse: [0, 0.1, 1, 0.2, 0],
            transferFunction: RoomCorrectionFrequencyResponse(
                frequenciesHz: grid,
                magnitudeDB: grid.map { 2 * exp(-0.5 * pow(log2($0 / 1_200) / 1.1, 2)) + deltaDB + Double(repeatIndex - 1) * 0.01 },
                phaseRadians: grid.map { 0.02 * log2($0 / 1_000) + Double(repeatIndex - 1) * 0.003 }),
            quality: RoomCorrectionMeasurementQuality(
                clipped: false, playbackPeakDBFS: level + 1, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
                estimatedSNRDB: 55, sweepComplete: true, directArrivalSeconds: 0.003 + Double(repeatIndex) * 0.00002,
                usableLowHz: 100, usableHighHz: 10_000, warnings: []),
            levelDistortion: thdDB.map {
                SpeakerMeasurementLabLevelDistortion(
                    thdFrequencyHz: thdGrid, thdDB: Array(repeating: $0, count: thdGrid.count),
                    multitoneFrequencyHz: repeatIndex == 0 ? [100, 1_000, 10_000] : nil,
                    multitoneDistortionAndNoiseDB: repeatIndex == 0 ? [$0 - 5, $0 - 5, $0 - 5] : nil,
                    multitoneTotalDistortionAndNoisePercent: repeatIndex == 0 ? 100 * pow(10, ($0 - 5) / 20) : nil,
                    imd: repeatIndex == 0 ? imd : nil, dfd: repeatIndex == 0 ? dfd : nil)
            })
    }
}
