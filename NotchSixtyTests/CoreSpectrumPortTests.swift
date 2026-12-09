import XCTest
@testable import NotchSixty

/// E21 S14 part 2 (G6, G78): the shell maths that used Accelerate now call libn60core (`n60/measure.h` v9). These
/// tests check the Swift wrappers and the two ported callers that had no test of their own (the loopback probe delay
/// and the MIMO row-gain bound) at the standard rates.
final class CoreSpectrumPortTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func noise(_ count: Int, seed: UInt32) -> [Float] {
        var s = seed
        return (0..<count).map { _ in
            s = s &* 1_664_525 &+ 1_013_904_223
            return Float(s >> 8) / 8_388_608 - 1
        }
    }

    func testConvolveMatchesDirectSum() {
        for (na, nb) in [(1, 1), (7, 50), (40, 300), (1_000, 2_000)] {
            let a = noise(na, seed: 3), b = noise(nb, seed: 9)
            let out = MeasurementCore.convolve(a, b)
            XCTAssertEqual(out.count, na + nb - 1)
            var worst = 0.0
            for n in 0..<out.count {
                var ref = 0.0
                for i in 0..<na where n - i >= 0 && n - i < nb { ref += Double(a[i]) * Double(b[n - i]) }
                worst = max(worst, abs(ref - Double(out[n])))
            }
            XCTAssertLessThan(worst, 1e-4, "\(na) x \(nb)")
        }
        XCTAssertEqual(MeasurementCore.convolve([], [1]), [])
    }

    func testPowerSpectrumOfAnImpulseIsFlat() throws {
        let power = try XCTUnwrap(MeasurementCore.powerSpectrum([0.5], size: 64))
        XCTAssertEqual(power.count, 33)
        for value in power { XCTAssertEqual(value, 0.25, accuracy: 1e-12) }
        XCTAssertNil(MeasurementCore.powerSpectrum([1], size: 48))
        XCTAssertNil(CoreSpectrumPlan(size: 2))
    }

    func testLoopbackDelayAtEveryRate() throws {
        for rate in Self.rates {
            let delay = Int((0.0123 * rate).rounded())
            let reference = noise(Int(rate / 4), seed: 21)
            var captured = [Float](repeating: 0, count: delay) + reference.map { 0.5 * $0 }
            captured += [Float](repeating: 0, count: 4_096)
            let estimate = try XCTUnwrap(LoopbackProbe.delay(
                reference: reference, length: 4_096, captured: captured,
                lags: 0...(delay + 500), sampleRate: rate), "\(rate)")
            XCTAssertEqual(estimate.samples, Double(delay), accuracy: 0.25, "\(rate)")
            XCTAssertGreaterThan(estimate.correlation, 0.99, "\(rate)")
        }
        XCTAssertEqual(LoopbackProbe.samplePeakDBFS([0.25, -0.5, 0.1]), 20 * log10(0.5), accuracy: 1e-9)
    }

    func testMIMORowGainBoundIsThePeakResponse() {
        // Two sources, 64 taps: row 0 is a unit delta on its own feed plus a 0.5 delta on the other (flat, so the bound
        // is sqrt(1 + 0.25)); row 1 is all zero and stays at the floor.
        let taps = 64
        var flat = [Float](repeating: 0, count: 2 * 2 * taps)
        flat[0] = 1
        flat[taps + 3] = 0.5
        let filters = MIMOTreatmentFilterSet(
            sampleRate: 48_000, lowRateHz: 3_000, decimation: 16, sourceCount: 2, tapCount: taps, tauSeconds: 0,
            taps: flat, solved: [], gridLowHz: 0, gridBins: 0)
        let bounds = UnifiedGraphMIMOStage.rowGainBounds(filters)
        XCTAssertEqual(bounds.count, 2)
        XCTAssertEqual(bounds[0], Float(1.25).squareRoot(), accuracy: 1e-5)
        XCTAssertEqual(bounds[1], 1e-4)
    }
}
