import XCTest
@testable import NotchSixty

/// E21 S15 part 3m (G118): the MIMO probe, verifier, planner, plant-model and controller shell maths moved to the core
/// (mimo ABI v5). Each test keeps the old Swift as a private reference and checks the core (through the app's own call
/// sites where they are reachable) against it at the standard rates. Measurement and design maths only: nothing here
/// arms, stages or plays a MIMO treatment.
final class MIMOShellMathsCoreParityTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let centres: [Double] = [25, 31.5, 40, 50, 63, 80, 100, 125, 160]

    private func assertClose(_ a: [Double], _ b: [Double], tolerance: Double = 1e-9, _ message: String,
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

    private func assertClose(_ a: [Float], _ b: [Float], tolerance: Double = 1e-6, _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        assertClose(a.map(Double.init), b.map(Double.init), tolerance: tolerance, message, file: file, line: line)
    }

    private func noise(_ count: Int, seed: UInt32) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: state) >> 8) / Float(1 << 23)
        }
    }

    /// A decaying 45 Hz + 90 Hz response with a little noise, arriving at `arrival` frames.
    private func room(rate: Double, frames: Int, arrival: Int, seed: UInt32 = 7) -> [Float] {
        let hiss = noise(frames, seed: seed)
        return (0..<frames).map { n in
            guard n >= arrival else { return hiss[n] * 1e-4 }
            let t = Double(n - arrival) / rate
            let tone = exp(-t / 0.12) * (sin(2 * .pi * 45 * t) + 0.5 * sin(2 * .pi * 90 * t + 0.3))
            return Float(tone) + hiss[n] * 1e-4
        }
    }

    private func lowRate(_ rate: Double) -> Double {
        var decimation: UInt32 = 0
        var low = 0.0
        XCTAssertEqual(n60_mimo_low_rate(rate, &decimation, &low), N60_MIMO_OK)
        return low
    }

    private func filterSet(rate: Double, sources: Int, taps: Int, tau: Double, seed: UInt32) -> MIMOTreatmentFilterSet {
        let raw = noise(sources * sources * taps, seed: seed)
        let shaped = raw.enumerated().map { index, v in Float(exp(-Double(index % taps) / 12)) * v * 0.3 }
        return MIMOTreatmentFilterSet(
            sampleRate: rate, lowRateHz: lowRate(rate), decimation: 1, sourceCount: sources, tapCount: taps, tauSeconds: tau,
            taps: shaped, solved: [], gridLowHz: 0, gridBins: 0)
    }

    func testVersionMatchesTheHeader() {
        // Tests compare against the header macro, never a literal (docs/ABI_NUMBERS.md).
        XCTAssertEqual(n60_mimo_abi_version(), UInt32(N60_MIMO_ABI_VERSION))
    }

    // MARK: Self-qualification evidence (SNR, excursion slope, predicted filters)

    func testBandSNRAndEffortSlopeMatchSwift() {
        for rate in rates {
            let low = lowRate(rate)
            let response = room(rate: low, frames: Int(1.2 * low), arrival: Int(0.01 * low))
            let core = MIMOTreatmentSelfQualificationEvidenceBuilder.thirdOctaveSNRDB(response, lowRateHz: low, centres: centres)
            let reference = Self.referenceSNR(response, lowRateHz: low, centres: centres)
            XCTAssertNotNil(core, "\(rate)")
            assertClose(core ?? [], reference ?? [], "snr \(rate)")
            XCTAssertNil(MIMOTreatmentSelfQualificationEvidenceBuilder.thirdOctaveSNRDB(
                Array(response.prefix(Int(0.2 * low))), lowRateHz: low, centres: centres), "short \(rate)")

            let filters = filterSet(rate: rate, sources: 3, taps: 48, tau: 0.004, seed: UInt32(rate) & 0xffff)
            for source in 0..<3 {
                for limit in [25.0, 40.0, 63.0] {
                    let core = MIMOTreatmentSelfQualificationEvidenceBuilder.effortSlopeDBPerOctave(filters, source: source, limitHz: limit)
                    assertClose([core], [Self.referenceSlope(filters, source: source, limitHz: limit)], "slope \(rate)")
                }
            }
        }
    }

    func testSourceFiltersMatchSwiftConvolution() throws {
        for rate in rates {
            let filters = filterSet(rate: rate, sources: 3, taps: 40, tau: 0.003, seed: 11)
            let feeds = (0..<3).map { Array(noise(30 + 20 * $0, seed: UInt32(3 + $0))) }
            let all = try MIMOTreatmentController.sourceFilters(filters: filters, lowFeeds: feeds, solo: nil, withDelta: true)
            for (core, reference) in zip(all, Self.referencePredicted(filters, low: feeds)) {
                assertClose(core, reference, tolerance: 1e-7, "all \(rate)")
            }
            for r in 0..<3 {
                for withDelta in [false, true] {
                    let core = try MIMOTreatmentController.sourceFilters(filters: filters, lowFeeds: feeds, solo: r, withDelta: withDelta)
                    for (c, reference) in zip(core, Self.referenceSolo(filters, low: feeds, solo: r, withDelta: withDelta)) {
                        assertClose(c, reference, tolerance: 1e-7, "solo \(r) \(rate)")
                    }
                }
            }
        }
    }

    // MARK: Probe levels and capture

    func testThirdOctaveLevelsAndCaptureMatchSwift() {
        let bands = MIMOTreatmentProbeLimits.bandCentersHz
        for rate in rates {
            let low = lowRate(rate)
            let response = room(rate: low, frames: Int(1.5 * low), arrival: 5)
            var levels = [Double](repeating: 0, count: bands.count)
            XCTAssertEqual(n60_mimo_third_octave_levels_db(
                response, UInt64(response.count), low, bands, UInt32(bands.count), &levels), N60_MIMO_OK)
            assertClose(levels, Self.referenceLevels(response, rate: low, bands: bands) ?? [], "levels \(rate)")

            let frames = Int(2.5 * rate)
            let circular = room(rate: rate, frames: frames, arrival: Int(0.05 * rate), seed: 5)
            let recording = noise(frames, seed: 9).map { $0 * 0.3 }
            let excitation = frames / 2
            let gain: Float = 0.37
            var kept = [Float](repeating: 0, count: frames)
            var info = n60_mimo_probe_capture()
            XCTAssertEqual(n60_mimo_probe_capture_response(
                circular, UInt64(frames), recording, UInt64(frames), UInt64(excitation), gain, rate, 0.005, 0.5,
                &kept, UInt64(frames), &info), N60_MIMO_OK)
            let reference = Self.referenceCapture(circular, recording: recording, excitationCount: excitation, gain: gain, rate: rate)
            XCTAssertEqual(Array(kept.prefix(Int(info.count))), reference?.response, "capture \(rate)")
            assertClose([info.direct_arrival_seconds, info.estimated_snr_db, info.capture_peak_dbfs],
                        [reference?.arrival ?? .nan, reference?.snr ?? .nan, reference?.peakDBFS ?? .nan], "quality \(rate)")
            XCTAssertEqual(info.clipped != 0, reference?.clipped)
        }
        assertClose([n60_mimo_probe_sweep_level_db(-12, SignalGeneratorSettings.hardCeilingDB)],
                    [min(-12 - 20 * log10(2.0.squareRoot()), SignalGeneratorSettings.hardCeilingDB)], "sweep level")
        XCTAssertEqual(n60_mimo_probe_peak_gain(-18), Float(pow(10.0, -18 / 20.0) * 2.0.squareRoot()))
    }

    // MARK: Decay verifier

    func testDecayJudgeMatchesSwift() {
        let before: [Double] = [0.42, 0.51, .nan, 0.38, 0.33, 0.6, 0.47]
        let after: [Double] = [0.30, 0.55, 0.2, .nan, 0.21, 0.31, 0.29]
        let pairs: [UInt32] = [3, 4]
        var ratios = [Double](repeating: 0, count: 7)
        var comparable = [UInt32](repeating: 0, count: 2)
        var median = 0.0
        XCTAssertEqual(n60_mimo_decay_judge(before, after, pairs, 2, &ratios, &comparable, &median), N60_MIMO_OK)
        var improvements: [Double] = [], expectedRatios: [Double] = []
        for (b, a) in zip(before, after) {
            guard !b.isNaN, !a.isNaN, b > 0 else { expectedRatios.append(.nan); continue }
            expectedRatios.append(a / b)
            improvements.append(1 - a / b)
        }
        assertClose(ratios, expectedRatios, tolerance: 1e-12, "ratios")
        XCTAssertEqual(comparable, [2, 3])
        assertClose([median], [Self.referenceMedian(improvements) ?? .nan], tolerance: 1e-12, "median")
        let differences = zip(before, after).compactMap { x, y -> Double? in
            guard !x.isNaN, !y.isNaN, x > 0 else { return nil }
            return abs(y - x) / x
        }
        assertClose([n60_mimo_decay_disagreement(before, after, 7)], [Self.referenceMedian(differences) ?? .nan], tolerance: 1e-12,
                    "disagreement")
    }

    // MARK: Planner, plant model, controller, row bounds

    func testPlannerAndPlantHelpersMatchSwift() {
        for rate in rates {
            let capture = room(rate: rate, frames: Int(0.4 * rate), arrival: Int(0.003 * rate))
            for hz in [12.0, 31.5, 80, 149] {
                assertClose([MIMORoutedTreatmentPlanner.magnitudeDB(capture, hz: hz, sampleRate: rate)],
                            [Self.referenceMagnitude(capture, hz: hz, rate: rate)], tolerance: 1e-12, "magnitude \(rate)")
            }
            assertClose(MIMORoutedTreatmentPlanner.grid(from: 20, to: 150, perOctave: 12),
                        Self.referenceGrid(20, 150, 12), tolerance: 1e-12, "grid")
            assertClose([MIMORoutedTreatmentPlanner.maximumGainDB(capture, lowHz: 20, highHz: 150, sampleRate: rate)],
                        [Self.referenceGrid(20, 150, 12).map { Self.referenceMagnitude(capture, hz: $0, rate: rate) }.max()!],
                        tolerance: 1e-12, "max gain")
            assertClose([MIMORoutedTreatmentPlanner.minusTenDBPoint(of: capture, sampleRate: rate)],
                        [Self.referenceMinusTen(capture, rate: rate)], tolerance: 1e-12, "-10 dB \(rate)")

            let plant = capture + [Float](repeating: 0, count: 100)
            XCTAssertEqual(MIMOUnroutedPlantModel.trimmed(plant), Self.referenceTrimmed(plant))
            XCTAssertEqual(MIMOUnroutedPlantModel.trimmed([0, 0]), [0])
            let peak = plant.map { abs($0) }.max()!
            let index = plant.firstIndex { abs($0) >= peak * 0.1 }!
            XCTAssertEqual(MIMOUnroutedPlantModel.arrivalSeconds(of: plant, sampleRate: rate), Double(index) / rate)

            let ir = Array(capture.prefix(Int(0.2 * rate)))
            let response = MIMOTreatmentController.transferFunction(of: ir, sampleRate: rate)
            let reference = Self.referenceTransfer(ir, rate: rate, points: 96)
            assertClose(response.frequenciesHz, reference.0, tolerance: 1e-12, "tf hz")
            assertClose(response.magnitudeDB, reference.1, tolerance: 1e-12, "tf dB \(rate)")

            let filters = filterSet(rate: rate, sources: 4, taps: 64, tau: 0.004, seed: 21)
            assertClose(UnifiedGraphMIMOStage.rowGainBounds(filters), Self.referenceRowBounds(filters), tolerance: 1e-6, "bounds \(rate)")
        }
        let input: [Float] = [0.1, -0.4, 0.9, 0.25]
        for factor in 1...4 {
            XCTAssertEqual(MIMOTreatmentController.upsample(input, by: factor), Self.referenceUpsample(input, by: factor))
            XCTAssertEqual(MIMOTreatmentController.analysisFactor(lowRateHz: 8_000 / Double(factor) - 1),
                           max(1, Int((8_000 / (8_000 / Double(factor) - 1)).rounded(.up))))
        }
        let parts: [[Float]] = [[1, 2, 3], [0.5], [0.25, 0.25, 0.25, 0.25]]
        XCTAssertEqual(MIMOTreatmentController.sum(parts), [1.75, 2.25, 3.25, 0.25])
        let values = [0.31, 0.22, 0.45, 0.19]
        XCTAssertEqual(n60_mimo_upper_median(values, 4), values.sorted()[2])
    }

    // MARK: Spatial verification

    func testSpatialVerificationMatchesSwift() throws {
        for rate in rates {
            let seats = [
                MultichannelCalibrationSeat(name: "A", weight: 1),
                MultichannelCalibrationSeat(name: "B", weight: 0.5),
                MultichannelCalibrationSeat(name: "C", weight: 2)
            ]
            let sources: [MultichannelCalibrationSource] = [.subwoofer(0), .subwoofer(1)]
            var baseline: [MultichannelCalibrationMeasurement] = []
            var treated: [MultichannelCalibrationMeasurement] = []
            var refBaseline: [[[Double]]] = [], refTreated: [[[Double]]] = []
            let frequencies = (0..<32).map { 20 * pow(150.0 / 20, Double($0) / 31) }
            for (s, source) in sources.enumerated() {
                var b: [[Double]] = [], t: [[Double]] = []
                for (k, seat) in seats.enumerated() {
                    let ir = room(rate: rate, frames: Int(0.25 * rate), arrival: 3 + 5 * k + s, seed: UInt32(10 + k + 3 * s))
                    let flatter = ir.enumerated().map { $0.offset < 3 + 5 * k + s + 20 ? $0.element : $0.element * 0.6 }
                    let before = MIMOTreatmentController.transferFunction(of: ir, sampleRate: rate)
                    let after = MIMOTreatmentController.transferFunction(of: flatter, sampleRate: rate)
                    baseline.append(Self.measurement(seat: seat, source: source, response: before, rate: rate))
                    treated.append(Self.measurement(seat: seat, source: source, response: after, rate: rate))
                    b.append(frequencies.map { Self.referenceInterp(before, $0) })
                    t.append(frequencies.map { Self.referenceInterp(after, $0) })
                }
                refBaseline.append(b)
                refTreated.append(t)
            }
            let configuration = MIMORoomTreatmentVerificationConfiguration(
                minimumFrequencyHz: 20, maximumFrequencyHz: 150, frequencyCount: 32,
                minimumSpatialRMSErrorImprovementDB: 0, maximumAbsoluteMeanLevelShiftDB: 100,
                maximumWorstSeatErrorIncreaseDB: 100, maximumPerSourceSpatialRMSErrorDegradationDB: 100,
                maximumTreatedSpatialRMSErrorDB: 100)
            let report = try MIMORoomTreatmentVerifier().verify(
                sources: sources, seats: seats, baselineMeasurements: baseline, treatedMeasurements: treated,
                sampleRate: rate, configuration: configuration)
            let expected = Self.referenceSpatial(refBaseline, refTreated, weights: seats.map(\.weight))
            assertClose(report.frequenciesHz, frequencies, tolerance: 1e-12, "grid")
            for (s, sourceReport) in report.sourceReports.enumerated() {
                assertClose([sourceReport.baselineSpatialRMSErrorDB, sourceReport.treatedSpatialRMSErrorDB,
                             sourceReport.maximumAbsoluteMeanLevelShiftDB, sourceReport.worstSeatErrorIncreaseDB],
                            expected.perSource[s], tolerance: 1e-12, "source \(s) \(rate)")
            }
            assertClose([report.baselineSpatialRMSErrorDB, report.treatedSpatialRMSErrorDB,
                         report.maximumAbsoluteMeanLevelShiftDB, report.worstSeatErrorIncreaseDB],
                        expected.aggregate, tolerance: 1e-12, "aggregate \(rate)")
        }
    }

    private static func measurement(
        seat: MultichannelCalibrationSeat, source: MultichannelCalibrationSource, response: RoomCorrectionFrequencyResponse,
        rate: Double
    ) -> MultichannelCalibrationMeasurement {
        MultichannelCalibrationMeasurement(
            seatID: seat.id, source: source, sampleRate: rate,
            channel: RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: 1_700_000_000), rawCapture: [0], impulseResponse: [1],
                transferFunction: response, quality: RoomCorrectionMeasurementQuality()))
    }

    // MARK: References (the Swift as it was before mimo v5)

    private static func referenceSNR(_ low: [Float], lowRateHz: Double, centres: [Double]) -> [Double]? {
        let tail = max(Int(Double(low.count) * 0.25), 1)
        guard Double(tail) / lowRateHz >= 0.08, !centres.isEmpty else { return nil }
        let signalEnd = min(low.count - tail, max(1, Int(0.3 * lowRateHz)))
        var out: [Double] = []
        for centre in centres {
            guard centre < 0.45 * lowRateHz else { return nil }
            let w0 = 2 * Double.pi * centre / lowRateHz
            let alpha = sin(w0) * sinh(log(2.0) / 2 * (1.0 / 3.0) * w0 / sin(w0))
            let a0 = 1 + alpha
            let b0 = alpha / a0, b2 = -alpha / a0
            let a1 = -2 * cos(w0) / a0, a2 = (1 - alpha) / a0
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0, peak = 0.0, noise = 0.0
            let tailStart = low.count - tail
            for (n, sample) in low.enumerated() {
                let x = Double(sample)
                let y = b0 * x + b2 * x2 - a1 * y1 - a2 * y2
                x2 = x1; x1 = x; y2 = y1; y1 = y
                if n < signalEnd { peak = max(peak, abs(y)) }
                if n >= tailStart { noise += y * y }
            }
            let rms = (noise / Double(tail)).squareRoot()
            guard peak > 0 else { out.append(0); continue }
            out.append(rms > 0 ? 20 * log10(peak / rms) : 200)
        }
        return out
    }

    private static func referenceSlope(_ filters: MIMOTreatmentFilterSet, source: Int, limitHz: Double) -> Double {
        func power(_ centreHz: Double) -> Double {
            var total = 0.0
            for k in -2...2 {
                let hz = centreHz * pow(2, Double(k) / 12)
                let w = 2 * Double.pi * hz / filters.lowRateHz
                guard hz < 0.5 * filters.lowRateHz else { continue }
                for feed in 0..<filters.sourceCount {
                    let base = (source * filters.sourceCount + feed) * filters.tapCount
                    var re = 0.0, im = 0.0
                    for t in 0..<filters.tapCount {
                        let tap = Double(filters.taps[base + t])
                        if tap == 0 { continue }
                        re += tap * cos(w * Double(t))
                        im -= tap * sin(w * Double(t))
                    }
                    total += re * re + im * im
                }
            }
            return total / 5
        }
        let reference = power(limitHz)
        guard reference > 1e-14 else { return 120 }
        var slope = Double.infinity
        for octaves in 1...3 {
            let below = power(limitHz / pow(2, Double(octaves)))
            slope = min(slope, 10 * log10(reference / max(below, 1e-18)) / Double(octaves))
        }
        return slope
    }

    private static func referencePredicted(_ filters: MIMOTreatmentFilterSet, low: [[Float]]) -> [[Float]] {
        let sources = filters.sourceCount, taps = filters.tapCount
        let tauIndex = Int((filters.tauSeconds * filters.lowRateHz).rounded())
        return (0..<sources).map { s in
            var f = [Float](repeating: 0, count: max(taps, tauIndex + 1) + 256)
            for (t, v) in low[s].enumerated() { f[tauIndex + t] += v }
            for r in 0..<sources {
                let base = (s * sources + r) * taps
                for t in 0..<taps {
                    let e = filters.taps[base + t]
                    if e == 0 { continue }
                    for (k, v) in low[r].enumerated() { f[t + k] += e * v }
                }
            }
            return f
        }
    }

    private static func referenceSolo(_ filters: MIMOTreatmentFilterSet, low: [[Float]], solo r: Int, withDelta: Bool) -> [[Float]] {
        let tauIndex = Int((filters.tauSeconds * filters.lowRateHz).rounded())
        return (0..<filters.sourceCount).map { s in
            var f = [Float](repeating: 0, count: max(filters.tapCount, tauIndex + 1) + 256)
            if s == r { for (t, v) in low[r].enumerated() { f[tauIndex + t] += v } }
            if withDelta {
                let base = (s * filters.sourceCount + r) * filters.tapCount
                for t in 0..<filters.tapCount {
                    let e = filters.taps[base + t]
                    if e == 0 { continue }
                    for (k, v) in low[r].enumerated() { f[t + k] += e * v }
                }
            }
            return f
        }
    }

    private static func referenceLevels(_ decimated: [Float], rate: Double, bands: [Double]) -> [Double]? {
        let x = decimated.prefix(Int(rate)).map(Double.init)
        var levels: [Double] = []
        for center in bands {
            var power = 0.0
            for k in -2...2 {
                let w = 2 * Double.pi * center * pow(2, Double(k) / 12) / rate
                let c = 2 * cos(w)
                var s1 = 0.0, s2 = 0.0
                for v in x {
                    let s0 = v + c * s1 - s2
                    s2 = s1
                    s1 = s0
                }
                power += s1 * s1 + s2 * s2 - c * s1 * s2
            }
            power /= 5
            guard power > 0, power.isFinite else { return nil }
            levels.append(10 * log10(power))
        }
        return levels
    }

    private static func referenceCapture(
        _ circular: [Float], recording: [Float], excitationCount: Int, gain: Float, rate: Double
    ) -> (response: [Float], arrival: Double, snr: Double, peakDBFS: Double, clipped: Bool)? {
        let searchEnd = min(circular.count, max(1, recording.count - excitationCount / 2))
        var peakIndex = 0
        var peak: Float = 0
        for index in 0..<searchEnd where abs(circular[index]) > peak {
            peak = abs(circular[index])
            peakIndex = index
        }
        var floorSum = 0.0
        let floorStart = min(circular.count, peakIndex + Int(rate * 0.8))
        let floorEnd = min(searchEnd, floorStart + Int(rate * 0.5))
        if floorEnd > floorStart { for index in floorStart..<floorEnd { floorSum += Double(circular[index]) * Double(circular[index]) } }
        let floorRMS = floorEnd > floorStart ? (floorSum / Double(floorEnd - floorStart)).squareRoot() : 0
        guard peak > 0, Double(peak) > 4 * floorRMS else { return nil }
        let lead = Int((0.005 * rate).rounded())
        let start = max(0, peakIndex - lead)
        let end = min(circular.count, peakIndex + Int((0.5 * rate).rounded()))
        let scale = 1 / gain
        let capturePeak = Double(recording.map { abs($0) }.max() ?? 0)
        return (circular[start..<end].map { $0 * scale }, Double(peakIndex - start) / rate,
                floorRMS > 0 ? 20 * log10(Double(peak) / floorRMS) : .nan, capturePeak > 0 ? 20 * log10(capturePeak) : .nan,
                capturePeak >= 0.99)
    }

    private static func referenceMedian(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    private static func referenceMagnitude(_ response: [Float], hz: Double, rate: Double) -> Double {
        guard !response.isEmpty else { return -200 }
        let w = 2 * Double.pi * hz / rate
        let c = cos(w), s = sin(w)
        var re = 0.0, im = 0.0, pr = 1.0, pi = 0.0
        for sample in response {
            let x = Double(sample)
            re += x * pr
            im -= x * pi
            let next = pr * c - pi * s
            pi = pr * s + pi * c
            pr = next
        }
        return 20 * log10(max(1e-10, (re * re + im * im).squareRoot()))
    }

    private static func referenceGrid(_ low: Double, _ high: Double, _ perOctave: Double) -> [Double] {
        guard high > low, low > 0 else { return [low] }
        let count = max(2, Int((log2(high / low) * perOctave).rounded(.up)) + 1)
        return (0..<count).map { low * pow(high / low, Double($0) / Double(count - 1)) }
    }

    private static func referenceMinusTen(_ capture: [Float], rate: Double) -> Double {
        let reference = referenceGrid(80, 150, 6).map { referenceMagnitude(capture, hz: $0, rate: rate) }.sorted()
        let level = reference[reference.count / 2] - 10
        var previous: (hz: Double, db: Double)?
        for hz in referenceGrid(10, 80, 12).reversed() {
            let db = referenceMagnitude(capture, hz: hz, rate: rate)
            if db < level {
                guard let previous else { return hz }
                let t = (previous.db - level) / max(1e-9, previous.db - db)
                return previous.hz * pow(hz / previous.hz, min(max(t, 0), 1))
            }
            previous = (hz, db)
        }
        return 0
    }

    private static func referenceTrimmed(_ response: [Float]) -> [Float] {
        let peak = response.map { abs($0) }.max() ?? 0
        guard peak > 0 else { return [0] }
        var end = response.count
        while end > 1, abs(response[end - 1]) < peak * 1e-6 { end -= 1 }
        return Array(response[..<end])
    }

    private static func referenceTransfer(_ ir: [Float], rate: Double, points: Int) -> ([Double], [Double]) {
        var frequencies: [Double] = [], magnitudes: [Double] = []
        for index in 0..<points {
            let hz = 10 * pow(20.0, Double(index) / Double(points - 1))
            let step = 2 * Double.pi * hz / rate
            let rotateRe = cos(step), rotateIm = -sin(step)
            var re = 0.0, im = 0.0, phaseRe = 1.0, phaseIm = 0.0
            for sample in ir {
                let x = Double(sample)
                re += x * phaseRe
                im += x * phaseIm
                let nextRe = phaseRe * rotateRe - phaseIm * rotateIm
                phaseIm = phaseRe * rotateIm + phaseIm * rotateRe
                phaseRe = nextRe
            }
            frequencies.append(hz)
            magnitudes.append(20 * log10(max((re * re + im * im).squareRoot(), 1e-12)))
        }
        return (frequencies, magnitudes)
    }

    /// The old bound, with a direct DFT standing in for the (now core) power spectrum: |E_st(f)| peak over the 8192-point bins.
    private static func referenceRowBounds(_ filters: MIMOTreatmentFilterSet) -> [Float] {
        let n = 8192, sources = filters.sourceCount, taps = filters.tapCount
        return (0..<sources).map { s in
            var sumSquares: Float = 0
            for t in 0..<sources {
                let base = (s * sources + t) * taps
                var best = 0.0
                for bin in 0...(n / 2) {
                    let w = 2 * Double.pi * Double(bin) / Double(n)
                    var re = 0.0, im = 0.0
                    for i in 0..<taps {
                        re += Double(filters.taps[base + i]) * cos(w * Double(i))
                        im -= Double(filters.taps[base + i]) * sin(w * Double(i))
                    }
                    best = max(best, re * re + im * im)
                }
                let peak = Float(best).squareRoot()
                sumSquares += peak * peak
            }
            return max(1e-4, sumSquares.squareRoot())
        }
    }

    private static func referenceUpsample(_ input: [Float], by factor: Int) -> [Float] {
        guard factor > 1, input.count > 1 else { return input }
        var out = [Float](repeating: 0, count: (input.count - 1) * factor + 1)
        for i in 0..<(input.count - 1) {
            for k in 0..<factor { out[i * factor + k] = input[i] + (input[i + 1] - input[i]) * Float(k) / Float(factor) }
        }
        out[out.count - 1] = input[input.count - 1]
        return out
    }

    private static func referenceInterp(_ response: RoomCorrectionFrequencyResponse, _ frequency: Double) -> Double {
        let f = response.frequenciesHz, v = response.magnitudeDB
        if frequency <= f[0] { return v[0] }
        if frequency >= f[f.count - 1] { return v[v.count - 1] }
        var lower = 0, upper = f.count - 1
        while upper - lower > 1 {
            let mid = (lower + upper) / 2
            if f[mid] <= frequency { lower = mid } else { upper = mid }
        }
        return v[lower] + (v[upper] - v[lower]) * log(frequency / f[lower]) / log(f[upper] / f[lower])
    }

    /// The old weighted-mean / spatial-RMS loop. Levels are `[source][seat][frequency]`; returns
    /// (baseline RMS, treated RMS, max mean shift, worst seat increase) per source and over all.
    private static func referenceSpatial(
        _ baseline: [[[Double]]], _ treated: [[[Double]]], weights: [Double]
    ) -> (perSource: [[Double]], aggregate: [Double]) {
        let total = weights.reduce(0, +)
        var aggB = 0.0, aggT = 0.0, aggN = 0, gShift = 0.0, gWorst = 0.0
        var perSource: [[Double]] = []
        for s in baseline.indices {
            var sb = 0.0, st = 0.0, n = 0, shift = 0.0, worst = 0.0
            for f in baseline[s][0].indices {
                let b = baseline[s].map { $0[f] }, t = treated[s].map { $0[f] }
                let bm = zip(weights, b).reduce(0.0) { $0 + $1.0 * $1.1 } / total
                let tm = zip(weights, t).reduce(0.0) { $0 + $1.0 * $1.1 } / total
                shift = max(shift, abs(tm - bm))
                gShift = max(gShift, abs(tm - bm))
                for k in weights.indices {
                    let w = weights[k] / total
                    let be = b[k] - bm, te = t[k] - tm
                    let increase = abs(t[k] - bm) - abs(be)
                    sb += w * be * be
                    st += w * te * te
                    aggB += w * be * be
                    aggT += w * te * te
                    worst = max(worst, increase)
                    gWorst = max(gWorst, increase)
                }
                n += 1
                aggN += 1
            }
            perSource.append([sqrt(sb / Double(max(n, 1))), sqrt(st / Double(max(n, 1))), shift, worst])
        }
        return (perSource, [sqrt(aggB / Double(max(aggN, 1))), sqrt(aggT / Double(max(aggN, 1))), gShift, gWorst])
    }
}
