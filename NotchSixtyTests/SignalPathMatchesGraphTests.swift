import XCTest
@testable import NotchSixty

/// E31 S2: the page's rows and total equal what a built graph reports, at the eight rates, and the two verifier limits left
/// by S1 (G8, G9) are measured: a fractional protection look-ahead and a MIMO stage.
@MainActor
final class SignalPathMatchesGraphTests: XCTestCase {
    private typealias F = SignalPathFixtures

    /// The first frame (of `frames`) where lane 0 of `input` has a peak above 0.05, for an impulse of 0.5 at frame 0.
    private func measuredDelay(_ spec: UnifiedGraphSpec, frames: Int) throws -> Int? {
        let host = try UnifiedGraphHost(spec: spec)
        defer { host.release() }
        let lanes = Int(spec.inputChannels)
        let block = 512
        var seen = 0
        while seen < frames {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: lanes)
            if seen == 0 { for lane in 0..<lanes { input[lane][0] = 0.5 } }
            let out = try host.processOffline(input: input, frames: block)
            if let hit = out[0].firstIndex(where: { abs($0) > 0.05 }) { return seen + hit }
            seen += block
        }
        return nil
    }

    func testRowsAndTotalEqualTheBuiltGraphAndTheRackAtEveryRate() throws {
        for rate in F.rates {
            let spec = F.stereo(rate).insertingExternalRackStage(latencyFrames: 128)
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            for lane in 0..<2 {
                let model = try SignalPathModel.build(spec: host.appliedSpec, lane: lane, outputFormat: F.int24)
                XCTAssertEqual(model.rows.dropLast().map(\.stageId), spec.stages.map(\.stageId), "rows are the spec's stages at \(rate)")
                XCTAssertEqual(model.graphLatencyFrames, Int(host.latencyFrames), "the shown total is the core total at \(rate)")
                XCTAssertGreaterThanOrEqual(model.graphLatencyFrames, 128)
            }
        }
    }

    /// G8: 5 ms at 44.1 kHz is 220.5 frames; the core reports it rounded up and the measured impulse arrives there.
    func testFractionalProtectionLookAheadIsReportedAndMeasured() throws {
        for rate in F.rates {
            var params = UnifiedGraphOutputProtection.hardLimitParameters
            params[4] = 5
            let spec = UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [
                F.stage(N60_STAGE_PROTECTION, id: 1, params: params),
            ], denoiserPark: nil)
            let described = try UnifiedGraphLatency.describe(spec)
            let frames = described.stages[0].frames
            XCTAssertGreaterThanOrEqual(frames, Int((rate * 0.005).rounded(.up)), "look-ahead at \(rate)")
            let model = try SignalPathModel.build(spec: spec, lane: 0, outputFormat: F.int24)
            XCTAssertEqual(model.rows[0].latencyFrames, frames)
            let measured = try XCTUnwrap(try measuredDelay(spec, frames: 8_192), "impulse seen at \(rate)")
            XCTAssertEqual(measured, frames, "measured delay equals the described one at \(rate)")
        }
    }

    /// G9: an unarmed MIMO stage delays by exactly L = 10 D + tau frames on its lanes and runs at fs / D.
    func testMimoStageLatencyAndBandRateAreMeasured() throws {
        for rate in F.rates {
            let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
            let tau = 64
            let params: [Float] = [Float(low.decimation), 1, 2, Float(tau), 0, 0, 0, 0, 1, 1, 0, 0, 0, 0]
            let spec = UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [
                F.stage(N60_STAGE_MIMO, id: 1, laneA: 0, mask: 0b11, params: params),
            ], denoiserPark: nil)
            let expected = 10 * low.decimation + tau
            let model = try SignalPathModel.build(spec: spec, lane: 0, outputFormat: F.int24)
            XCTAssertEqual(model.rows[0].latencyFrames, expected, "L = 10 D + tau at \(rate)")
            XCTAssertEqual(try XCTUnwrap(model.rows[0].bandRateHz), rate / Double(low.decimation), accuracy: 1e-9)
            let measured = try XCTUnwrap(try measuredDelay(spec, frames: 8_192), "impulse seen at \(rate)")
            XCTAssertEqual(measured, expected, "measured delay at \(rate)")
        }
    }

    /// G7: `appliedSpec` carries the host's dither, so the bit-exact check sees it; `currentSpec` does not.
    func testBitExactSeesTheDitherTheHostAddsAtApplyTime() throws {
        let config = UnifiedGraphConfiguration(sampleRate: 48_000, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        let host = try UnifiedGraphHost(spec: try config.makeSpec())
        defer { host.release() }
        try host.setDither([OutputDitherGroup(bits: 16, laneMask: 0b11)])
        XCTAssertFalse(host.currentSpec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue })
        XCTAssertTrue(host.appliedSpec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue })
        let verdict = BitExactEvaluator.evaluate(spec: host.appliedSpec, outputFormat: F.int24, satelliteResampling: false)
        XCTAssertTrue(verdict.reasons.contains(.ditherStage))
        XCTAssertFalse(verdict.isBitExact)
    }
}
