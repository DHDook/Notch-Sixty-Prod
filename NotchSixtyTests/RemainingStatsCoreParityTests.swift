import XCTest
@testable import NotchSixty

/// E21 S15 part 3o (G122): the statistics left in the shell after parts 3k and 3n now run in the core (measure v25 and
/// the existing mean, column-mean and clamped log interpolation). Each test keeps the old Swift as a private
/// reference. None depends on a feature flag, so none needs the graduated-flags-off skip.
final class RemainingStatsCoreParityTests: XCTestCase {
    private func close(_ a: Double, _ b: Double, _ tolerance: Double = 1e-12, _ message: String = "",
                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(abs(a - b), tolerance * max(1, abs(b)), "\(message): \(a) vs \(b)", file: file, line: line)
    }

    private static func referenceInterpolate(_ frequencies: [Double], _ values: [Double], at hz: Double) -> Double {
        let order = frequencies.indices.sorted { frequencies[$0] < frequencies[$1] }
        guard let first = order.first, let last = order.last else { return 0 }
        if hz <= frequencies[first] { return values[first] }
        if hz >= frequencies[last] { return values[last] }
        for (a, b) in zip(order, order.dropFirst()) where hz <= frequencies[b] {
            let span = log(frequencies[b]) - log(frequencies[a])
            guard span > 0 else { return values[a] }
            let t = (log(hz) - log(frequencies[a])) / span
            return values[a] + t * (values[b] - values[a])
        }
        return values[last]
    }

    func testEQBandFitInterpolationMatchesOldSwiftInAnyOrder() {
        let f = [1000.0, 20, 250, 20_000, 80, 5000], v = [3.0, -2, 1, 6, 0, -4]
        for hz in stride(from: 5.0, through: 40_000, by: 137.3) {
            close(EQBandFitter.interpolate(f, v, at: hz), Self.referenceInterpolate(f, v, at: hz), 1e-12, "hz \(hz)")
        }
        XCTAssertEqual(EQBandFitter.interpolate([], [], at: 100), 0)
    }

    func testMeasurementResampleMatchesOldSwift() {
        let source = (0..<60).map { 20 * pow(1.12, Double($0)) }
        let db = source.indices.map { 3 * sin(Double($0) / 5) }
        let targets = [10.0, 20, 25, 333, 1000, 5000, 9000, 40_000]
        let got = MeasurementComparison.resample(db, from: source, to: targets)
        XCTAssertEqual(got.count, targets.count)
        for (hz, value) in zip(targets, got) {
            close(value, Self.referenceInterpolate(source, db, at: hz), 1e-12, "hz \(hz)")
        }
        XCTAssertEqual(MeasurementComparison.resample([], from: [], to: targets), [])
    }

    func testMicrophoneCalibrationAverageAndInterpolationMatchOldSwift() throws {
        let text = "20 1.5\n20 2.5\n100 -1\n1000, 4\n1000 6\n10000 0\n"
        let calibration = try RoomCorrectionMicrophoneCalibrationParser().parse(text)
        XCTAssertEqual(calibration.points.map(\.frequencyHz), [20, 100, 1000, 10000])
        XCTAssertEqual(calibration.points.map(\.gainDB), [2.0, -1.0, 5.0, 0.0])
        let expected = [20.0, 100, 1000, 10000]
        for hz in [5.0, 20, 50, 100, 400, 1000, 3000, 10000, 20000] {
            close(try calibration.gainDB(at: hz), Self.referenceInterpolate(expected, [2, -1, 5, 0], at: hz), 1e-12, "hz \(hz)")
        }
    }

    func testReferenceCurveRelativeLevelMatchesOldSwift() {
        let f = [100.0, 400, 500, 1000, 2000, 2500, 8000]
        let db = [5.0, 2, 1, 3, 4, -2, -9]
        let inBand = zip(f, db).filter { $0.0 >= 500 && $0.0 <= 2_000 }.map(\.1)
        let mean = inBand.reduce(0, +) / Double(inBand.count)
        let got = RoomCorrectionReferenceCurveSource.relative(.init(frequenciesHz: f, magnitudeDB: db, phaseRadians: nil))
        for (g, d) in zip(got, db) { close(g, d - mean) }
        let none = RoomCorrectionReferenceCurveSource.relative(.init(frequenciesHz: [100, 200], magnitudeDB: [1, 3], phaseRadians: nil))
        XCTAssertEqual(none, [-1, 1])
    }

    func testTargetShapingCurtainsAndTiltMatchOldSwift() {
        func rc(_ x: Double) -> Double { 0.5 - 0.5 * cos(Double.pi * x) }
        for (low, high) in [(nil, 300.0), (80.0, nil), (80.0, 5000.0), (nil, nil)] as [(Double?, Double?)] {
            var shaping = TargetShaping()
            shaping.lowCurtainHz = low
            shaping.highCurtainHz = high
            shaping.levelOffsetDB = 1.5
            shaping.tiltDBPerOctave = -0.7
            for hz in stride(from: 10.0, through: 20_000, by: 91.7) {
                var weight = 1.0
                if let high { weight *= rc(1 - min(max(log2(hz / high) * 3, 0), 1)) }
                if let low { weight *= rc(1 - min(max(log2(low / hz) * 3, 0), 1)) }
                close(shaping.curtainWeight(at: hz), weight, 1e-12, "weight \(hz)")
                close(shaping.offsetDB(at: hz), 1.5 - 0.7 * log2(hz / 1000), 1e-12, "offset \(hz)")
            }
            XCTAssertEqual(shaping.curtainWeight(at: 0), 0)
        }
    }

    func testFIRConservativeBoostUsesTheCoreL1Sum() {
        let taps: [Float] = [0.9, -0.7, 0.4, 0.3]
        let l1 = taps.reduce(0.0) { $0 + abs(Double($1)) }
        close(EQFIRKernel(name: "t", taps: taps).conservativeBoostDB, 20 * log10(l1), 1e-12)
        XCTAssertEqual(EQFIRKernel(name: "t", taps: [0.25, 0.5, 0.25]).conservativeBoostDB, 0)
    }

    func testMeansMatchOldSwift() {
        let curves: [[Double]] = [[1, 2, 3], [4, 5, 7], [0.5, -1, 2]]
        let old = (0..<3).map { k in curves.reduce(0) { $0 + $1[k] } / Double(curves.count) }
        XCTAssertEqual(MeasurementCore.columnMeans(curves), old)
        XCTAssertEqual(MeasurementCore.bandOffsetDB(frequencies: [1, 2, 3], a: [3, 5, 9], b: [1, 1, 1], lowHz: 2, highHz: 3), 6)
        XCTAssertEqual(MeasurementCore.bandOffsetDB(frequencies: [1], a: [3], b: [1], lowHz: 5, highHz: 6), 0)
        let spectrum = RTASpectrum(centresHz: [100, 200, 300, 400], levelsDB: [-60, -40, -50, -300], framesAnalysed: 1)
        let curve = MeasurementOverlays.rtaCurve(spectrum: spectrum, relativeToMean: true)
        XCTAssertEqual(curve?.frequenciesHz, [100, 200, 300])
        let mean = (-60.0 - 40 - 50) / 3
        XCTAssertEqual(curve?.magnitudeDB, [-60 - mean, -40 - mean, -50 - mean])
    }

    func testOfflineTestToneMatchesOldSwiftAtTheStandardRates() {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            for channel in 0..<2 {
                var out = [Float](repeating: 0, count: 64)
                let frequency = 79.0 + Double(channel * 23)
                n60_measure_test_tone(frequency, rate, 4_096, 64, 0.05, Int64(channel), 0.125, &out)
                for frame in 0..<64 {
                    let absolute = 4_096 + frame
                    let phase = 2.0 * Double.pi * frequency * Double(absolute) / rate
                    let old = Float(0.05 * sin(phase) + (absolute == channel ? 0.125 : 0))
                    XCTAssertEqual(out[frame], old, accuracy: 1e-6)
                }
            }
        }
    }
}
