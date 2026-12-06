import XCTest
@testable import NotchSixty

/// E31 S1: the Signal path model follows the published spec's stage order, takes its latency from the core's description,
/// and its headroom prefix at the last row equals `HeadroomModel` on the full chain, at the eight standard rates.
final class SignalPathModelTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, mask: UInt64 = 0, capacity: UInt32 = 0,
                       params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: 0, laneMask: mask, capacityFrames: capacity, params: params)
    }

    /// A bounded chain: gain, two PEQ sections, a lane-0 delay and the hard limit.
    private func gainChain(_ rate: Double) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [
            stage(N60_STAGE_SANITISE, id: 1),
            stage(N60_STAGE_GAIN, id: 2, params: [0.5]),
            stage(N60_STAGE_PEQ, id: 3, params: [0, 1_000, 6, 1, 1, 120, -4, 0.8]),
            stage(N60_STAGE_DELAY, id: 4, laneA: 0, capacity: 1_024, params: [10]),
            stage(N60_STAGE_PROTECTION, id: 5, params: UnifiedGraphOutputProtection.hardLimitParameters),
            stage(N60_STAGE_FINAL_METER, id: 6),
        ], denoiserPark: nil)
    }

    /// A latency chain: a program FIR with group delay 63 and a two-band room FIR at D = 4 with group delay 100.
    private func firChain(_ rate: Double) -> UnifiedGraphSpec {
        var fir = [Float](repeating: 0, count: 64)
        fir[63] = 1
        var twoBand: [Float] = [4, 101, 8]
        twoBand += (0..<101).map { $0 == 100 ? 1 : 0 }
        twoBand += [Float](repeating: 0, count: 8)
        return UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [
            stage(N60_STAGE_FIR, id: 1, laneA: 0, mask: 3, capacity: 63, params: fir),
            stage(N60_STAGE_ROOM_FIR_TWO_BAND, id: 2, laneA: 0, mask: 3, capacity: 100, params: twoBand),
            stage(N60_STAGE_DELAY, id: 3, laneA: 1, capacity: 1_024, params: [7]),
        ], denoiserPark: nil)
    }

    func testRowsFollowTheSpecOrderAndTheCoreLatencyAtEveryRate() throws {
        for rate in rates {
            for spec in [gainChain(rate), firChain(rate)] {
                let latency = try UnifiedGraphLatency.describe(spec)
                for lane in 0..<2 {
                    let model = try SignalPathModel.build(spec: spec, lane: lane, outputFormat: nil)
                    XCTAssertEqual(model.rows.count, spec.stages.count + 1)
                    XCTAssertEqual(model.rows.dropLast().map(\.source), spec.stages.indices.map { .stage($0) }, "order at \(rate)")
                    XCTAssertEqual(model.rows.dropLast().map(\.stageId), spec.stages.map(\.stageId))
                    XCTAssertEqual(model.rows.dropLast().map(\.kind), spec.stages.map(\.kind))
                    XCTAssertEqual(model.rows.last?.source, .output)
                    for (i, row) in model.rows.dropLast().enumerated() {
                        XCTAssertEqual(row.cumulativeLatencyFrames, latency.pathFrames[i][lane])
                        XCTAssertEqual(row.latencyFrames, row.onLane ? latency.stages[i].frames : 0)
                        XCTAssertEqual(row.latencyMs, Double(row.latencyFrames) * 1_000 / rate, accuracy: 1e-9)
                        XCTAssertEqual(row.rateHz, rate)
                    }
                    XCTAssertEqual(model.laneLatencyFrames, latency.laneFrames[lane])
                    XCTAssertEqual(model.rows.last?.cumulativeLatencyFrames, latency.laneFrames[lane])
                    XCTAssertEqual(model.graphLatencyFrames, latency.maxFrames)
                }
            }
        }
    }

    func testFirChainLatencyAndBandRate() throws {
        for rate in rates {
            let lane0 = try SignalPathModel.build(spec: firChain(rate), lane: 0, outputFormat: nil)
            XCTAssertEqual(lane0.rows[0].latencyFrames, 256 + 63)
            XCTAssertNil(lane0.rows[0].bandRateHz)
            XCTAssertEqual(lane0.rows[1].latencyFrames, 72 * 3 + 256 * 4 + 100)
            XCTAssertEqual(lane0.rows[1].bandRateHz, rate / 4)
            XCTAssertFalse(lane0.rows[2].onLane, "the delay writes lane 1 only")
            XCTAssertEqual(lane0.laneLatencyFrames, 319 + 1_340)
            let lane1 = try SignalPathModel.build(spec: firChain(rate), lane: 1, outputFormat: nil)
            XCTAssertEqual(lane1.laneLatencyFrames, 319 + 1_340 + 7)
            XCTAssertEqual(lane1.graphLatencyFrames, 319 + 1_340 + 7)
        }
    }

    func testHeadroomPrefixAtTheLastRowEqualsTheFullChainAtEveryRate() throws {
        for rate in rates {
            let spec = gainChain(rate)
            for lane in 0..<2 {
                let full = HeadroomModel(spec: spec, laneCount: 2, strict: false, trimsDB: [:]).analyse()[lane]
                XCTAssertTrue(full.isComplete)
                let model = try SignalPathModel.build(spec: spec, lane: lane, outputFormat: nil)
                XCTAssertEqual(model.ceilingDB, full.ceilingDB)
                let lastStage = try XCTUnwrap(model.rows[model.rows.count - 2].cumulativeHeadroomDB)
                XCTAssertEqual(lastStage, full.ceilingDB - full.peakGainDB, accuracy: 1e-9, "lane \(lane) at \(rate)")
                XCTAssertEqual(try XCTUnwrap(model.rows.last?.cumulativeHeadroomDB), full.ceilingDB - full.peakGainDB, accuracy: 1e-9)
                // The gain stage alone is -6.02 dB; the PEQ alone peaks near +6 dB.
                XCTAssertEqual(try XCTUnwrap(model.rows[1].designGainDB), 20 * log10(0.5), accuracy: 0.01)
                XCTAssertEqual(try XCTUnwrap(model.rows[2].designGainDB), 6, accuracy: 0.3)
                // Headroom only falls as gain is added: after the input gain it is above the full-chain figure.
                XCTAssertGreaterThan(try XCTUnwrap(model.rows[1].cumulativeHeadroomDB), lastStage)
            }
        }
    }

    func testBitDepthAndOutputRow() throws {
        let format = OutputStreamFormat(firstChannel: 0, channelCount: 2, bitsPerChannel: 24, isSignedInteger: true, isFloat: false,
                                        sampleRate: 96_000)
        let model = try SignalPathModel.build(spec: gainChain(96_000), lane: 0, outputFormat: format)
        XCTAssertEqual(model.rows[1].bitDepth, "32-bit float")
        XCTAssertEqual(model.rows[2].bitDepth, "64-bit internal")
        XCTAssertEqual(model.rows[2].name, "Parametric EQ")
        let output = try XCTUnwrap(model.rows.last)
        XCTAssertEqual(output.name, "Output")
        XCTAssertEqual(output.bitDepth, "24-bit integer")
        XCTAssertEqual(output.rateHz, 96_000)
        XCTAssertEqual(SignalPathModel.bitDepth(of: stage(N60_STAGE_DITHER, id: 9, mask: 3, params: [16])), "Dither to 16-bit")
        XCTAssertThrowsError(try SignalPathModel.build(spec: gainChain(96_000), lane: 2, outputFormat: format))
    }

    /// The production configuration's published spec (bass management on): rows follow it exactly and the last row's
    /// headroom is the full-chain figure.
    func testProductionSpecOrderAndHeadroom() async throws {
        for rate in rates {
            var config = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
            config.bassManagement = UnifiedGraphBassManagement(subwoofers: [UnifiedGraphSubwoofer()])
            let spec = try config.makeSpec()
            XCTAssertFalse(spec.stages.isEmpty)
            let lanes = Int(spec.outputChannels)
            let headroom = HeadroomModel(spec: spec, laneCount: lanes, strict: false, trimsDB: [:]).analyse()
            for lane in 0..<lanes {
                let model = try await SignalPathModel.buildOffMain(spec: spec, lane: lane, outputFormat: nil)
                XCTAssertEqual(model.rows.dropLast().map(\.stageId), spec.stages.map(\.stageId), "lane \(lane) at \(rate)")
                XCTAssertFalse(model.rows.contains { $0.name.hasPrefix("Stage ") }, "every kind has a name")
                let full = headroom[lane]
                if full.isComplete {
                    XCTAssertEqual(try XCTUnwrap(model.rows.last?.cumulativeHeadroomDB), full.ceilingDB - full.peakGainDB, accuracy: 1e-9)
                } else {
                    XCTAssertNil(model.rows.last?.cumulativeHeadroomDB)
                }
            }
        }
    }
}
