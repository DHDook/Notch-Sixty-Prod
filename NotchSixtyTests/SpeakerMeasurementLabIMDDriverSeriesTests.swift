import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 I15 S36 (`e38.imd`): the per-driver series. A routed way's step is rendered through its crossover, EQ, delay and
/// limiter with two-tone pairs the core places inside the way's pass band (G138: a high-pass way cannot hold an SMPTE
/// pair, so it reports DFD only). Tones, bins and percentages are the core's (`n60_measure_twotone_*`).
@MainActor
final class SpeakerMeasurementLabIMDDriverSeriesTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let level = -30.0

    /// A bi-amp Linkwitz-Riley 4th-order pair at 2 kHz (woofer way 0, tweeter way 1 of the first speaker).
    private func routing() throws -> SpeakerRoutingConfiguration {
        let buses: [SpeakerOutputBus] = [.leftLow, .rightLow, .leftHigh, .rightHigh]
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.physicalOutputMode = .biAmp
        bass.topology = .linkwitzRiley24
        bass.upperTopology = .linkwitzRiley24
        bass.frequencyHz = 2_000
        let outputs = MultiOutputRoutingConfiguration(
            enabled: true,
            routes: buses.enumerated().map { index, bus in
                SpeakerOutputRoute(
                    name: bus.displayName, bus: bus,
                    destination: PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: UInt32(index)))
            })
        let drivers = SpeakerDriverProcessingConfiguration(
            buses: buses.map {
                SpeakerDriverBusProcessingConfiguration(bus: $0, enabled: true, limiterEnabled: true, limiterThresholdDBFS: -6)
            })
        return try XCTUnwrap(
            SpeakerRoutingMigration.migrate(routing: outputs, bassManagement: bass, driverProcessing: drivers).routing)
    }

    private func environment(rate: Double) -> SpeakerMeasurementLabRoutedWayEnvironment {
        let device = AudioOutputDevice(
            deviceID: 77, uid: "dev", name: "dev", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 8)
        return SpeakerMeasurementLabRoutedWayEnvironment(availableOutputs: [device], sampleRate: rate, selectedOutputUID: "dev")
    }

    private func settings(rate: Double) -> RoomCorrectionSweepSettings {
        RoomCorrectionSweepSettings(sampleRate: rate, durationSeconds: 1, levelDBFS: level, leadInSeconds: 0.05, tailSeconds: 0.1)
    }

    private func prepared(_ wayIndex: Int, rate: Double, repeatIndex: Int = 0) throws -> (
        acquisition: SpeakerMeasurementLabRoutedWayAcquisition, series: SpeakerMeasurementLabLevelSeriesExcitation
    ) {
        let routing = try routing()
        let way = routing.speakers[0].ways[wayIndex]
        return try SpeakerMeasurementLabRoutedWayAcquisitionPlanner().prepareSeries(
            wayID: way.id, routing: routing, environment: environment(rate: rate), sweep: settings(rate: rate),
            repeatIndex: repeatIndex, includeTwoTone: true)
    }

    private func tones(_ kind: MeasurementCore.TwoToneKind, rate: Double, band: ClosedRange<Double>) -> n60_measure_twotone_plan {
        var p = MeasurementCore.twoToneParams(kind: kind, sampleRate: rate, peakDBFS: level, band: band)
        var plan = n60_measure_twotone_plan()
        XCTAssertEqual(n60_measure_twotone_tones(&p, &plan), N60_MEASURE_OK)
        return plan
    }

    func testTweeterGetsDFDOnlyAtHighTonesAndWooferBothInsideItsBandAtEveryRate() throws {
        for rate in Self.rates {
            let tweeter = try prepared(1, rate: rate)
            let tweeterBand = tweeter.acquisition.binding.passband
            XCTAssertTrue(tweeter.series.smpteNotMeasurable, "\(rate)")
            XCTAssertNil(tweeter.series.imdStartFrame)
            XCTAssertNotNil(tweeter.series.dfdStartFrame, "\(rate)")
            XCTAssertFalse(MeasurementCore.twoToneFits(kind: .smpte, sampleRate: rate, band: tweeterBand))
            let dfd = tones(.dfd, rate: rate, band: tweeterBand)
            XCTAssertGreaterThanOrEqual(dfd.f1_hz, 4_000, "tweeter DFD tones at \(rate)")
            XCTAssertLessThanOrEqual(dfd.f2_hz, tweeterBand.upperBound + 1)

            let woofer = try prepared(0, rate: rate)
            let band = woofer.acquisition.binding.passband
            XCTAssertFalse(woofer.series.smpteNotMeasurable)
            XCTAssertNotNil(woofer.series.imdStartFrame)
            XCTAssertNotNil(woofer.series.dfdStartFrame)
            for kind in [MeasurementCore.TwoToneKind.smpte, .dfd] {
                let plan = tones(kind, rate: rate, band: band)
                XCTAssertGreaterThanOrEqual(plan.f1_hz, band.lowerBound - 1, "\(kind) \(rate)")
                XCTAssertLessThanOrEqual(plan.f2_hz, band.upperBound + 1, "\(kind) \(rate)")
            }
        }
    }

    func testSeriesSourceIsRenderedThroughTheWayAndKeepsTheStepPeakAtEveryRate() throws {
        for rate in Self.rates {
            for index in [0, 1] {
                let (acquisition, series) = try prepared(index, rate: rate)
                let peak = Float(pow(10, level / 20))
                XCTAssertLessThanOrEqual(series.outputSamples.map { abs($0) }.max() ?? 1, peak * 1.001, "\(rate)")
                XCTAssertEqual(acquisition.excitation.sourceFrameCount, series.outputSamples.count)
                XCTAssertGreaterThan(acquisition.excitation.renderedSamples.count, series.outputSamples.count)
                XCTAssertTrue(acquisition.provenance.validates(wayID: acquisition.binding.wayID))
                // The sweep analysis window ends before the first two-tone frame, so it never reads the pairs.
                let sweepEnd = acquisition.analysisProgram.captureFrameCount
                XCTAssertEqual(series.sweepCaptureFrameCount, sweepEnd)
                let firstStart = [series.imdStartFrame, series.dfdStartFrame].compactMap { $0 }.min() ?? Int.max
                XCTAssertLessThan(sweepEnd, firstStart)
                // Later repeats play the sweep alone.
                let later = try prepared(index, rate: rate, repeatIndex: 1)
                XCTAssertNil(later.series.dfdStartFrame)
                XCTAssertEqual(later.series.outputSamples, later.acquisition.sweepProgram.sweepSamples)
            }
        }
    }

    func testTweeterRenderHoldsNoSixtyHertzEnergyAtEveryRate() throws {
        for rate in [48_000.0, 384_000] {
            let (acquisition, series) = try prepared(1, rate: rate)
            let rendered = acquisition.excitation.renderedSamples
            let pairStart = try XCTUnwrap(series.dfdStartFrame) - acquisition.sweepProgram.leadInFrames
            let period = Int(n60_measure_multitone_period(rate))
            let segment = Array(rendered[pairStart..<(pairStart + 2 * period)])
            let band = acquisition.binding.passband
            let plan = tones(.dfd, rate: rate, band: band)
            let tone = Self.level(of: segment, at: plan.f2_hz, rate: rate)
            let low = Self.level(of: segment, at: 60, rate: rate)
            XCTAssertGreaterThan(tone, -60, "tone present at \(rate)")
            XCTAssertLessThan(low - tone, -80, "60 Hz re the tones at \(rate)")
        }
    }

    func testPolynomialDriverGivesDFDAndNoSMPTEThroughTheSeriesAnalysis() throws {
        let a2 = 0.05
        let a3 = 0.2
        for rate in [48_000.0, 384_000] {
            let (acquisition, series) = try prepared(1, rate: rate)
            var capture = [Float](repeating: 0, count: acquisition.sweepProgram.leadInFrames)
            for sample in acquisition.excitation.renderedSamples {
                let v = Double(sample)
                capture.append(Float(v + a2 * v * v + a3 * v * v * v))
            }
            capture.append(contentsOf: [Float](repeating: 0, count: acquisition.sweepProgram.tailFrames))
            let result = try series.analyze(rawCapture: capture, program: acquisition.analysisProgram)
            XCTAssertNil(result.imd, "\(rate)")
            XCTAssertEqual(result.smpteNotMeasurable, true)
            XCTAssertNil(result.multitoneFrequencyHz)
            let dfd = try XCTUnwrap(result.dfd, "\(rate)")
            XCTAssertGreaterThan(dfd.d3Percent, 0.001, "third-order products show at \(rate)")
            XCTAssertLessThan(dfd.totalPercent, 30)
            XCTAssertFalse(result.thdFrequencyHz.isEmpty)
            let woofer = try prepared(0, rate: rate)
            var wooferCapture = [Float](repeating: 0, count: woofer.acquisition.sweepProgram.leadInFrames)
            for sample in woofer.acquisition.excitation.renderedSamples {
                let v = Double(sample)
                wooferCapture.append(Float(v + a2 * v * v + a3 * v * v * v))
            }
            wooferCapture.append(contentsOf: [Float](repeating: 0, count: woofer.acquisition.sweepProgram.tailFrames))
            let wooferResult = try woofer.series.analyze(rawCapture: wooferCapture, program: woofer.acquisition.analysisProgram)
            XCTAssertNotNil(wooferResult.imd, "\(rate)")
            XCTAssertNotNil(wooferResult.dfd, "\(rate)")
            XCTAssertNil(wooferResult.smpteNotMeasurable)
        }
    }

    /// Graduation end-to-end: with the shipped default the Lab offers the driver series, the draft builds it, the
    /// planner renders it through the way, and the analysis of a distorting driver fills IMD or DFD for the card.
    func testGraduatedFlagDrivesTheProductionDriverSeriesEndToEnd() throws {
        try requireGraduated(.imd)
        XCTAssertTrue(FeatureFlags().isEnabled(.imd))
        var draft = SpeakerMeasurementLabProtocolDraft()
        draft.applyModeDefaults(.driverNearField)
        draft.routedWayID = UUID()
        draft.measuresDistortionVsLevel = true
        XCTAssertFalse(try draft.makeProtocols().isEmpty)
        try testPolynomialDriverGivesDFDAndNoSMPTEThroughTheSeriesAnalysis()
    }

    func testDriverDraftBuildsTheProtectedLevelsOnlyAndStopsOnTHD() throws {
        var draft = SpeakerMeasurementLabProtocolDraft()
        draft.applyModeDefaults(.driverNearField)
        draft.routedWayID = UUID()
        draft.measuresDistortionVsLevel = true
        let series = try draft.makeProtocols()
        XCTAssertEqual(series.compactMap(\.excitationLevelDBFS), [-30, -24])
        XCTAssertEqual(Set(series.compactMap(\.levelSeriesID)).count, 1)
        XCTAssertTrue(series.allSatisfy { $0.request.mode == .driverNearField && $0.captureSource != nil })
        // Above the protected render's -24 dBFS input ceiling nothing is planned or valid.
        var hot = series[1]
        hot.excitationLevelDBFS = -18
        XCTAssertThrowsError(try hot.validateForAcquisition())
        // An ordinary driver draft is unchanged.
        draft.measuresDistortionVsLevel = false
        XCTAssertNil(try draft.makeProtocols().first?.levelSeriesID)
    }

    func testCardSaysSMPTENotMeasurableAndNeverOffersADriverCeiling() throws {
        let step = SpeakerMeasurementLabLevelSeriesStepResult(
            protocolID: UUID(), levelDBFS: -30, captureCount: 3, repeatCount: 3, assessment: nil,
            thdFrequencyHz: [], thdPercent: [],
            dfd: MeasurementCore.TwoToneResult(
                d2Percent: 0.1, d3Percent: 0.2, totalPercent: 0.22, totalDB: -53, totalIsUpperBound: false,
                upperProductUnmeasured: false),
            smpteNotMeasurable: true, closed: false)
        XCTAssertEqual(SpeakerLabLevelSeriesText.twoTonePercent(nil, notMeasurable: true), "not measurable")
        let report = SpeakerMeasurementLabLevelSeriesReport(
            seriesID: UUID(), source: .speaker(.frontLeft), steps: [step], stop: nil, verdict: nil, finished: true,
            perDriver: true)
        XCTAssertNil(SpeakerMeasurementLabLevelSeriesProtection.offer(for: report, dynamics: DynamicsConfiguration(), lanes: []))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ScrollView { SpeakerLabLevelSeriesReportView(report: report, offer: nil, accept: { _ in }).padding(28) },
                size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width)
        }
    }

    func testOldStoredResultsDecodeWithoutTheNotMeasurableMark() throws {
        let json = #"{"thdFrequencyHz":[100],"thdDB":[-60]}"#
        let decoded = try JSONDecoder().decode(SpeakerMeasurementLabLevelDistortion.self, from: Data(json.utf8))
        XCTAssertNil(decoded.smpteNotMeasurable)
    }

    /// dB of the single-bin DFT magnitude (Hann window) of `x` at `hz`, relative to a unit sine's.
    private static func level(of x: [Float], at hz: Double, rate: Double) -> Double {
        var re = 0.0
        var im = 0.0
        var window = 0.0
        let n = Double(x.count)
        for (k, s) in x.enumerated() {
            let w = 0.5 - 0.5 * cos(2 * .pi * Double(k) / n)
            let phase = 2 * .pi * hz * Double(k) / rate
            re += w * Double(s) * cos(phase)
            im -= w * Double(s) * sin(phase)
            window += w
        }
        return 20 * log10(max(2 * (re * re + im * im).squareRoot() / window, 1e-12))
    }
}
