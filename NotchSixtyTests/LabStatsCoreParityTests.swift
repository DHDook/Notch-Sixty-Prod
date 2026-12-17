import XCTest
@testable import NotchSixty

/// E21 S15 part 3k (G116, G120, G121): the Speaker Lab, System Setup, measurement and listening-test statistics moved
/// to the core (measure ABI v21). Each test keeps the old Swift as a private reference and checks the shipping path
/// against it at the standard rates.
final class LabStatsCoreParityTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    // MARK: Helpers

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

    /// The core may fuse multiply-adds, so results agree with the old Swift to the last few ulps.
    private func assertNear(_ a: Double?, _ b: Double?, _ message: String = "",
                            file: StaticString = #filePath, line: UInt = #line) {
        guard let a, let b else { XCTAssertEqual(a == nil, b == nil, message, file: file, line: line); return }
        assertClose([a], [b], message, file: file, line: line)
    }

    /// A decaying two-tone impulse with a direct arrival at `arrival` frames.
    private func impulse(rate: Double, frames: Int, arrival: Int) -> [Float] {
        (0..<frames).map { n in
            guard n >= arrival else { return 0 }
            let t = Double(n - arrival) / rate
            return Float(exp(-t * 40) * (0.7 * sin(2 * .pi * 60 * t) + 0.3 * sin(2 * .pi * 1_100 * t)) + (n == arrival ? 0.5 : 0))
        }
    }

    // MARK: System Setup bands (old SystemSetupGraphBuilder)

    private func referenceCentres(sampleRate: Double, lowHz: Double, highHz: Double, perOctave: Double) -> [Double] {
        let top = min(highHz, sampleRate * 0.45)
        guard lowHz > 0, top > lowHz, perOctave > 0 else { return [] }
        var result: [Double] = []
        var index = 0.0
        while true {
            let value = lowHz * pow(2, index / perOctave)
            if value > top * 1.0001 { break }
            result.append(value)
            index += 1
        }
        return result
    }

    private func referenceBands(_ f: [Double], _ m: [Double], centres: [Double], perOctave: Double) -> [Double] {
        var points: [(f: Double, db: Double)] = []
        for i in 0..<min(f.count, m.count) where f[i] > 0 && f[i].isFinite && m[i].isFinite { points.append((f[i], m[i])) }
        points.sort { $0.f < $1.f }
        guard !points.isEmpty else { return centres.map { _ in .nan } }
        let half = pow(2, 0.5 / perOctave)
        var lowerIndex = 0
        return centres.map { centre in
            let lower = centre / half, upper = centre * half
            while lowerIndex < points.count, points[lowerIndex].f < lower { lowerIndex += 1 }
            var sum = 0.0, number = 0, cursor = lowerIndex
            while cursor < points.count, points[cursor].f <= upper { sum += pow(10, points[cursor].db / 10); number += 1; cursor += 1 }
            if number > 0 { return 10 * log10(sum / Double(number)) }
            guard let after = points.firstIndex(where: { $0.f > upper }), after > 0 else { return .nan }
            let a = points[after - 1], b = points[after]
            return a.db + (b.db - a.db) * (log(centre / a.f) / log(b.f / a.f))
        }
    }

    func testSetupCentresAndBandsMatchOldSwift() {
        for rate in rates {
            let centres = SystemSetupGraphBuilder.centres(sampleRate: rate)
            let reference = referenceCentres(sampleRate: rate, lowHz: SystemSetupGraphBuilder.displayLowHz,
                                             highHz: SystemSetupGraphBuilder.displayHighHz,
                                             perOctave: SystemSetupGraphBuilder.bandsPerOctave)
            assertClose(centres, reference, "centres at \(rate)")
            // A sparse log grid (some bands interpolate) with a NaN and a gap.
            var f = (0..<180).map { 15 * pow(1.045, Double($0)) }.filter { $0 < rate / 2 }
            var m = f.map { 3 * sin(log($0)) - 0.002 * $0.squareRoot() }
            if m.count > 10 { m[7] = .nan; f.remove(at: 40); m.remove(at: 40) }
            let bands = SystemSetupGraphBuilder.bands(frequenciesHz: f, magnitudeDB: m, centres: centres)
            assertClose(bands, referenceBands(f, m, centres: centres, perOctave: SystemSetupGraphBuilder.bandsPerOctave),
                        "bands at \(rate)")
            let average = SystemSetupGraphBuilder.average([bands, bands.map { $0 + 1 }, bands.map { _ in .nan }])
            assertClose(average, bands.map { $0.isFinite ? ($0 + ($0 + 1)) / 2 : .nan }, "average at \(rate)")
            let mean = SystemSetupGraphBuilder.mean(bands, centres: centres, in: 100...1_000)
            let used = centres.indices.filter { (100...1_000).contains(centres[$0]) && bands[$0].isFinite }.map { bands[$0] }
            assertNear(mean, used.isEmpty ? nil : used.reduce(0, +) / Double(used.count), "mean at \(rate)")
        }
    }

    // MARK: Mono bass analysis (old SystemSetupAdaptiveSteps)

    private func referencePowerSpectrum(_ impulse: [Float], arrival: Double, rate: Double, grid: [Double]) -> [Double] {
        let start = max(0, Int((arrival - 0.0005) * rate))
        let length = min(impulse.count - start, Int(SystemSetupMonoBassDesign.windowSeconds * rate))
        guard length > 16 else { return [Double](repeating: 0, count: grid.count) }
        let fadeStart = Int(Double(length) * 0.8)
        return grid.map { f in
            let omega = 2 * Double.pi * f / rate
            let step = (cos(omega), -sin(omega))
            var rotor = (1.0, 0.0), re = 0.0, im = 0.0
            for n in 0..<length {
                let w = n < fadeStart ? 1 : 0.5 * (1 + cos(Double.pi * Double(n - fadeStart) / Double(length - fadeStart)))
                let x = Double(impulse[start + n]) * w
                re += x * rotor.0
                im += x * rotor.1
                rotor = (rotor.0 * step.0 - rotor.1 * step.1, rotor.0 * step.1 + rotor.1 * step.0)
            }
            return re * re + im * im
        }
    }

    func testMonoBassPowerSpectrumMatchesOldSwift() {
        let lowGrid = (0...Int(ceil(12 * log2(250.0 / 20.0)))).map { 20 * pow(2, Double($0) / 12) }
        let band = SystemSetupMonoBassDesign.referenceBandHz
        let refGrid = (0...Int(ceil(4 * log2(band.upperBound / band.lowerBound)))).map { band.lowerBound * pow(2, Double($0) / 4) }
        for rate in rates {
            let arrival = Int(0.004 * rate)
            let ir = impulse(rate: rate, frames: Int(0.3 * rate), arrival: arrival)
            let seconds = Double(arrival) / rate
            let power = SystemSetupMonoBassDesign.powerSpectrum(ir, arrivalSeconds: seconds, sampleRate: rate)
            assertClose(power, referencePowerSpectrum(ir, arrival: seconds, rate: rate, grid: lowGrid + refGrid),
                        "power at \(rate)")
            let ext = SystemSetupMonoBassDesign.extensionPoint(power: power)
            XCTAssertTrue(lowGrid.contains(ext), "extension point on the grid at \(rate)")
            // Too short: zeros, as before.
            XCTAssertEqual(SystemSetupMonoBassDesign.powerSpectrum([0, 1], arrivalSeconds: 0, sampleRate: rate),
                           [Double](repeating: 0, count: lowGrid.count + refGrid.count))
        }
    }

    // MARK: Timing-only group delay and the verdict taper

    func testGroupDelayAndTaperMatchOldSwift() {
        let f = (0..<120).map { 20 * pow(1.06, Double($0)) }
        let phi = f.map { -2 * Double.pi * $0 * 0.0031 + 0.4 * sin($0 / 300) }
        let reference: [Double] = (0..<f.count).map { k in
            let a = max(0, k - 1), b = min(f.count - 1, k + 1)
            let df = f[b] - f[a]
            return df > 0 ? -(phi[b] - phi[a]) / (2 * .pi * df) * 1_000 : 0
        }
        assertClose(SystemSetupTimingOnly.groupDelayMilliseconds(frequenciesHz: f, phaseRadians: phi), reference,
                    "group delay")
        XCTAssertEqual(SystemSetupTimingOnly.groupDelayMilliseconds(frequenciesHz: [100], phaseRadians: [1]), [0])

        for rate in rates {
            let grid = (0..<200).map { 10 * pow(1.045, Double($0)) }.filter { $0 < rate / 2 }
            var design = RoomCorrectionGridDesign(
                correctionDB: grid.indices.map { 6 * sin(Double($0) / 9) }, correctionPhaseRadians: grid.indices.map { 0.3 * cos(Double($0) / 7) },
                coherence: grid.map { _ in 1 }, seatContribution: [])
            let before = design
            let limit = 1_000.0
            SystemSetupCorrectionLimit.apply(to: &design, frequenciesHz: grid, limitHz: limit)
            let start = limit / pow(2, SystemSetupCorrectionLimit.taperOctaves)
            for (i, freq) in grid.enumerated() {
                let w = freq <= start ? 1 : freq >= limit ? 0 : 0.5 * (1 + cos(Double.pi * log2(freq / start) / SystemSetupCorrectionLimit.taperOctaves))
                assertNear(design.correctionDB[i], before.correctionDB[i] * w, "taper dB \(i) at \(rate)")
                assertNear(design.correctionPhaseRadians[i], before.correctionPhaseRadians[i] * w, "taper phase \(i) at \(rate)")
            }
        }
    }

    // MARK: Dynamics transfer curve

    func testDynamicsCurveMatchesOldLaw() {
        let curves = [
            DynamicsTransferCurve(kind: .compressor, thresholdDB: -20, ratio: 4, kneeDB: 6, makeupDB: 3),
            DynamicsTransferCurve(kind: .compressor, thresholdDB: -12, ratio: 2, kneeDB: 0, makeupDB: 0, floorDB: -9),
            DynamicsTransferCurve(kind: .expander, thresholdDB: -40, ratio: 3, kneeDB: 8, floorDB: -30),
            DynamicsTransferCurve(kind: .expander, thresholdDB: -40, ratio: 2, kneeDB: 0),
            DynamicsTransferCurve(kind: .limiter, thresholdDB: -1),
        ]
        for curve in curves {
            for step in 0...240 {
                let input = -100 + Double(step) * 0.5
                assertNear(curve.gainDB(atInput: input), referenceGain(curve, input), "\(curve.kind) gain at \(input)")
            }
            XCTAssertEqual(curve.gainDB(atInput: .nan), curve.makeupDB)
            for reduction in stride(from: 0.25, through: 40, by: 0.25) {
                guard let input = curve.inputDB(forReductionDB: reduction) else { continue }
                XCTAssertEqual(curve.reductionDB(atInput: input), reduction, accuracy: 1e-9, "\(curve.kind) inverse \(reduction)")
            }
            XCTAssertNil(curve.inputDB(forReductionDB: 0))
            XCTAssertNil(curve.inputDB(forReductionDB: .nan))
        }
        XCTAssertNil(DynamicsTransferCurve(kind: .expander, thresholdDB: -40, ratio: 3, floorDB: -10).inputDB(forReductionDB: 12),
                     "beyond the floor")
    }

    private func referenceGain(_ c: DynamicsTransferCurve, _ input: Double) -> Double {
        let over = input - c.thresholdDB
        switch c.kind {
        case .limiter:
            return min(0, c.thresholdDB - input)
        case .expander:
            let slope = c.ratio - 1
            let e: Double
            if c.kneeDB <= 0 { e = over >= 0 ? 0 : slope * over } else {
                let half = c.kneeDB / 2
                e = over >= half ? 0 : over > -half ? -slope * (over - half) * (over - half) / (2 * c.kneeDB) : slope * over
            }
            return max(e, c.floorDB ?? -.infinity)
        case .compressor:
            let slope = 1 / max(c.ratio, 1) - 1
            let k: Double
            if c.kneeDB <= 0 { k = over > 0 ? slope * over : 0 } else {
                let half = c.kneeDB / 2
                k = over >= half ? slope * over : over > -half ? slope * (over + half) * (over + half) / (2 * c.kneeDB) : 0
            }
            return max(k, c.floorDB ?? -.infinity) + c.makeupDB
        case .upward:
            return c.gainDB(atInput: input)  // E38 S33: the upward law has its own core test (test_comp_upward.cpp)
        }
    }

    // MARK: Measurement comparison smoothing and the moving-mic crossfade

    func testSmoothingAndCrossfadeMatchOldSwift() {
        for rate in rates {
            let f = (0..<400).map { 10 * pow(1.02, Double($0)) }.filter { $0 < rate / 2 }
            let db = f.map { 4 * sin($0 / 70) - 10 * log10(1 + $0 / 5_000) }
            let response = RoomCorrectionFrequencyResponse(frequenciesHz: f, magnitudeDB: db)
            for smoothing in [MeasurementSmoothing.octave3, .octave1] {
                guard let width = smoothing.widthOctaves else { continue }
                var prefix = [Double](repeating: 0, count: f.count + 1)
                for i in f.indices { prefix[i + 1] = prefix[i] + pow(10, db[i] / 10) }
                let half = pow(2, width / 2)
                var lo = 0, hi = 0
                let reference: [Double] = f.indices.map { i in
                    while lo < f.count, f[lo] < f[i] / half { lo += 1 }
                    while hi < f.count, f[hi] <= f[i] * half { hi += 1 }
                    return 10 * log10(max(1e-300, (prefix[max(hi, lo + 1)] - prefix[lo]) / Double(max(1, hi - lo))))
                }
                assertClose(MeasurementComparison.smooth(response, smoothing), reference, "smooth at \(rate)")
            }
            let pair = db.map { $0 + 0.7 }
            let split = 300.0
            let reference: [Double] = f.indices.map { i in
                let t = log2(f[i] / split)
                let w = t <= -0.5 ? 0 : t >= 0.5 ? 1 : 0.5 - 0.5 * cos(Double.pi * (t + 0.5))
                return 10 * log10(max(w * pow(10, pair[i] / 10) + (1 - w) * pow(10, db[i] / 10), 1e-30))
            }
            assertClose(RoomCorrectionSourceCombiner.crossfade(pairDB: pair, sweepDB: db, frequenciesHz: f, splitHz: split),
                        reference, "crossfade at \(rate)")
            let difference = RoomCorrectionSourceCombiner.crossfadeDifference(pairDB: pair, sweepDB: db, frequenciesHz: f, splitHz: split)
            XCTAssertEqual(difference ?? .nan, 0.7, accuracy: 1e-12, "difference at \(rate)")
        }
        XCTAssertNil(RoomCorrectionSourceCombiner.crossfadeDifference(pairDB: [1], sweepDB: [0], frequenciesHz: [10], splitHz: 1_000))
    }

    // MARK: Log sweep and inverse (old RoomCorrectionSweepGenerator)

    func testSweepProgramMatchesOldSwift() throws {
        for rate in rates {
            let settings = RoomCorrectionSweepSettings(sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: min(20_000, rate * 0.4),
                                                       durationSeconds: 0.25, levelDBFS: -12, leadInSeconds: 0, tailSeconds: 0.05,
                                                       fadeSeconds: 0.01)
            let program = try RoomCorrectionSweepGenerator().makeProgram(settings: settings)
            let frames = program.sweepSamples.count
            let fadeFrames = min(Int((settings.fadeSeconds * rate).rounded()), frames / 2)
            let logRatio = log(settings.endFrequencyHz / settings.startFrequencyHz)
            let timeScale = settings.durationSeconds / logRatio
            let amplitude = pow(10.0, settings.levelDBFS / 20.0)
            var sweep = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                let phase = 2.0 * Double.pi * settings.startFrequencyHz * timeScale * (exp(Double(i) / rate / timeScale) - 1.0)
                var envelope = 1.0
                if fadeFrames > 1, i < fadeFrames { envelope *= 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fadeFrames - 1)) }
                if fadeFrames > 1, i >= frames - fadeFrames {
                    envelope *= 0.5 - 0.5 * cos(Double.pi * Double(frames - 1 - i) / Double(fadeFrames - 1))
                }
                sweep[i] = Float(amplitude * envelope * sin(phase))
            }
            var inverse = [Float](repeating: 0, count: frames), peak = 0.0
            for i in 0..<frames {
                let value = Double(sweep[frames - 1 - i]) * exp(-(Double(i) / rate) * logRatio / settings.durationSeconds)
                inverse[i] = Float(value)
                peak = max(peak, abs(value))
            }
            let normalization = Float(1.0 / peak)
            for i in inverse.indices { inverse[i] *= normalization }
            assertClose(program.sweepSamples.map(Double.init), sweep.map(Double.init), tolerance: 1e-6, "sweep at \(rate)")
            assertClose(program.inverseFilter.map(Double.init), inverse.map(Double.init), tolerance: 1e-6, "inverse at \(rate)")
        }
    }

    // MARK: Scalars (G120) and the bandwidth relation

    func testScalarConversionsAndBandwidthQ() {
        for db in stride(from: -120.0, through: 24, by: 0.5) {
            assertNear(n60_measure_db_to_gain(db), pow(10, db / 20))
            assertNear(n60_measure_db_to_power(db), pow(10, db / 10))
            assertNear(n60_measure_power_to_db(pow(10, db / 10)), 10 * log10(pow(10, db / 10)))
        }
        XCTAssertEqual(n60_measure_power_to_db(0), -.infinity)
        for octaves in stride(from: 0.05, through: 4, by: 0.05) {
            let power = pow(2.0, octaves)
            assertNear(EqualizerAPOCodec.qFromBandwidthOctaves(octaves), sqrt(power) / (power - 1))
            XCTAssertEqual(EQValueParser.q(forOctaves: octaves) ?? .nan, pow(2, octaves / 2) / (pow(2, octaves) - 1),
                           accuracy: 1e-12)
        }
        XCTAssertEqual(EqualizerAPOCodec.qFromBandwidthOctaves(0), EqualizerAPOCodec.defaultQ)
        XCTAssertEqual(EqualizerAPOCodec.qFromBandwidthOctaves(.nan), EqualizerAPOCodec.defaultQ)
        XCTAssertNil(EQValueParser.q(forOctaves: -1))
        XCTAssertNil(EQValueParser.q(forOctaves: 17))
    }

    // MARK: G121

    func testDecodedBandsPerOctaveIsClamped() throws {
        for (stored, expected) in [(-3, 1), (0, 1), (6, 6), (1_000_000_000_000, 48)] {
            var criteria = RoomCorrectionPostApplyCriteria()
            criteria.bandsPerOctave = stored
            let data = try JSONEncoder().encode(criteria)
            let decoded = try JSONDecoder().decode(RoomCorrectionPostApplyCriteria.self, from: data)
            XCTAssertEqual(decoded.bandsPerOctave, expected, "stored \(stored)")
            XCTAssertEqual(decoded.lowHz, criteria.lowHz)
            XCTAssertEqual(decoded.analysisSeconds, criteria.analysisSeconds)
            XCTAssertFalse(decoded.centres(sampleRate: 48_000).isEmpty)
        }
    }

    func testInvalidStagedPathReportsInvalidImpulse() {
        for rate in rates {
            // A path whose window is too short and whose stage has no taps: the window check comes first.
            let path = RoomCorrectionPredictionPath(roomImpulse: [Float](repeating: 0.1, count: 8), arrivalFrames: 2,
                                                    stage: RoomCorrectionLaneStage(laneMask: 1, taps: []))
            XCTAssertThrowsError(try RoomCorrectionPostApplyVerifier.prediction(
                paths: [path], declaredLatencyFrames: 0, sampleRate: rate, criteria: RoomCorrectionPostApplyCriteria())) {
                XCTAssertEqual($0 as? RoomCorrectionPostApplyError, .invalidImpulse, "at \(rate)")
            }
        }
    }

    func testNaNBandFailsTheShapeCheck() {
        let criteria = RoomCorrectionPostApplyCriteria()
        let centres = criteria.centres(sampleRate: 48_000)
        let predicted = RoomCorrectionBandedResponse(centres: centres, magnitudeDB: centres.map { _ in 0 },
                                                     groupDelaySeconds: centres.map { _ in 0 })
        var measuredDB = centres.map { _ in 0.0 }
        measuredDB[3] = .nan
        let measured = RoomCorrectionBandedResponse(centres: centres, magnitudeDB: measuredDB,
                                                    groupDelaySeconds: centres.map { _ in 0 })
        let report = RoomCorrectionPostApplyVerifier.evaluate(designID: "d", sampleRate: 48_000, predicted: predicted,
                                                              measured: measured, criteria: criteria)
        XCTAssertNotEqual(report.outcome, .passed)
    }
}
