import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 I15 S35 (`e38.imd`): the series adds an SMPTE and a DFD period set after the multitone, analysed by the core
/// (`n60_measure_twotone_*`, measure v29). A polynomial speaker gives the closed-form percentages; flag off leaves the
/// excitation as S12 built it; IMD is reported and never a stop; the two-tone periods keep the step's peak, so the
/// protection refusal (which looks at the step level before anything plays) covers them.
@MainActor
final class SpeakerMeasurementLabIMDSeriesTests: XCTestCase {
    private typealias Series = SpeakerMeasurementLabLevelSeriesTests

    func testFlagIsRegisteredAndOffByDefault() {
        XCTAssertTrue(FeatureFlag.all.contains(.imd))
        XCTAssertEqual(FeatureFlag.imd.id, "e38.imd")
        XCTAssertEqual(FeatureFlag.imd.epic, "E38")
        XCTAssertFalse(FeatureFlag.imd.graduated)
    }

    func testFlagOffExcitationIsTheMultitoneOnlyOne() throws {
        for rate in [48_000.0, 384_000] {
            let program = try sweepProgram(rate: rate, level: -12)
            let off = try SpeakerMeasurementLabLevelSeriesExcitation.make(program: program, repeatIndex: 0)
            let explicitOff = try SpeakerMeasurementLabLevelSeriesExcitation.make(
                program: program, repeatIndex: 0, includeTwoTone: false)
            XCTAssertEqual(off, explicitOff)
            XCTAssertNil(off.imdStartFrame)
            XCTAssertNil(off.dfdStartFrame)
            let period = Int(n60_measure_multitone_period(rate))
            XCTAssertEqual(
                off.outputSamples.count,
                program.sweepSamples.count + program.tailFrames
                    + SpeakerMeasurementLabLevelSeriesPolicy.multitonePlayedPeriods * period)
            // Later repeats play no multitone and no two-tone, even with the flag on.
            let later = try SpeakerMeasurementLabLevelSeriesExcitation.make(
                program: program, repeatIndex: 1, includeTwoTone: true)
            XCTAssertNil(later.imdStartFrame)
            XCTAssertEqual(later.outputSamples.count, program.sweepSamples.count)
        }
    }

    func testTwoTonePeriodsKeepTheStepPeakAtEveryRate() throws {
        for rate in Series.rates {
            let level = -6.0
            let program = try sweepProgram(rate: rate, level: level)
            let base = try SpeakerMeasurementLabLevelSeriesExcitation.make(program: program, repeatIndex: 0)
            let on = try SpeakerMeasurementLabLevelSeriesExcitation.make(
                program: program, repeatIndex: 0, includeTwoTone: true)
            let period = Int(n60_measure_multitone_period(rate))
            let played = SpeakerMeasurementLabLevelSeriesPolicy.twoTonePlayedPeriods
            XCTAssertEqual(on.outputSamples.count, base.outputSamples.count + 2 * played * period, "\(rate)")
            XCTAssertEqual(Array(on.outputSamples.prefix(base.outputSamples.count)), base.outputSamples)
            let peak = on.outputSamples.map { abs($0) }.max() ?? 1
            XCTAssertLessThanOrEqual(peak, Float(pow(10, level / 20)) * 1.001, "cap at \(rate)")
            let tail = on.outputSamples.suffix(2 * played * period).map { abs($0) }.max() ?? 0
            XCTAssertEqual(tail, Float(pow(10, level / 20)), accuracy: 1e-3, "two-tone peak at \(rate)")
            XCTAssertEqual(on.imdStartFrame, program.leadInFrames + base.outputSamples.count + period)
            XCTAssertEqual(on.dfdStartFrame, on.imdStartFrame.map { $0 + played * period })
        }
    }

    func testPolynomialSpeakerGivesClosedFormPercentagesAt48And384() throws {
        // y = x + a2 x^2 + a3 x^3. SMPTE d2 ~ 2 a2 A1 (sidebands add), DFD d3 ~ 3/4 a3 A^2, d2 ~ a2 A / 2 (first order).
        let a2 = 0.05
        let a3 = 0.2
        for rate in [48_000.0, 384_000] {
            let level = -12.0
            let peak = pow(10, level / 20)
            let program = try sweepProgram(rate: rate, level: level)
            let excitation = try SpeakerMeasurementLabLevelSeriesExcitation.make(
                program: program, repeatIndex: 0, includeTwoTone: true)
            let clean = try excitation.analyze(rawCapture: capture(excitation, program, a2: 0, a3: 0), program: program)
            XCTAssertLessThan(try XCTUnwrap(clean.imd).totalPercent, 0.05, "linear IMD at \(rate)")
            XCTAssertLessThan(try XCTUnwrap(clean.dfd).totalPercent, 0.05, "linear DFD at \(rate)")

            let bent = try excitation.analyze(rawCapture: capture(excitation, program, a2: a2, a3: a3), program: program)
            let imd = try XCTUnwrap(bent.imd)
            let dfd = try XCTUnwrap(bent.dfd)
            XCTAssertFalse(dfd.upperProductUnmeasured, "\(rate)")
            let a1 = 0.8 * peak
            XCTAssertEqual(imd.d2Percent, 100 * 2 * a2 * a1, accuracy: 100 * 2 * a2 * a1 * 0.25, "SMPTE d2 at \(rate)")
            let tone = peak / 2
            XCTAssertEqual(dfd.d3Percent, 100 * 0.75 * a3 * tone * tone, accuracy: 100 * 0.75 * a3 * tone * tone * 0.25,
                           "DFD d3 at \(rate)")
            XCTAssertEqual(dfd.d2Percent, 100 * a2 * tone / 2, accuracy: 100 * a2 * tone / 2 * 0.25, "DFD d2 at \(rate)")
            XCTAssertGreaterThan(imd.totalPercent, imd.d2Percent * 0.99)
            XCTAssertTrue(bent.isFinite)
        }
    }

    func testOldStoredResultsDecodeWithNoIMD() throws {
        let json = #"{"thdFrequencyHz":[100,200],"thdDB":[-60,-61],"multitoneTotalDistortionAndNoisePercent":0.5}"#
        let decoded = try JSONDecoder().decode(SpeakerMeasurementLabLevelDistortion.self, from: Data(json.utf8))
        XCTAssertNil(decoded.imd)
        XCTAssertNil(decoded.dfd)
        XCTAssertTrue(decoded.isFinite)
        let round = try JSONDecoder().decode(
            SpeakerMeasurementLabLevelDistortion.self,
            from: JSONEncoder().encode(SpeakerMeasurementLabLevelDistortion(
                thdFrequencyHz: [1], thdDB: [-60], imd: twoTone(2.5), dfd: twoTone(0.4))))
        XCTAssertEqual(round.imd, twoTone(2.5))
        XCTAssertEqual(round.dfd, twoTone(0.4))
    }

    func testHighIMDIsReportedAndNeverStopsTheSeries() throws {
        let tests = Series()
        let series = try tests.makeSeries()
        var plainSession = tests.makeSession(series)
        for step in series {
            plainSession = try tests.appendStep(step, to: plainSession, thdDB: -60, deltaDB: -0.2)
        }
        var loud = tests.makeSession(series)
        for step in series {
            for repeatIndex in 0..<step.request.repeatCount {
                loud = try tests.append(
                    step, repeatIndex: repeatIndex, to: loud, thdDB: -60, deltaDB: -0.2,
                    imd: twoTone(40), dfd: twoTone(40))
            }
        }
        XCTAssertNil(loud.levelSeriesStops)
        let plain = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: plainSession).first)
        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: loud).first)
        XCTAssertEqual(report.cleanLevelDBFS, plain.cleanLevelDBFS)
        XCTAssertEqual(report.steps.compactMap { $0.imd?.totalPercent }, Array(repeating: 40, count: series.count))
        XCTAssertTrue(plain.steps.allSatisfy { $0.imd == nil && $0.dfd == nil })
    }

    func testAStepAboveTheCeilingPlaysNothingAndTwoToneAddsNoLevel() throws {
        let tests = Series()
        let series = try tests.makeSeries()
        let lanes = [AudioIOEngine.OutputProtectionLane(index: 0, label: "Left", isSub: false)]
        var dynamics = DynamicsConfiguration()
        dynamics.limiter.enabled = true
        dynamics.limiter.ceilingDB = -10
        // The refusal reads the step's level, and the two-tone periods peak at that same level, so refusing the step
        // refuses them with it; a step plays at its own peak and no more.
        XCTAssertEqual(tests.refused(series, dynamics, lanes), [-6])
        let program = try sweepProgram(rate: 48_000, level: -12)
        let excitation = try SpeakerMeasurementLabLevelSeriesExcitation.make(
            program: program, repeatIndex: 0, includeTwoTone: true)
        XCTAssertLessThanOrEqual(excitation.outputSamples.map { abs($0) }.max() ?? 1, Float(pow(10, -12.0 / 20)) * 1.001)
        XCTAssertThrowsError(try SpeakerMeasurementLabLevelSeriesExcitation.make(
            program: try sweepProgram(rate: 48_000, level: -5), repeatIndex: 0, includeTwoTone: true))
    }

    func testCardPlotsIMDAndDFDAndFitsAtBothReferenceSizes() throws {
        let tests = Series()
        let series = try tests.makeSeries()
        var shown = tests.makeSession(series)
        for (index, step) in series.prefix(3).enumerated() {
            for repeatIndex in 0..<step.request.repeatCount {
                shown = try tests.append(
                    step, repeatIndex: repeatIndex, to: shown, thdDB: -50, deltaDB: -0.3,
                    imd: twoTone(0.1 * Double(index + 1), upper: index == 0), dfd: twoTone(0.05, unmeasured: true))
            }
        }
        let report = try XCTUnwrap(SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: shown).first)
        XCTAssertEqual(SpeakerLabLevelSeriesText.twoTonePercent(report.steps[0].imd), "<= 0.10 %")
        XCTAssertEqual(SpeakerLabLevelSeriesText.twoTonePercent(report.steps[1].imd), "0.20 %")
        XCTAssertEqual(SpeakerLabLevelSeriesText.twoTonePercent(nil), "–")
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ScrollView { SpeakerLabLevelSeriesReportView(report: report, offer: nil, accept: { _ in }).padding(28) },
                size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width, "IMD card wider than \(size.width)")
        }
    }

    // MARK: Helpers

    private func twoTone(_ percent: Double, upper: Bool = false, unmeasured: Bool = false) -> MeasurementCore.TwoToneResult {
        MeasurementCore.TwoToneResult(
            d2Percent: percent / 2, d3Percent: percent / 2, totalPercent: percent,
            totalDB: 20 * log10(percent / 100), totalIsUpperBound: upper, upperProductUnmeasured: unmeasured)
    }

    private func sweepProgram(rate: Double, level: Double) throws -> RoomCorrectionSweepProgram {
        try RoomCorrectionSweepGenerator().makeProgram(settings: RoomCorrectionSweepSettings(
            sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: 20_000, durationSeconds: 2, levelDBFS: level,
            leadInSeconds: 0.1, tailSeconds: 0.5, fadeSeconds: 0.02))
    }

    private func capture(
        _ excitation: SpeakerMeasurementLabLevelSeriesExcitation, _ program: RoomCorrectionSweepProgram,
        a2: Double, a3: Double
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: program.leadInFrames)
        for x in excitation.outputSamples {
            let v = Double(x)
            samples.append(Float(v + a2 * v * v + a3 * v * v * v))
        }
        samples.append(contentsOf: [Float](repeating: 0, count: program.tailFrames))
        return samples
    }
}
