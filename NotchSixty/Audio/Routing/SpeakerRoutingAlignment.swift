import Foundation

// E8 S15: delay, polarity and level for the ways of one speaker from their per-driver Lab captures (A2b, A2c), with a
// predicted acoustic sum and a verify step. Control plane only; nothing here runs in an audio callback. The maths is
// `n60_xover_align_*` in the core (`CrossoverCoreAlignment.swift`); this file chains it across a speaker's crossovers,
// reads the captures and states the refusals.

/// Why a speaker cannot be aligned now. Every case names its reason; the planner never guesses.
enum SpeakerRoutingAlignmentRefusal: Error, Equatable, LocalizedError {
    case needsTwoWays
    case noCrossoverCorner(lower: String, upper: String)
    case notMeasured(String)
    case staleCapture(String)
    case unusableCapture(String, String)
    case sampleRateMismatch
    case delayTooLong(String)
    case trimOutOfRange(String)
    case pair(lower: String, upper: String, CrossoverCore.AlignmentError)

    var errorDescription: String? {
        switch self {
        case .needsTwoWays:
            return "Alignment needs a speaker with at least two ways."
        case .noCrossoverCorner(let lower, let upper):
            return "\(lower) and \(upper) have no crossover corner between them (set a low-pass on one or a high-pass on the other)."
        case .notMeasured(let way):
            return "\(way) has not been measured. Measure each driver in the Lab (Per-driver measurement) first."
        case .staleCapture(let way):
            return "\(way) was changed after its measurement (filters, EQ, trim, polarity or delay). Measure it again."
        case .unusableCapture(let way, let reason):
            return "The measurement of \(way) cannot be used: \(reason)"
        case .sampleRateMismatch:
            return "The driver measurements were made at different sample rates. Measure them again at one rate."
        case .delayTooLong(let way):
            return "Aligning \(way) would need more than \(Int(SpeakerRoutingAlignmentPlanner.maximumDelayMilliseconds)) ms of delay."
        case .trimOutOfRange(let way):
            return "Aligning \(way) would push its trim outside the allowed range."
        case .pair(let lower, let upper, let error):
            return "\(lower) and \(upper): \(error.errorDescription ?? "the pair could not be aligned.")"
        }
    }
}

/// A way's correction values, before or after an alignment.
struct SpeakerRoutingAlignmentValues: Equatable, Sendable {
    var delayMilliseconds: Double
    var trimDB: Double
    var polarityInverted: Bool

    init(_ way: RoutedWay) {
        delayMilliseconds = way.delayMilliseconds
        trimDB = way.trimDB
        polarityInverted = way.polarityInverted
    }

    init(delayMilliseconds: Double, trimDB: Double, polarityInverted: Bool) {
        self.delayMilliseconds = delayMilliseconds
        self.trimDB = trimDB
        self.polarityInverted = polarityInverted
    }
}

/// One way's measured response, with what the way looked like when it was captured.
struct SpeakerRoutingAlignmentMeasurement: Equatable, Sendable {
    var wayID: UUID
    var response: CrossoverCore.AlignmentResponse
    var sampleRate: Double
    /// E37 S4c: the device the way played from and the measurement aggregate's reference (clock) device for that capture.
    /// nil when unknown (a capture from before S4c has no reference).
    var deviceUID: String? = nil
    var aggregateReferenceUID: String? = nil
}

struct SpeakerRoutingAlignmentPlan: Equatable, Sendable {
    struct WayChange: Equatable, Sendable {
        var wayID: UUID
        var name: String
        var before: SpeakerRoutingAlignmentValues
        var after: SpeakerRoutingAlignmentValues
        /// True when the suggestion moves a value by more than the measurement can resolve (0.005 ms, 0.05 dB).
        var changes: Bool {
            before.polarityInverted != after.polarityInverted
                || abs(before.delayMilliseconds - after.delayMilliseconds) > 0.005
                || abs(before.trimDB - after.trimDB) > 0.05
        }
    }

    struct Crossover: Equatable, Sendable {
        var lowerWayID: UUID
        var upperWayID: UUID
        var lowerName: String
        var upperName: String
        var cornerHz: Double
        var suggestion: CrossoverCore.AlignmentSuggestion
        /// Predicted sum of the two measured drivers: as installed today (before) and after the suggestion (after).
        var gridHz: [Double]
        var beforeDB: [Double]
        var beforePhaseRadians: [Double]
        var afterDB: [Double]
        var afterPhaseRadians: [Double]
        /// The electrical target (installed filters summed, aligned), level-matched to `afterDB` over the corner octave.
        var targetDB: [Double]
        var maxDeviationFromTargetDB: Double
    }

    var speakerID: UUID
    var sampleRate: Double
    var changes: [WayChange]
    var crossovers: [Crossover]
    var warnings: [String]
    /// E37 S4c: seconds removed from each shifted way's arrival (the aggregate offset of its device); empty when no way
    /// needed a shift or the correction is off.
    var aggregateShiftsSeconds: [UUID: Double] = [:]
    var changesAnything: Bool { changes.contains { $0.changes } }
}

struct SpeakerRoutingAlignmentPlanner: Sendable {
    static let maximumDelayMilliseconds = 50.0
    /// The core's default delay search limit (`n60_xover_align_params.max_delay_seconds` 0 means 5 ms).
    static let searchLimitSeconds = 0.005
    static let minimumSNRDB = 20.0
    static let trimRangeDB = -60.0...24.0

    /// E37 S4c: the measured aggregate offsets. When set (`e37.clock-sync` on), a way captured on a device other than the
    /// aggregate's reference is shifted by that device's offset before design, and a way with no record is named in the
    /// plan's warnings. nil keeps the planner exactly as before.
    var aggregateOffsets: DeviceOffsetTable? = nil

    /// Ways in crossover order: lowest high-pass corner first (a way with none is the lowest).
    static func orderedWays(_ speaker: RoutedSpeaker) -> [RoutedWay] {
        speaker.ways.sorted {
            ($0.highPass?.cornerHz ?? 0, $0.lowPass?.cornerHz ?? .infinity)
                < ($1.highPass?.cornerHz ?? 0, $1.lowPass?.cornerHz ?? .infinity)
        }
    }

    static func displayName(_ way: RoutedWay) -> String { way.name.isEmpty ? "Driver" : way.name }

    /// The corner between two adjacent ways (geometric mean when both name one).
    static func corner(lower: RoutedWay, upper: RoutedWay) -> Double? {
        switch (lower.lowPass?.cornerHz, upper.highPass?.cornerHz) {
        case let (low?, high?): return (low * high).squareRoot()
        case let (low?, nil): return low
        case let (nil, high?): return high
        default: return nil
        }
    }

    // MARK: Reading the Lab captures

    /// The newest usable per-driver capture of every way of `speaker`, newest session first.
    func measurements(
        speaker: RoutedSpeaker, sessions: [SpeakerMeasurementLabSession]
    ) throws -> [UUID: SpeakerRoutingAlignmentMeasurement] {
        var found: [UUID: SpeakerRoutingAlignmentMeasurement] = [:]
        for way in speaker.ways {
            found[way.id] = try measurement(way: way, sessions: sessions)
        }
        return found
    }

    func measurement(
        way: RoutedWay, sessions: [SpeakerMeasurementLabSession]
    ) throws -> SpeakerRoutingAlignmentMeasurement {
        let name = Self.displayName(way)
        var newest: (SpeakerMeasurementLabCapture, Date)?
        for session in sessions {
            let ids = Set(session.protocols.filter { $0.sweptWayID == way.id }.map(\.id))
            for capture in session.captures where ids.contains(capture.protocolID) {
                guard let provenance = capture.routedWayProvenance, provenance.validates(wayID: way.id) else { continue }
                if newest == nil || capture.capturedAt > newest!.1 { newest = (capture, capture.capturedAt) }
            }
        }
        guard let capture = newest?.0, let provenance = capture.routedWayProvenance else {
            throw SpeakerRoutingAlignmentRefusal.notMeasured(name)
        }
        let then = provenance.way
        guard then.delayMilliseconds == way.delayMilliseconds, then.trimDB == way.trimDB,
              then.polarityInverted == way.polarityInverted, then.highPass == way.highPass, then.lowPass == way.lowPass,
              then.eq == way.eq, then.realisation == way.realisation,
              then.linkwitz == way.linkwitz, then.linearisation == way.linearisation,
              then.importedFIR == way.importedFIR else {
            throw SpeakerRoutingAlignmentRefusal.staleCapture(name)
        }
        let quality = capture.quality
        func unusable(_ reason: String) -> SpeakerRoutingAlignmentRefusal { .unusableCapture(name, reason) }
        guard !quality.clipped else { throw unusable("the measurement clipped.") }
        guard quality.sweepComplete else { throw unusable("the sweep did not finish.") }
        guard let snr = quality.estimatedSNRDB, snr >= Self.minimumSNRDB else {
            throw unusable("the signal was less than \(Int(Self.minimumSNRDB)) dB above the noise (measured \(quality.estimatedSNRDB.map { String(format: "%.0f dB", $0) } ?? "unknown")).")
        }
        guard let arrival = quality.directArrivalSeconds, arrival.isFinite, arrival >= 0 else {
            throw unusable("its arrival time could not be found.")
        }
        let tf = capture.transferFunction
        guard let phase = tf.phaseRadians, phase.count == tf.frequenciesHz.count,
              tf.magnitudeDB.count == tf.frequenciesHz.count else {
            throw unusable("it has no phase.")
        }
        let low = quality.usableLowHz ?? 0, high = quality.usableHighHz ?? .infinity
        let keep = tf.frequenciesHz.indices.filter { tf.frequenciesHz[$0] >= low && tf.frequenciesHz[$0] <= high }
        guard keep.count >= 16 else { throw unusable("too few usable frequency points.") }
        return SpeakerRoutingAlignmentMeasurement(
            wayID: way.id,
            response: CrossoverCore.AlignmentResponse(
                frequenciesHz: keep.map { tf.frequenciesHz[$0] }, magnitudeDB: keep.map { tf.magnitudeDB[$0] },
                phaseRadians: keep.map { phase[$0] }, arrivalSeconds: arrival),
            sampleRate: capture.sampleRate, deviceUID: provenance.physicalDestination.deviceUID,
            aggregateReferenceUID: provenance.aggregateReferenceUID)
    }

    /// E37 S4c: shifts each way captured on a non-reference device by the aggregate offset stored for it. Only when the
    /// speaker's ways play from more than one device (on one device the shifts would cancel). Returns the shifted
    /// measurements, the shift per way and the ways that need one but have no record.
    func correctingAggregateOffsets(
        ways: [RoutedWay], measurements: [UUID: SpeakerRoutingAlignmentMeasurement]
    ) -> (measurements: [UUID: SpeakerRoutingAlignmentMeasurement], shifts: [UUID: Double], missing: [UUID]) {
        guard let table = aggregateOffsets else { return (measurements, [:], []) }
        let device = { (way: RoutedWay) in measurements[way.id]?.deviceUID ?? way.endpoint.deviceUID }
        guard Set(ways.map(device)).count > 1 else { return (measurements, [:], []) }
        var out = measurements
        var shifts: [UUID: Double] = [:]
        var missing: [UUID] = []
        for way in ways {
            guard var m = out[way.id] else { continue }
            let uid = device(way)
            guard let reference = m.aggregateReferenceUID,
                  let offset = table.aggregateOffsetSeconds(referenceUID: reference, deviceUID: uid, sampleRate: m.sampleRate) else {
                missing.append(way.id)
                continue
            }
            guard offset != 0 else { continue }
            m.response.arrivalSeconds -= offset
            out[way.id] = m
            shifts[way.id] = offset
        }
        return (out, shifts, missing)
    }

    // MARK: The plan

    func plan(
        speaker: RoutedSpeaker, sessions: [SpeakerMeasurementLabSession]
    ) throws -> SpeakerRoutingAlignmentPlan {
        guard speaker.ways.count >= 2 else { throw SpeakerRoutingAlignmentRefusal.needsTwoWays }
        return try plan(speaker: speaker, measurements: measurements(speaker: speaker, sessions: sessions))
    }

    func plan(
        speaker: RoutedSpeaker, measurements: [UUID: SpeakerRoutingAlignmentMeasurement]
    ) throws -> SpeakerRoutingAlignmentPlan {
        let ways = Self.orderedWays(speaker)
        guard ways.count >= 2 else { throw SpeakerRoutingAlignmentRefusal.needsTwoWays }
        let corrected = correctingAggregateOffsets(ways: ways, measurements: measurements)
        let measurements = corrected.measurements
        var originals: [CrossoverCore.AlignmentResponse] = []
        var rates = Set<Double>()
        for way in ways {
            guard let m = measurements[way.id] else {
                throw SpeakerRoutingAlignmentRefusal.notMeasured(Self.displayName(way))
            }
            originals.append(m.response)
            rates.insert(m.sampleRate)
        }
        guard rates.count == 1, let sampleRate = rates.first else { throw SpeakerRoutingAlignmentRefusal.sampleRateMismatch }

        var working = originals
        var delay = [Double](repeating: 0, count: ways.count)
        var trim = delay
        var inverted = [Bool](repeating: false, count: ways.count)
        var suggestions: [CrossoverCore.AlignmentSuggestion] = []
        var corners: [Double] = []
        var warnings: [String] = ways.filter { corrected.missing.contains($0.id) }.map(Self.displayName).map {
            "\($0) was measured through the measurement aggregate on another device, and that device's measured offset is "
                + "missing (or the measurement predates it). Measure the offset from the clock doctor, measure \($0) again, "
                + "then suggest again."
        }
        // Ways whose cross-device timing is measured: every way once the correction is on, less those with no record.
        let timed = aggregateOffsets == nil ? Set<UUID>() : Set(ways.map(\.id)).subtracting(corrected.missing)
        for k in 1..<ways.count {
            let lowerName = Self.displayName(ways[k - 1]), upperName = Self.displayName(ways[k])
            guard let cornerHz = Self.corner(lower: ways[k - 1], upper: ways[k]) else {
                throw SpeakerRoutingAlignmentRefusal.noCrossoverCorner(lower: lowerName, upper: upperName)
            }
            let suggestion: CrossoverCore.AlignmentSuggestion
            do {
                suggestion = try CrossoverCore.suggestAlignment(lower: working[k - 1], upper: working[k], cornerHz: cornerHz)
            } catch let error as CrossoverCore.AlignmentError {
                throw SpeakerRoutingAlignmentRefusal.pair(lower: lowerName, upper: upperName, error)
            }
            // A delay on the lower way moves every way below it too, so they stay aligned with it.
            if suggestion.delayLowerSeconds > 0 {
                for j in 0..<k {
                    working[j] = working[j].applying(delaySeconds: suggestion.delayLowerSeconds, trimDB: 0, invert: false)
                    delay[j] += suggestion.delayLowerSeconds
                }
            }
            working[k] = working[k].applying(
                delaySeconds: suggestion.delayUpperSeconds, trimDB: suggestion.trimUpperDB, invert: suggestion.invertUpper)
            delay[k] += suggestion.delayUpperSeconds
            trim[k] += suggestion.trimUpperDB
            if suggestion.invertUpper { inverted[k].toggle() }
            suggestions.append(suggestion)
            corners.append(cornerHz)
            if suggestion.trimClamped {
                warnings.append("\(upperName) differs from \(lowerName) by more than the level limit; check its sensitivity or amplifier gain.")
            }
            // G24: a delay on the search limit means the true offset may lie beyond it, so the suggestion is a floor.
            let appliedDelay = max(suggestion.delayLowerSeconds, suggestion.delayUpperSeconds)
            if appliedDelay >= Self.searchLimitSeconds * 0.98 {
                warnings.append("The delay between \(lowerName) and \(upperName) reached the \(Int(Self.searchLimitSeconds * 1_000)) ms search limit, so the real offset may be larger. Check the driver positions and the measurement distance, then measure again.")
            }
            // G24: ways on different devices are timed from separate captures; the arrival accuracy across clocks is unmeasured.
            if ways[k - 1].endpoint.deviceUID != ways[k].endpoint.deviceUID,
               !(timed.contains(ways[k - 1].id) && timed.contains(ways[k].id)) {
                warnings.append("\(lowerName) and \(upperName) play from different devices, so their relative timing depends on both clocks. Verify the sum after accepting.")
            }
            if suggestion.notchAfterDB > 3 {
                warnings.append("A cancellation of \(String(format: "%.1f", suggestion.notchAfterDB)) dB remains near \(Int(cornerHz.rounded())) Hz after alignment; the drivers may be too far apart in distance or the crossover slopes too different.")
            }
        }
        // Never raise the level: the largest trim becomes zero and the rest are cuts.
        let lift = max(0, trim.max() ?? 0)
        if lift > 0 {
            for i in trim.indices {
                trim[i] -= lift
                working[i] = working[i].applying(delaySeconds: 0, trimDB: -lift, invert: false)
            }
        }

        var changes: [SpeakerRoutingAlignmentPlan.WayChange] = []
        for (i, way) in ways.enumerated() {
            let before = SpeakerRoutingAlignmentValues(way)
            let after = SpeakerRoutingAlignmentValues(
                delayMilliseconds: way.delayMilliseconds + delay[i] * 1_000, trimDB: way.trimDB + trim[i],
                polarityInverted: way.polarityInverted != inverted[i])
            let name = Self.displayName(way)
            guard after.delayMilliseconds <= Self.maximumDelayMilliseconds else {
                throw SpeakerRoutingAlignmentRefusal.delayTooLong(name)
            }
            guard Self.trimRangeDB.contains(after.trimDB) else { throw SpeakerRoutingAlignmentRefusal.trimOutOfRange(name) }
            changes.append(.init(wayID: way.id, name: name, before: before, after: after))
        }

        var crossovers: [SpeakerRoutingAlignmentPlan.Crossover] = []
        let grid = Self.predictionGrid(sampleRate: sampleRate)
        for k in 1..<ways.count {
            let before = try CrossoverCore.alignedSum(lower: originals[k - 1], upper: originals[k], frequenciesHz: grid)
            let after = try CrossoverCore.alignedSum(lower: working[k - 1], upper: working[k], frequenciesHz: grid)
            let target = Self.electricalTarget(
                lower: ways[k - 1], upper: ways[k], sampleRate: sampleRate, grid: grid, predictedDB: after.magnitudeDB,
                cornerHz: corners[k - 1])
            crossovers.append(.init(
                lowerWayID: ways[k - 1].id, upperWayID: ways[k].id, lowerName: Self.displayName(ways[k - 1]),
                upperName: Self.displayName(ways[k]), cornerHz: corners[k - 1], suggestion: suggestions[k - 1], gridHz: grid,
                beforeDB: before.magnitudeDB, beforePhaseRadians: before.phaseRadians, afterDB: after.magnitudeDB,
                afterPhaseRadians: after.phaseRadians, targetDB: target.curve, maxDeviationFromTargetDB: target.maxDeviation))
        }
        return SpeakerRoutingAlignmentPlan(
            speakerID: speaker.id, sampleRate: sampleRate, changes: changes, crossovers: crossovers, warnings: warnings,
            aggregateShiftsSeconds: corrected.shifts)
    }

    /// 1/12-octave grid from 20 Hz to min(20 kHz, 0.45 fs).
    static func predictionGrid(sampleRate: Double) -> [Double] {
        let top = min(20_000, 0.45 * sampleRate)
        var grid: [Double] = []
        var f = 20.0
        while f <= top { grid.append(f); f *= pow(2, 1.0 / 12.0) }
        return grid
    }

    /// The installed filters of the two ways summed with the polarity the pair needs (inverted for Linkwitz-Riley
    /// orders 2 and 6), level-matched to the prediction over the octave around the corner (one scalar, so only shape
    /// is compared). Filters, driver EQ, Linkwitz transform and an imported FIR; a linearisation is a correction of the measured
    /// driver, which the measurement already carries, so it is not in the electrical target (its change makes a capture stale).
    static func electricalTarget(
        lower: RoutedWay, upper: RoutedWay, sampleRate: Double, grid: [Double], predictedDB: [Double], cornerHz: Double
    ) -> (curve: [Double], maxDeviation: Double) {
        func response(_ way: RoutedWay, _ hz: Double) -> (Double, Double) {
            var re = 1.0, im = 0.0
            if let hp = way.highPass, let c = try? CrossoverCore.design(hp, highPass: true, sampleRate: sampleRate),
               let r = try? c.response(atHz: hz) { (re, im) = (r.re * re - r.im * im, r.re * im + r.im * re) }
            if let lp = way.lowPass, let c = try? CrossoverCore.design(lp, highPass: false, sampleRate: sampleRate),
               let r = try? c.response(atHz: hz) { (re, im) = (r.re * re - r.im * im, r.re * im + r.im * re) }
            // G23: the electrical target is what the way's electronics do, so driver EQ, the Linkwitz transform and an
            // imported FIR (delay removed) are part of it.
            for section in way.eq {
                let r = SpeakerRoutingEditorModel.eqSectionResponse(section, sampleRate: sampleRate, atHz: hz)
                (re, im) = (re * r.re - im * r.im, re * r.im + im * r.re)
            }
            if let lt = way.linkwitz, let r = SpeakerRoutingEditorModel.linkwitzResponse(lt, sampleRate: sampleRate, atHz: hz) {
                (re, im) = (re * r.re - im * r.im, re * r.im + im * r.re)
            }
            if let fir = way.importedFIR, fir.problem(graphRate: sampleRate) == nil {
                let r = fir.response(atHz: hz)
                (re, im) = (re * r.re - im * r.im, re * r.im + im * r.re)
            }
            return (re, im)
        }
        var sign = 1.0
        if let hp = upper.highPass, hp.family == .linkwitzRiley, CrossoverCore.linkwitzRileyInvertsHighPass(order: hp.order) {
            sign = -1
        }
        let curve = grid.map { hz -> Double in
            let a = response(lower, hz), b = response(upper, hz)
            let re = a.0 + sign * b.0, im = a.1 + sign * b.1
            return 20 * log10(max((re * re + im * im).squareRoot(), 1.0e-9))
        }
        let band = grid.indices.filter { grid[$0] >= cornerHz / 2.0.squareRoot() && grid[$0] <= cornerHz * 2.0.squareRoot() && predictedDB[$0] > -200 }
        guard !band.isEmpty else { return (curve, 0) }
        let offset = band.reduce(0.0) { $0 + predictedDB[$1] - curve[$1] } / Double(band.count)
        let shifted = curve.map { $0 + offset }
        return (shifted, band.map { abs(predictedDB[$0] - shifted[$0]) }.max() ?? 0)
    }
}

// MARK: - Verify

struct SpeakerRoutingAlignmentVerdict: Equatable, Sendable {
    struct Corner: Equatable, Sendable {
        var cornerHz: Double
        var maxDeviationDB: Double
        var meanDeviationDB: Double
        var pass: Bool
        var advice: String
    }

    var corners: [Corner]
    var passed: Bool { corners.allSatisfy(\.pass) }
}

enum SpeakerRoutingAlignmentVerifier {
    static let toleranceDB = 1.5

    /// Compares a protected measurement of the combined speaker with the prediction made when the alignment was
    /// accepted, over one octave around each corner.
    static func verify(
        plan: SpeakerRoutingAlignmentPlan, measured: RoomCorrectionFrequencyResponse, toleranceDB: Double = toleranceDB
    ) throws -> SpeakerRoutingAlignmentVerdict {
        guard measured.frequenciesHz.count == measured.magnitudeDB.count, !plan.crossovers.isEmpty else {
            throw CrossoverCore.AlignmentError.invalidInput
        }
        var hz: [Double] = [], predicted: [Double] = [], actual: [Double] = []
        for (f, level) in zip(measured.frequenciesHz, measured.magnitudeDB) where f > 0 && level.isFinite {
            // The nearest crossover (in log frequency) predicts this bin.
            guard let crossover = plan.crossovers.min(by: { abs(log2(f / $0.cornerHz)) < abs(log2(f / $1.cornerHz)) }),
                  let value = interpolate(crossover.gridHz, crossover.afterDB, at: f), value > -200 else { continue }
            hz.append(f); predicted.append(value); actual.append(level)
        }
        let corners = plan.crossovers.map(\.cornerHz)
        let raw = try CrossoverCore.verifyAlignment(
            frequenciesHz: hz, predictedDB: predicted, measuredDB: actual, cornersHz: corners, toleranceDB: toleranceDB)
        return SpeakerRoutingAlignmentVerdict(corners: raw.map { v in
            .init(cornerHz: v.cornerHz, maxDeviationDB: v.maxAbsDeviationDB, meanDeviationDB: v.meanDeviationDB, pass: v.pass,
                  advice: advice(v, toleranceDB: toleranceDB))
        })
    }

    static func advice(_ v: CrossoverCore.AlignmentCornerVerdict, toleranceDB: Double) -> String {
        let hz = "\(Int(v.cornerHz.rounded())) Hz"
        if v.pass {
            return String(format: "Near %@ the speaker matches the prediction within %.1f dB.", hz, v.maxAbsDeviationDB)
        }
        if v.meanDeviationDB <= -1 {
            return "Near \(hz) the speaker is quieter than predicted, which usually means the two drivers are partly cancelling. Check that each driver is wired with the right polarity, that the microphone has not moved, then measure each driver again and re-run alignment."
        }
        if v.meanDeviationDB >= 1 {
            return "Near \(hz) the speaker is louder than predicted. Check that no driver gain or EQ changed since the drivers were measured, then measure each driver again and re-run alignment."
        }
        return "Near \(hz) the shape differs from the prediction by more than \(toleranceDB) dB although the average level matches. Check that the microphone is in the position used for the driver measurements, then repeat both."
    }

    private static func interpolate(_ xs: [Double], _ ys: [Double], at x: Double) -> Double? {
        guard xs.count == ys.count, xs.count > 1, x >= xs[0], x <= xs[xs.count - 1] else { return nil }
        var lo = 0, hi = xs.count - 1
        while hi - lo > 1 { let mid = (lo + hi) / 2; if xs[mid] <= x { lo = mid } else { hi = mid } }
        let t = (log(x) - log(xs[lo])) / (log(xs[hi]) - log(xs[lo]))
        return ys[lo] + t * (ys[hi] - ys[lo])
    }
}

// MARK: - Protected verify (E8 S16 part 6, G22)

/// The protection a combined-speaker verify measurement must have had. The Lab plays a whole-speaker sweep through the
/// live routed graph, so every way's crossover, delay and limiter are in the path; this checks that they were: each way
/// is band-limited with its limiter on (the same rule as a per-way sweep) and the sweep ran inside the Lab's protected
/// level range. A capture taken with an unprotected way, a hot sweep or an unrecorded level is refused by name.
enum SpeakerRoutingVerifyProtection {
    static func refusal(speaker: RoutedSpeaker?, capture: SpeakerMeasurementLabCapture) -> String? {
        guard let speaker else { return "The speaker is no longer in the routing. Accept an alignment again." }
        let open = speaker.ways.filter { !$0.isProtectedMeasurementCandidate }
        if !open.isEmpty {
            let names = open.map { SpeakerRoutingAlignmentPlanner.displayName($0) }.joined(separator: ", ")
            return "Verify measures the whole speaker only while every driver is protected. Give \(names) a high-pass or low-pass and switch its limiter on, then measure again."
        }
        guard let level = capture.excitationLevelDBFS, level.isFinite else {
            return "The level of that measurement was not recorded, so its protection cannot be confirmed. Measure the whole speaker again."
        }
        let range = SpeakerMeasurementLabRoutedWayAcquisitionPlanner.levelRange
        guard range.contains(level) else {
            return String(format: "That measurement ran at %.0f dBFS. Verify accepts sweeps between %.0f and %.0f dBFS; measure again inside that range.", level, range.lowerBound, range.upperBound)
        }
        return nil
    }
}
