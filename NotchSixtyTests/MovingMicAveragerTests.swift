import XCTest
@testable import NotchSixty

/// E38 S1: the Swift wrapper over `n60_measure_movavg_*` at the eight standard rates. The deeper cases (moving mic over
/// multiroom seats, clock drift, rejection detail, noise floor, allocation) are in `core/tests/test_moving_average.cpp`.
final class MovingMicAveragerTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    /// Circular convolution of one period with a short FIR, so a periodic excitation through it stays periodic.
    private static func circular(_ x: [Float], _ h: [Double]) -> [Float] {
        let n = x.count
        var y = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var acc = 0.0
            for (k, hk) in h.enumerated() { acc += hk * Double(x[(i - k + n) % n]) }
            y[i] = Float(acc)
        }
        return y
    }

    private static func firDB(_ h: [Double], hz: Double, rate: Double) -> Double {
        var re = 0.0, im = 0.0
        for (k, hk) in h.enumerated() {
            let w = -2 * Double.pi * hz * Double(k) / rate
            re += hk * cos(w)
            im += hk * sin(w)
        }
        return 10 * log10(re * re + im * im)
    }

    /// Pushes one discarded period then `frames` signal periods of the excitation through `h`, and checks |H| on the grid
    /// from 30 Hz to 0.9 x the band top within `tolerance` dB.
    private func checkStillMic(rate: Double, h: [Double], frames: Int = 8, tolerance: Double) throws {
        let averager = try MovingMicAverager(sampleRate: rate)
        XCTAssertEqual(averager.periodFrames, MovingMicAverager.period(sampleRate: rate))
        let excitation = try MovingMicAverager.excitation(params: averager.params, seed: 7)
        let mic = Self.circular(excitation, h)
        try averager.push(mic, kind: .discard)
        for _ in 0..<frames { try averager.push(mic, kind: .signal) }
        let live = try averager.snapshot()
        XCTAssertEqual(live.status.acceptedFrames, frames)
        let result = try averager.finish()
        XCTAssertEqual(result.status.acceptedFrames, frames, "\(rate)")
        XCTAssertEqual(result.status.rejectedFrames, 0, "\(rate)")
        XCTAssertEqual(result.frequenciesHz.count, averager.gridPoints)
        let top = 0.9 * averager.params.high_hz
        var worst = 0.0
        for (hz, db) in zip(result.frequenciesHz, result.magnitudeDB) where hz >= 30 && hz <= top {
            worst = max(worst, abs(db - Self.firDB(h, hz: hz, rate: rate)))
        }
        XCTAssertLessThan(worst, tolerance, "\(rate) Hz: worst \(worst) dB")
    }

    func testUnityLoopIsFlatAtEveryRate() throws {
        for rate in Self.rates { try checkStillMic(rate: rate, h: [1], tolerance: 0.05) }
    }

    func testStillMicMatchesTheResponseAtEveryRate() throws {
        // A direct path, a reflection 3 samples later and a little high-frequency shelf from the third tap.
        for rate in Self.rates { try checkStillMic(rate: rate, h: [0.6, 0, 0, 0.25, -0.1], tolerance: 0.1) }
    }

    func testCalibrationIsAddedPerGridPoint() throws {
        let rate = 48_000.0
        let calibration = RoomCorrectionMicrophoneCalibration(
            sourceName: "flat +3", points: [.init(frequencyHz: 1, gainDB: 3), .init(frequencyHz: 100_000, gainDB: 3)])
        let a = try MovingMicAverager(sampleRate: rate)
        let b = try MovingMicAverager(sampleRate: rate)
        let x = try MovingMicAverager.excitation(params: a.params, seed: 1)
        for _ in 0..<8 {
            try a.push(x, kind: .signal)
            try b.push(x, kind: .signal)
        }
        let plain = try a.finish()
        let calibrated = try b.finish(calibration: calibration)
        for (p, c) in zip(plain.magnitudeDB, calibrated.magnitudeDB) { XCTAssertEqual(c - p, 3, accuracy: 1e-9) }
    }

    func testTooFewFramesAndDropoutsFail() throws {
        let rate = 44_100.0
        let few = try MovingMicAverager(sampleRate: rate)
        let x = try MovingMicAverager.excitation(params: few.params, seed: 3)
        for _ in 0..<7 { try few.push(x, kind: .signal) }
        XCTAssertThrowsError(try few.finish()) { XCTAssertEqual($0 as? MovingMicAverager.Failure, .tooFewFrames) }

        let dropped = try MovingMicAverager(sampleRate: rate)
        for i in 0..<12 { try dropped.push(x, kind: .signal, dropout: i % 3 == 0) }
        XCTAssertThrowsError(try dropped.finish()) { XCTAssertEqual($0 as? MovingMicAverager.Failure, .tooManyRejected) }
        XCTAssertEqual(try dropped.snapshot().status.rejectedDropout, 4)
    }

    func testBadArgumentsThrow() {
        var params = MovingMicAverager.defaults(sampleRate: 48_000)
        params.period_frames = 1_000
        XCTAssertThrowsError(try MovingMicAverager(params: params))
        XCTAssertEqual(MovingMicAverager.period(sampleRate: 0), 0)
        XCTAssertEqual(MovingMicAverager.period(sampleRate: 48_000), 65_536)
        XCTAssertEqual(MovingMicAverager.period(sampleRate: 384_000), 524_288)
    }

    func testRerunIsBitIdentical() throws {
        let a = try MovingMicAverager.excitation(params: MovingMicAverager.defaults(sampleRate: 96_000), seed: 11)
        let b = try MovingMicAverager.excitation(params: MovingMicAverager.defaults(sampleRate: 96_000), seed: 11)
        XCTAssertEqual(a, b)
        let c = try MovingMicAverager.excitation(params: MovingMicAverager.defaults(sampleRate: 96_000), seed: 12)
        XCTAssertNotEqual(a, c)
    }
}
