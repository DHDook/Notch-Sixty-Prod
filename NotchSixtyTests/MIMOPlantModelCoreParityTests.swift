import XCTest
@testable import NotchSixty

/// E21 S15 part 3q (G124): the unrouted plant model's delay taps and impulse scaling come from the core (mimo ABI v5, append-only),
/// and the plant-model convolution (always `n60_measure_convolve` since part 3m: double accumulation on the direct
/// path, a float FFT above 32 samples) stays within a stated tolerance of the old float direct sum. The old Swift is
/// kept here as a private reference. Plant modelling only: nothing here stages, publishes or arms a treatment.
final class MIMOPlantModelCoreParityTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    /// The Swift `MIMOUnroutedPlantModel.fractionalDelay` before part 3q.
    private func referenceDelay(_ frames: Double, gain: Float) -> [Float] {
        let delay = max(0, frames.isFinite ? frames : 0)
        let whole = Int(delay.rounded(.down))
        let fraction = Float(delay - Double(whole))
        var taps = [Float](repeating: 0, count: whole + (fraction > 1e-6 ? 2 : 1))
        taps[whole] = gain * (1 - fraction)
        if fraction > 1e-6 { taps[whole + 1] = gain * fraction }
        return taps
    }

    /// The float direct sum the plant model used for short inputs before part 3m.
    private func referenceConvolve(_ a: [Float], _ b: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: a.count + b.count - 1)
        for i in 0..<a.count { for j in 0..<b.count { out[i + j] += a[i] * b[j] } }
        return out
    }

    func testFractionalDelayTapsAreBitIdentical() {
        var cases: [(Double, Float)] = [(0, 1), (3, -0.5), (2.25, 2), (1e-7, 1), (5.0000001, 1), (-4, 1), (.nan, 0.7),
                                        (.infinity, 1), (0.999_999_9, 1)]
        for rate in rates {
            cases.append((0.0123 * rate, 0.8))
            cases.append(((0.0045 * rate).rounded() + 0.37, -1.25))
        }
        for (frames, gain) in cases {
            let core = MIMOUnroutedPlantModel.fractionalDelay(frames, gain: gain)
            let ref = referenceDelay(frames, gain: gain)
            XCTAssertEqual(core.map(\.bitPattern), ref.map(\.bitPattern), "\(frames) frames, gain \(gain)")
        }
    }

    func testImpulseScalingIsBitIdentical() {
        var seed: UInt32 = 77
        let response: [Float] = (0..<4_096).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.1
        }
        for amplitude in [MIMOUnroutedPlantModel.impulseAmplitude, MIMORoutedTreatmentPlanner.impulseAmplitude, 0.3] {
            let core = MIMOUnroutedPlantModel.unscaled(response, by: amplitude)
            XCTAssertEqual(core.map(\.bitPattern), response.map { $0 / amplitude }.map(\.bitPattern), "\(amplitude)")
        }
        XCTAssertTrue(MIMOUnroutedPlantModel.unscaled([], by: 0.05).isEmpty)
    }

    /// Tolerance: eps x sum|a| x max|b|, which bounds every output sample's magnitude. eps is 1e-6 for the direct path
    /// (one float rounding per product against a double sum) and 2e-5 for the FFT path.
    private func assertWithinTolerance(_ core: [Float], _ ref: [Float], a: [Float], b: [Float], eps: Float,
                                       _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(core.count, ref.count, "\(message): count", file: file, line: line)
        let bound = a.reduce(0) { $0 + abs($1) } * (b.map(abs).max() ?? 0)
        let worst = zip(core, ref).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThanOrEqual(worst, eps * bound, "\(message): worst \(worst), bound \(bound)", file: file, line: line)
    }

    func testPlantModelChainConvolutionStaysWithinToleranceOfTheFloatSum() {
        var seed: UInt32 = 9
        func noise(_ n: Int) -> [Float] {
            (0..<n).map { _ in seed = seed &* 1_664_525 &+ 1_013_904_223; return Float(seed >> 8) / Float(1 << 24) - 0.5 }
        }
        let shortFIR: [Float] = [1, -0.3, 0.5, 0.125]   // direct path (the shorter input has at most 32 samples)
        let longFIR = noise(300)                         // FFT path
        for rate in rates {
            var lane = UnifiedGraphLane()
            lane.outputGain = 0.7
            lane.fractionalDelayFrames = (0.002 * rate).rounded() + 0.37
            var config = UnifiedGraphConfiguration(sampleRate: rate, lanes: [lane, UnifiedGraphLane()])
            config.outputProtection = nil
            let delay = referenceDelay(lane.fractionalDelayFrames ?? 0, gain: 0.7)
            for (name, fir, eps) in [("short", shortFIR, Float(1e-6)), ("long", longFIR, Float(2e-5))] {
                config.stereoStages.roomFIR = UnifiedGraphFIRProgram(generation: 1, left: fir, right: nil, declaredLatencyFrames: 0)
                let chain = MIMOUnroutedPlantModel.downstreamChain(of: config, lane: 0)
                assertWithinTolerance(chain, referenceConvolve(delay, fir), a: delay, b: fir, eps: eps, "\(name) \(rate)")
            }
            // A short random pair on its own, both orders.
            let a = noise(17), b = noise(29)
            assertWithinTolerance(MIMOUnroutedPlantModel.convolve(a, b), referenceConvolve(a, b), a: a, b: b, eps: 1e-6,
                                  "pair \(rate)")
            assertWithinTolerance(MIMOUnroutedPlantModel.convolve(b, a), referenceConvolve(b, a), a: b, b: a, eps: 1e-6,
                                  "pair swapped \(rate)")
        }
    }
}
