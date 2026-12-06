import XCTest
@testable import NotchSixty

/// E31 S1 (design note 5, parts a to c): a neutral graph is bit-exact; a 0.01 dB gain, one PEQ band, dither on a 16-bit
/// format and a satellite resampler each fail with their reason.
final class BitExactEvaluatorTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let int24 = OutputStreamFormat(firstChannel: 0, channelCount: 2, bitsPerChannel: 24, isSignedInteger: true, isFloat: false)
    private let int16 = OutputStreamFormat(firstChannel: 0, channelCount: 2, bitsPerChannel: 16, isSignedInteger: true, isFloat: false)
    /// 10^(0.01 / 20): a 0.01 dB gain.
    private let hundredthDB: Float = 1.0011520

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, mask: UInt64 = 0, capacity: UInt32 = 0,
                       params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: 0, laneMask: mask, capacityFrames: capacity, params: params)
    }

    private func neutral(_ rate: Double, gain: Float = 1, peq: [Float] = [0, 1_000, 0, 1]) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [
            stage(N60_STAGE_SANITISE, id: 1),
            stage(N60_STAGE_METER_IN, id: 2),
            stage(N60_STAGE_GAIN, id: 3, params: [gain]),
            stage(N60_STAGE_PEQ, id: 4, params: peq),
            stage(N60_STAGE_DELAY, id: 5, laneA: 0, capacity: 1_024, params: [5]),
            stage(N60_STAGE_PROTECTION, id: 6, params: [1, 0, 1, 100, 0, 0, 1]),
            stage(N60_STAGE_FINAL_SANITISE, id: 7),
            stage(N60_STAGE_FINAL_METER, id: 8),
        ], denoiserPark: nil)
    }

    func testNeutralGraphIsBitExactAtEveryRate() {
        for rate in rates {
            let verdict = BitExactEvaluator.evaluate(spec: neutral(rate), outputFormat: int24, satelliteResampling: false)
            XCTAssertTrue(verdict.isBitExact, "\(rate): \(verdict.reasons.map(\.text))")
        }
        let float32 = OutputStreamFormat(firstChannel: 0, channelCount: 2, bitsPerChannel: 32, isSignedInteger: false, isFloat: true)
        XCTAssertTrue(BitExactEvaluator.evaluate(spec: neutral(48_000), outputFormat: float32, satelliteResampling: false).isBitExact)
    }

    func testHundredthOfADecibelFails() {
        let verdict = BitExactEvaluator.evaluate(spec: neutral(48_000, gain: hundredthDB), outputFormat: int24, satelliteResampling: false)
        XCTAssertEqual(verdict.reasons, [.stageNotNeutral(stageId: 3, name: "Input gain")])
        XCTAssertEqual(verdict.reasons.first?.text, "Input gain changes the signal")
    }

    /// Part (b) alone: the offline render sees the 0.01 dB gain even without the rule table, and passes the neutral chain.
    func testRenderCatchesHundredthOfADecibelAtEveryRate() {
        for rate in rates {
            XCTAssertEqual(BitExactEvaluator.renderReasons(spec: neutral(rate)), [], "\(rate)")
            let reasons = BitExactEvaluator.renderReasons(spec: neutral(rate, gain: hundredthDB))
            guard case .renderDiffers(let lane, _) = reasons.first else { return XCTFail("\(rate): \(reasons)") }
            XCTAssertEqual(lane, 0)
        }
    }

    func testOnePeqBandFails() {
        let verdict = BitExactEvaluator.evaluate(spec: neutral(96_000, peq: [0, 1_000, 3, 1]), outputFormat: int24, satelliteResampling: false)
        XCTAssertEqual(verdict.reasons, [.stageNotNeutral(stageId: 4, name: "Parametric EQ")])
        XCTAssertEqual(verdict.reasons.first?.text, "Parametric EQ changes the signal")
        XCTAssertFalse(BitExactEvaluator.renderReasons(spec: neutral(96_000, peq: [0, 1_000, 3, 1])).isEmpty, "the render agrees")
    }

    func testDitherOnSixteenBitFails() {
        var spec = neutral(44_100)
        spec.stages.insert(stage(N60_STAGE_DITHER, id: 9, laneA: 0, mask: 3, params: [16]), at: 7)
        let verdict = BitExactEvaluator.evaluate(spec: spec, outputFormat: int16, satelliteResampling: false)
        XCTAssertTrue(verdict.reasons.contains(.ditherStage), "\(verdict.reasons)")
        XCTAssertTrue(verdict.reasons.contains(.outputFormat("16-bit integer")))
        XCTAssertEqual(verdict.reasons, [.ditherStage, .outputFormat("16-bit integer")], "each reason once")
        XCTAssertEqual(BitExactReason.ditherStage.text, "Dither is on")
        XCTAssertEqual(BitExactReason.outputFormat("16-bit integer").text, "The output format is 16-bit integer")
        // A 16-bit device without the stage still fails on the word length alone.
        XCTAssertEqual(BitExactEvaluator.evaluate(spec: neutral(44_100), outputFormat: int16, satelliteResampling: false).reasons,
                       [.outputFormat("16-bit integer")])
    }

    func testSatelliteResamplerFails() {
        let verdict = BitExactEvaluator.evaluate(spec: neutral(48_000), outputFormat: int24, satelliteResampling: true)
        XCTAssertEqual(verdict.reasons, [.satelliteResampling])
        XCTAssertEqual(verdict.reasons.first?.text, "A satellite output is resampled to follow the clock")
    }

    func testUnknownFormatAndUnlistedKindsAreNotBitExact() {
        XCTAssertEqual(BitExactEvaluator.evaluate(spec: neutral(48_000), outputFormat: nil, satelliteResampling: false).reasons,
                       [.outputFormat("unknown")])
        XCTAssertFalse(BitExactEvaluator.isNeutral(stage(N60_STAGE_COMPRESSOR, id: 1, mask: 3)))
        XCTAssertFalse(BitExactEvaluator.isNeutral(stage(N60_STAGE_PROTECTION, id: 1, params: [1, 0, 1, 100, 0, 1, 4])), "true-peak guard")
        XCTAssertFalse(BitExactEvaluator.isNeutral(stage(N60_STAGE_FRAC_DELAY, id: 1, mask: 3, params: [3, 0.5])))
        XCTAssertTrue(BitExactEvaluator.isNeutral(stage(N60_STAGE_FRAC_DELAY, id: 1, mask: 3, params: [3, 0])))
        XCTAssertTrue(BitExactEvaluator.isNeutral(stage(N60_STAGE_EXTERNAL, id: 1, mask: 3, params: [0])))
        XCTAssertFalse(BitExactEvaluator.isNeutral(stage(N60_STAGE_EXTERNAL, id: 1, mask: 3, params: [1])))
        XCTAssertFalse(BitExactEvaluator.isNeutral(stage(N60_STAGE_MUTE, id: 1, params: [1])))
    }

    func testRunsOffMain() async {
        let verdict = await BitExactEvaluator.evaluateOffMain(spec: neutral(192_000), outputFormat: int24, satelliteResampling: false)
        XCTAssertTrue(verdict.isBitExact)
    }

    func testNoiseIsSeededAndBelowMinusOneDBFS() {
        XCTAssertEqual(BitExactEvaluator.noise(lanes: 2, frames: 64), BitExactEvaluator.noise(lanes: 2, frames: 64))
        let peak = BitExactEvaluator.noise(lanes: 2, frames: 20_000).flatMap { $0 }.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(Double(peak), pow(10, -1.0 / 20))
        XCTAssertGreaterThan(Double(peak), 0.85)
    }
}
