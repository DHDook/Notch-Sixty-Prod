import XCTest
@testable import NotchSixty

/// E35 S2: the CROSSTALK stage (graph ABI v58) built from `CrosstalkCancellerDesign` and run through `UnifiedGraphHost`, at
/// the eight standard rates: parameter layout, latency, live strength, the headroom the assistant sees, and refusals.
final class CrosstalkCancellerDesignTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    private func spec(_ design: CrosstalkCancellerDesign, rate: Double) throws -> UnifiedGraphSpec {
        var lane = UnifiedGraphLane()
        lane.outputGain = 1
        var configuration = UnifiedGraphConfiguration(sampleRate: rate, lanes: [lane, lane])
        configuration.stereoStages.crosstalk = design.parameters
        return try configuration.makeSpec()
    }

    /// Renders `frames` frames (whole blocks) of `left` and `right`.
    private func render(_ host: UnifiedGraphHost, left: [Float], right: [Float]) throws -> [[Float]] {
        var out: [[Float]] = [[], []]
        var position = 0
        while position + block <= left.count {
            let result = try host.processOffline(
                input: [Array(left[position..<position + block]), Array(right[position..<position + block])], frames: block)
            out[0] += result[0]
            out[1] += result[1]
            position += block
        }
        return out
    }

    func testModelDesignLayoutLatencyAndHeadroomAtEveryRate() throws {
        for rate in Self.rates {
            let design = try CrosstalkCancellerDesign.model(sampleRate: rate, halfAngleDegrees: 30, distanceMeters: 2, strength: 1)
            let taps = Int(design.tapCount)
            XCTAssertEqual(design.parameters.count, 4 + 4 * taps, "rate \(rate)")
            XCTAssertEqual(design.parameters[0], Float(taps), "rate \(rate)")
            XCTAssertEqual(design.latencyFrames, 256 + design.tapCount / 2, "rate \(rate)")
            XCTAssertEqual(design.parameters[2], 1, "rate \(rate)")
            XCTAssertEqual(Double(design.parameters[3]), design.headroomDB, accuracy: 1e-4, "rate \(rate)")
            XCTAssertGreaterThanOrEqual(design.headroomDB, 0, "rate \(rate)")
            XCTAssertLessThanOrEqual(design.headroomDB, 60, "rate \(rate)")
            XCTAssertGreaterThanOrEqual(design.predictedSeparationDB, 12, "rate \(rate)")
            XCTAssertGreaterThanOrEqual(Double(taps) / rate, 0.04, "at least 40 ms of taps at rate \(rate)")

            let graphSpec = try spec(design, rate: rate)
            XCTAssertTrue(graphSpec.stages.contains { $0.kind == N60_STAGE_CROSSTALK.rawValue })
            let host = try UnifiedGraphHost(spec: graphSpec)
            defer { host.release() }
            XCTAssertEqual(host.latencyFrames, design.latencyFrames, "rate \(rate)")

            // The headroom assistant adds the declared figure on both outputs.
            let model = HeadroomModel(spec: graphSpec, laneCount: 2, strict: false, trimsDB: [:]).analyse()
            for output in model.prefix(2) {
                XCTAssertTrue(output.isComplete, "rate \(rate)")
                XCTAssertEqual(output.peakGainDB, design.headroomDB, accuracy: 0.3, "rate \(rate)")
            }
        }
    }

    /// The rendered canceller never exceeds the declared headroom: tones in phase and in opposite phase on both inputs.
    func testRenderedGainStaysWithinTheDeclaredHeadroomAtEveryRate() throws {
        for rate in Self.rates {
            let design = try CrosstalkCancellerDesign.model(sampleRate: rate, halfAngleDegrees: 30, distanceMeters: 2, strength: 1)
            let host = try UnifiedGraphHost(spec: try spec(design, rate: rate))
            defer { host.release() }
            let settle = Int(design.latencyFrames) + Int(design.tapCount) + 2 * block
            let total = (settle + Int(rate * 0.05)) / block * block + block
            let amplitude: Float = 0.1
            for hz in [300.0, 1_000.0, 4_000.0] {
                for sign: Float in [1, -1] {
                    let left = (0..<total).map { amplitude * Float(sin(2 * .pi * hz * Double($0) / rate)) }
                    let right = left.map { sign * $0 }
                    let out = try render(host, left: left, right: right)
                    for lane in 0..<2 {
                        let peak = out[lane][settle...].map(abs).max() ?? 0
                        let gainDB = 20 * log10(Double(max(peak, 1e-9)) / Double(amplitude))
                        XCTAssertLessThanOrEqual(gainDB, design.headroomDB + 0.1, "\(hz) Hz sign \(sign) lane \(lane) at rate \(rate)")
                    }
                }
            }
        }
    }

    /// Strength 0 is the input delayed by the stage latency, bit for bit; strength is a live post, never a rebuild.
    func testStrengthZeroIsAPureDelayAndStrengthIsALivePost() throws {
        for rate in [44_100.0, 384_000.0] {
            let design = try CrosstalkCancellerDesign.model(sampleRate: rate, halfAngleDegrees: 30, distanceMeters: 2, strength: 0)
            XCTAssertEqual(design.parameters[2], 0)
            let host = try UnifiedGraphHost(spec: try spec(design, rate: rate))
            defer { host.release() }
            let total = (Int(design.latencyFrames) / block + 8) * block
            var seed: UInt32 = 12_345
            let noise: () -> Float = {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Float(Int32(bitPattern: seed)) / Float(Int32.max) * 0.25
            }
            let left = (0..<total).map { _ in noise() }
            let right = (0..<total).map { _ in noise() }
            let out = try render(host, left: left, right: right)
            let d = Int(design.latencyFrames)
            XCTAssertTrue((0..<d).allSatisfy { out[0][$0] == 0 && out[1][$0] == 0 }, "rate \(rate)")
            XCTAssertEqual(Array(out[0][d...]), Array(left[..<(total - d)]), "rate \(rate)")
            XCTAssertEqual(Array(out[1][d...]), Array(right[..<(total - d)]), "rate \(rate)")

            var full = try spec(design, rate: rate)
            let index = try XCTUnwrap(full.stages.firstIndex { $0.kind == N60_STAGE_CROSSTALK.rawValue })
            full.stages[index].params[2] = 1
            XCTAssertEqual(try host.apply(full), .posted(count: 1), "rate \(rate)")
        }
    }

    func testMeasuredDesignOnAnIntegerDelayPlant() throws {
        for rate in Self.rates {
            let onset = Int(rate * 0.002)
            let shadow = Int(rate * 0.00025)
            let frames = onset + shadow + 64
            var own = [Float](repeating: 0, count: frames)
            var other = [Float](repeating: 0, count: frames)
            own[onset] = 1
            other[onset + shadow] = 0.8
            let design = try CrosstalkCancellerDesign.measured(
                sampleRate: rate, leftToLeft: own, leftToRight: other, rightToLeft: other, rightToRight: own, strength: 1)
            XCTAssertGreaterThanOrEqual(design.predictedSeparationDB, 12, "rate \(rate)")
            XCTAssertEqual(design.parameters.count, 4 + 4 * Int(design.tapCount), "rate \(rate)")
        }
    }

    func testRefusalsCarryAReason() {
        func refusal(_ body: () throws -> CrosstalkCancellerDesign) -> CrosstalkCancellerDesign.Refusal? {
            do { _ = try body(); return nil } catch { return error as? CrosstalkCancellerDesign.Refusal }
        }
        XCTAssertEqual(refusal { try .model(sampleRate: 22_050, halfAngleDegrees: 30, distanceMeters: 2, strength: 1) }, .rate(22_050))
        XCTAssertEqual(refusal { try .model(sampleRate: 48_000, halfAngleDegrees: 0, distanceMeters: 2, strength: 1) }, .geometry)
        XCTAssertEqual(refusal { try .model(sampleRate: 48_000, halfAngleDegrees: 100, distanceMeters: 2, strength: 1) }, .geometry)
        XCTAssertEqual(refusal { try .model(sampleRate: 48_000, halfAngleDegrees: 30, distanceMeters: 2, strength: 1.5) }, .strength(1.5))
        XCTAssertEqual(refusal { try .model(sampleRate: 48_000, halfAngleDegrees: 30, distanceMeters: 2, strength: .nan) }.map { _ in true }, true)
        let one: [Float] = [1, 0, 0]
        XCTAssertEqual(refusal {
            try .measured(sampleRate: 48_000, leftToLeft: one, leftToRight: [0, 0], rightToLeft: one, rightToRight: one, strength: 1)
        }, .unusableResponses)
        XCTAssertEqual(refusal {
            try .measured(sampleRate: 48_000, leftToLeft: [], leftToRight: [], rightToLeft: [], rightToRight: [], strength: 1)
        }, .unusableResponses)
        let silent = [Float](repeating: 0, count: 512)
        XCTAssertEqual(refusal {
            try .measured(sampleRate: 48_000, leftToLeft: silent, leftToRight: silent, rightToLeft: silent, rightToRight: silent, strength: 1)
        }, .unusableResponses)
        for r in [CrosstalkCancellerDesign.Refusal.rate(8_000), .geometry, .unusableResponses, .strength(2), .failed(-7)] {
            XCTAssertFalse(r.reason.isEmpty)
        }
    }

    /// Nothing in production sets the stage until E35 S3: a default configuration has no CROSSTALK stage.
    func testDefaultConfigurationHasNoCrosstalkStage() throws {
        for rate in Self.rates {
            let spec = try UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()]).makeSpec()
            XCTAssertFalse(spec.stages.contains { $0.kind == N60_STAGE_CROSSTALK.rawValue }, "rate \(rate)")
            XCTAssertNil(UnifiedGraphStereoStages().crosstalk)
        }
    }
}
