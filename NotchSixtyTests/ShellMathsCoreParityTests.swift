import XCTest
@testable import NotchSixty

/// E21 S15 part 3n (G119): the output headroom model's two-band equivalent FIR and deviation biquad (headroom v5), the
/// filter-file section Qs and scaled-copy test (export v3), the master volume taper (measure v23) and the graph
/// translator's dB conversions moved to the core. Each test keeps the old Swift as a private reference and checks the
/// shipping path against it at the standard rates.
final class ShellMathsCoreParityTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    /// The core may fuse multiply-adds, so results agree with the old Swift to the last few ulps.
    private func assertClose(_ a: [Double], _ b: [Double], tolerance: Double = 1e-12, _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, "\(message): count", file: file, line: line)
        for (x, y) in zip(a, b) {
            if x.isNaN || y.isNaN {
                XCTAssertTrue(x.isNaN && y.isNaN, "\(message): \(x) vs \(y)", file: file, line: line)
                continue
            }
            if x == y { continue }
            XCTAssertLessThanOrEqual(abs(x - y), tolerance * max(1, abs(y)), "\(message): \(x) vs \(y)", file: file, line: line)
        }
    }

    // MARK: Two-band equivalent FIR (old OutputHeadroomModel)

    private static func referenceBesselI0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0, k = 1.0
        while term > 1e-12 * sum { term *= (x / (2 * k)) * (x / (2 * k)); sum += term; k += 1 }
        return sum
    }

    private static func referenceTwoBandTaps(_ p: [Float]) -> [Float]? {
        guard p.count >= 3, p[0].isFinite, p[1].isFinite, p[2].isFinite else { return nil }
        let d = Int(p[0]), n = Int(p[1]), m = Int(p[2])
        guard [1, 2, 4, 8, 16, 32].contains(d), n >= 1, m >= 1 else { return nil }
        let header: Int
        if p.count == 4 + n + m { header = 4 } else if p.count == 3 + n + m { header = 3 } else { return nil }
        let e = header == 4 ? Int(p[3]) : 0
        guard e >= 0, e <= Int(N60_HEADROOM_MAX_FIR_TAPS) else { return nil }
        let h = d == 1 ? 0 : 32 * d
        let total = max(h + e + n, d * (m - 1) + 2 * h + 1)
        guard total <= Int(N60_HEADROOM_MAX_FIR_TAPS) else { return nil }
        var kernel = [Double](repeating: 0, count: 2 * h + 1)
        if d == 1 { kernel[0] = 1 } else {
            let cutoff = 0.5 / Double(d), beta = 5.65
            let norm = referenceBesselI0(beta)
            for i in 0...(2 * h) {
                let t = Double(i - h)
                let sinc = t == 0 ? cutoff : sin(.pi * cutoff * t) / (.pi * t)
                let r = Double(i - h) / Double(h)
                kernel[i] = sinc * referenceBesselI0(beta * (1 - r * r).squareRoot()) / norm
            }
            let sum = kernel.reduce(0, +)
            kernel = kernel.map { $0 / sum }
        }
        var out = [Double](repeating: 0, count: total)
        for i in 0..<n { out[h + e + i] += Double(p[header + i]) }
        for j in 0..<m {
            let v = Double(p[header + n + j])
            if v == 0 { continue }
            for k in 0..<kernel.count { out[d * j + k] += v * kernel[k] }
        }
        return out.map(Float.init)
    }

    /// A two-band stage whose taps are a decaying tone at 1 kHz (full rate) and 60 Hz (low band) at `rate`.
    private func twoBandParams(rate: Double, d: Int, n: Int, m: Int, e: Int?) -> [Float] {
        var p: [Float] = [Float(d), Float(n), Float(m)]
        if let e { p.append(Float(e)) }
        for i in 0..<n {
            let t = Double(i) / rate
            p.append(Float(exp(-t * 400) * sin(2 * .pi * 1_000 * t + 0.3) * (i == 0 ? 1.5 : 1)))
        }
        for j in 0..<m {
            let t = Double(j * d) / rate
            p.append(j % 7 == 3 ? 0 : Float(0.4 * exp(-t * 20) * cos(2 * .pi * 60 * t)))
        }
        return p
    }

    func testTwoBandEquivalentMatchesTheOldSwiftAtEveryRate() {
        for rate in rates {
            for d in [1, 2, 4, 8, 16, 32] {
                for e: Int? in [nil, 0, 7] {
                    let p = twoBandParams(rate: rate, d: d, n: 96, m: 48, e: e)
                    let core = HeadroomModel.twoBandEquivalentTaps(p)
                    let reference = Self.referenceTwoBandTaps(p)
                    XCTAssertNotNil(core, "rate \(rate) D \(d)")
                    assertClose((core ?? []).map(Double.init), (reference ?? []).map(Double.init), tolerance: 1e-6,
                                "two-band rate \(rate) D \(d) E \(String(describing: e))")
                }
            }
        }
        for bad: [Float] in [[], [2, 1], [3, 1, 1, 0, 1, 1], [.nan, 1, 1, 0, 1, 1],
                             [2, 1, 1, Float(N60_HEADROOM_MAX_FIR_TAPS), 1, 1], [2, 0, 1, 0, 1]] {
            XCTAssertNil(HeadroomModel.twoBandEquivalentTaps(bad), "\(bad)")
            XCTAssertNil(Self.referenceTwoBandTaps(bad), "\(bad)")
        }
    }

    // MARK: Deviation-form biquad (old OutputHeadroomModel.peqSpecStages)

    func testDeviationBiquadMatchesTheOldSwiftAtEveryRate() {
        for rate in rates {
            for hz in [20.0, 1_000.0, 0.4 * rate] {
                var c = [Double](repeating: 0, count: 5)
                XCTAssertEqual(n60_eq_design_section(0, rate, hz, 6, 0.7, &c), 1)
                // Deviation form (graph.h): n2 = b2, n1 = -b1 - 2 n2, n0 = b0 - n1 - n2; d0 = a1 + a2 + 1, d1 = 1 - a2 - d0.
                let n2 = c[2], n1 = -c[1] - 2 * n2, n0 = c[0] - n1 - n2
                let d0 = c[3] + c[4] + 1, d1 = 1 - c[4] - d0
                let dev = [Float(n0), Float(n1), Float(n2), Float(d0), Float(d1)]
                var core = [Float](repeating: 0, count: 5)
                XCTAssertEqual(n60_headroom_deviation_biquad(dev, &core), N60_HEADROOM_OK)
                let a0 = Double(dev[0]), a1 = Double(dev[1]), a2 = Double(dev[2]), b0 = Double(dev[3]), b1 = Double(dev[4])
                let reference = [Float(a0 + a1 + a2), Float(-a1 - 2 * a2), Float(a2), Float(b1 + 2 * b0 - 2), Float(1 - b0 - b1)]
                assertClose(core.map(Double.init), reference.map(Double.init), tolerance: 1e-7, "rate \(rate) hz \(hz)")
            }
        }
    }

    // MARK: Section Qs and scaled copies (old APOExportWriter)

    private static func referenceSectionQs(family: Int, order: Int) -> [Double]? {
        let butterworth = Int(N60_GRAPH_FILTER_BUTTERWORTH), linkwitzRiley = Int(N60_GRAPH_FILTER_LINKWITZ_RILEY)
        let bwOrder: Int, repeats: Int
        switch family {
        case butterworth: bwOrder = order; repeats = 1
        case linkwitzRiley: bwOrder = order / 2; repeats = 2
        default: return nil
        }
        guard bwOrder >= 2, bwOrder <= 8, bwOrder % 2 == 0, family != linkwitzRiley || order % 2 == 0 else { return nil }
        var out: [Double] = []
        for _ in 0..<repeats {
            for k in 1...(bwOrder / 2) { out.append(1 / (2 * cos(Double.pi * Double(2 * k - 1) / Double(2 * bwOrder)))) }
        }
        return out
    }

    func testSectionQsMatchTheOldSwift() {
        for family in 0...3 {
            for order in -2...18 {
                let core = APOExportWriter.BassPlan.sectionQs(family: family, order: order)
                let reference = Self.referenceSectionQs(family: family, order: order)
                XCTAssertEqual(core == nil, reference == nil, "family \(family) order \(order)")
                assertClose(core ?? [], reference ?? [], "family \(family) order \(order)")
                // The bands carry the Qs at the requested frequency.
                if let bands = APOExportWriter.BassPlan.sections(family: family, order: order, type: .highPass, hz: 80) {
                    XCTAssertEqual(bands.map(\.q), core)
                    XCTAssertTrue(bands.allSatisfy { $0.frequencyHz == 80 && $0.type == .highPass })
                }
            }
        }
    }

    private static func referenceScaledCopy(_ href: [Float], _ h: [Float]) -> (matches: Bool, k: Double) {
        let refEnergy = href.reduce(0.0) { $0 + Double($1) * Double($1) }
        var dot = 0.0, energy = 0.0
        for n in 0..<h.count { dot += Double(h[n]) * Double(href[n]); energy += Double(h[n]) * Double(h[n]) }
        let k = refEnergy > 0 ? dot / refEnergy : 0
        var residual = 0.0
        for n in 0..<h.count { let d = Double(h[n]) - k * Double(href[n]); residual += d * d }
        return (!(energy > 0 && residual / energy > 1e-6), k)
    }

    func testScaledCopyWeightsMatchTheOldSwiftAtEveryRate() {
        for rate in rates {
            let frames = 4_096
            let reference: [Float] = (0..<frames).map { n in
                let t = Double(n) / rate
                return Float(exp(-t * 200) * sin(2 * .pi * 300 * t + 0.2))
            }
            let other: [Float] = (0..<frames).map { n in
                let t = Double(n) / rate
                return Float(exp(-t * 200) * cos(2 * .pi * 900 * t))
            }
            let nearCopy = zip(reference, other).map { 0.7 * $0 + 1e-4 * $1 }
            let paths: [[Float]] = [reference, reference.map { -0.25 * $0 }, other, nearCopy, [Float](repeating: 0, count: frames)]
            let set = ExportImpulseSet(sampleRate: rate, inputCount: paths.count, outputCount: 1, frames: frames,
                                       impulses: paths.map { [$0] }, trimmedLatencyFrames: 0, silentPaths: [], warnings: [],
                                       ranOnMainThread: false)
            let names = (0..<paths.count).map { "in\($0)" }
            let (weights, mismatched) = APOExportWriter.scaledCopyWeights(set: set, output: 0, feeding: Array(0..<paths.count),
                                                                          inputNames: names)
            var expectedWeights: [(Int, Double)] = [(0, 1)]
            var expectedMismatched: [String] = []
            for j in 1..<paths.count {
                let r = Self.referenceScaledCopy(reference, paths[j])
                if r.matches { expectedWeights.append((j, r.k)) } else { expectedMismatched.append(names[j]) }
            }
            XCTAssertEqual(mismatched, expectedMismatched, "rate \(rate)")
            XCTAssertEqual(weights.map { $0.0 }, expectedWeights.map { $0.0 }, "rate \(rate)")
            assertClose(weights.map { $0.1 }, expectedWeights.map { $0.1 }, "weights rate \(rate)")
        }
    }

    // MARK: Master volume taper (old MasterVolumeConfiguration)

    func testVolumeTaperMatchesTheOldSwift() {
        let exponent = 1 / (2 * log10(2.0))
        XCTAssertEqual(MasterVolumeConfiguration.softwareTaperExponent, exponent)
        let levels: [Double] = [-1, 0, 1e-9, 0.01, 0.125, 0.29, 0.5, 0.75, 0.999, 1, 1.5, .nan, .infinity]
        for level in levels {
            let old: Double = (level.isFinite && level > 0) ? pow(min(level, 1), exponent) : 0
            assertClose([MasterVolumeConfiguration.softwareTaperGain(forLevel: level)], [old], "gain \(level)")
            let oldDB: Double? = old > 0 ? 20 * log10(old) : nil
            XCTAssertEqual(MasterVolumeConfiguration.softwareTaperDB(forLevel: level) == nil, oldDB == nil)
            if let a = MasterVolumeConfiguration.softwareTaperDB(forLevel: level), let b = oldDB { assertClose([a], [b], "dB \(level)") }
            if level > 0 {
                let oldCubic = 20 * 3.0 * log10(min(level, 1))
                assertClose([n60_measure_power_law_db(level, MasterVolumeConfiguration.legacyCubicTaperExponent)], [oldCubic],
                            "cubic \(level)")
            }
        }
        for db: Double in [-.infinity, -120, -60, -18, -10, -0.5, 0, 3, .infinity, .nan] {
            let old: Double = db.isFinite ? min(pow(10, min(db, 0) / (20 * exponent)), 1) : (db > 0 ? 1 : 0)
            assertClose([MasterVolumeConfiguration.level(forSoftwareTaperDB: db)], [old], "level \(db)")
        }
        XCTAssertEqual(UserDefaultsMasterVolumeStore.loudnessLevel(fromCubicLevel: 0), 0)
        let oldLoudness = min(pow(10, (20 * 3 * log10(0.5)) / (20 * exponent)), 1)
        assertClose([UserDefaultsMasterVolumeStore.loudnessLevel(fromCubicLevel: 0.5)], [oldLoudness], "cubic conversion")
    }

    // MARK: Scalar dB conversions (old UnifiedGraphTranslator, OutputHeadroomModel, APO export)

    /// The core's pow and log10 can differ from Swift's in the last bit (one ulp at 15.85 dB), so compare to 1e-15.
    func testScalarDecibelConversionsMatchTheOldSwift() {
        for x in stride(from: -60.0, through: 24.0, by: 0.37) {
            let g = pow(10, x / 20)
            assertClose([n60_measure_db_to_gain(x), n60_export_db_to_gain(x)], [g, g], tolerance: 1e-15, "\(x)")
            assertClose([n60_measure_gain_to_db(g)], [20 * log10(g)], tolerance: 1e-15, "\(g)")
        }
        for linear in [1e-6, 0.01, 0.1, 0.5, 0.891, 1.0] {
            let v = Double(max(Float(linear), 1e-6))
            assertClose([n60_measure_gain_to_db(v)], [20.0 * log10(v)], tolerance: 1e-15, "\(linear)")
        }
    }

    // MARK: Repeat-capture statistics (G122 part: Speaker Lab, optimiser evidence, treatment verification, multi-sub)

    /// Repeat captures at `rate`: magnitude (dB) and phase (radians) on a log grid to 0.45 fs, with capture-to-capture spread.
    private func captures(rate: Double, count: Int) -> (magnitude: [[Double]], phase: [[Double]]) {
        let points = 96
        let grid = (0..<points).map { 20 * pow(0.45 * rate / 20, Double($0) / Double(points - 1)) }
        var magnitude: [[Double]] = [], phase: [[Double]] = []
        for c in 0..<count {
            magnitude.append(grid.map { f in -3 * log2(f / 1_000) * 0.1 + 0.4 * sin(Double(c) * 1.7 + f / 3_000) })
            phase.append(grid.map { f in (-2 * .pi * f * 0.00021 + 0.3 * Double(c)).truncatingRemainder(dividingBy: 2 * .pi) })
        }
        return (magnitude, phase)
    }

    func testRepeatCaptureStatisticsMatchTheOldSwiftAtEveryRate() {
        for rate in rates {
            for count in [1, 3, 5] {
                let (magnitude, phase) = captures(rate: rate, count: count)
                let indices = Array(stride(from: 2, to: magnitude[0].count, by: 3))
                let rows = magnitude.map { row in indices.map { row[$0] } }
                // Old meanMagnitude (Near-field, Directivity, Level Dependence, Driver Capture).
                let oldMean = indices.map { index in magnitude.reduce(0.0) { $0 + $1[index] } / Double(magnitude.count) }
                assertClose(MeasurementCore.columnMeans(rows), oldMean, "column mean \(rate) \(count)")
                // Old meanPhase and relativePhase (Near-field).
                let phaseRows = phase.map { row in indices.map { row[$0] } }
                let oldPhase = indices.map { index -> Double in
                    let values = phase.map { $0[index] }
                    return atan2(values.reduce(0.0) { $0 + sin($1) }, values.reduce(0.0) { $0 + cos($1) })
                }
                assertClose(MeasurementCore.columnCircularMeans(phaseRows), oldPhase, tolerance: 1e-9, "circular mean \(rate)")
                let oldRelative = zip(phase[0], phase[count - 1]).map { atan2(sin($0.0 - $0.1), cos($0.0 - $0.1)) }
                assertClose(MeasurementCore.phaseDifference(phase[0], phase[count - 1]) ?? [], oldRelative, "relative phase \(rate)")
                // Old optimiser evidence repeatability and phase consistency.
                var squares = 0.0, n = 0
                for index in indices {
                    let values = magnitude.map { $0[index] }
                    let mean = values.reduce(0, +) / Double(values.count)
                    for value in values { squares += (value - mean) * (value - mean); n += 1 }
                }
                assertClose([MeasurementCore.repeatRMS(rows) ?? .nan], [sqrt(squares / Double(n))], "repeatability \(rate)")
                var consistency = 0.0
                for index in indices {
                    var re = 0.0, im = 0.0
                    for row in phase { re += cos(row[index]); im += sin(row[index]) }
                    consistency += hypot(re, im) / Double(phase.count)
                }
                assertClose([MeasurementCore.meanPhaseConsistency(phaseRows) ?? .nan], [consistency / Double(indices.count)],
                            "phase consistency \(rate)")
                // Old Level Dependence rms and Directivity / treatment-verification means.
                let flat = rows.flatMap { $0 }
                assertClose([MeasurementCore.rms(flat)], [sqrt(flat.reduce(0.0) { $0 + $1 * $1 } / Double(flat.count))], "rms \(rate)")
                assertClose([MeasurementCore.mean(flat)], [flat.reduce(0, +) / Double(flat.count)], "mean \(rate)")
                // Old multi-sub mean power in dB.
                let db = rows[0]
                let oldPower = db.reduce(0.0) { $0 + pow(10, $1 / 10) } / Double(db.count)
                assertClose([n60_measure_power_to_db(max(1.0e-12, n60_measure_power_mean_from_db(db, UInt64(db.count))))],
                            [10 * log10(max(1.0e-12, oldPower))], "power mean \(rate)")
            }
        }
        XCTAssertEqual(MeasurementCore.columnMeans([]), [])
        XCTAssertNil(MeasurementCore.repeatRMS([[1, 2], [3]]), "ragged")
        XCTAssertNil(MeasurementCore.meanPhaseConsistency([[.nan]]))
        XCTAssertNil(MeasurementCore.phaseDifference([1], [1, 2]))
        // An empty multi-sub list reads the floor, as the old 0 / 0 did through max(1e-12, NaN).
        XCTAssertEqual(n60_measure_power_to_db(max(1.0e-12, n60_measure_power_mean_from_db(nil, 0))), 10 * log10(1.0e-12))
    }
}
