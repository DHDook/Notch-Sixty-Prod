import CryptoKit
import Foundation

/// What a finished unrouted design leaves behind for the self-qualification evidence (E19 S12c-ui-a, G48). Every field is
/// computed by the design, the headroom model or the planner; none is a declaration. Index `i` in the arrays is the
/// source's position in the filter set (the design's source order, excluded sources included).
struct MIMOTreatmentDesignRecord: Sendable {
    var filters: MIMOTreatmentFilterSet
    var sources: [MultichannelCalibrationSource]
    var included: [Bool]
    /// Hard-limit headroom budget of each source's output (dB): what `MIMOGraphHeadroom` allows the design to add, before the
    /// source's own gain limit. At or above `unboundedBudgetDB` the chain could not be bounded.
    var headroomBudgetDB: [Double]
    var peakGainDB: [Double]
    /// Designed in-band delta RMS re programme (D5), per source.
    var thermalDB: [Double]
    /// The measured -10 dB point of the source, or nil when the user edited the range (then it is not measured).
    var excursionLimitHz: [Double?]
    var supportLowHz: [Double]
    var supportHighHz: [Double]
    var predictedDecay: MIMOTreatmentVerificationResult?
    var predictedSpatial: MIMORoomTreatmentVerificationReport?
    /// G66: a routed design (the unit is the speaker; its in-band ways are summed in the plant).
    var routed = false

    /// Budgets read from the model with an unreachable own limit come back as this value when the chain was not bounded.
    static let unboundedBudgetDB = 100.0
}

/// E19 S12c-ui-a (G48; SQ2 to SQ4 and SQ7): assembles `MIMOTreatmentSelfQualificationEvidence` for an unrouted design from the
/// seats, the baseline captures and the design record, and computes the predicted treated spatial report. Pure and offline, so it
/// runs off the main actor. It never sets `probeResult` (G49): the permit path reads that only from `MIMOGraphTreatment`'s
/// completed probe. Routed designs are built by S12c-ui-b.
enum MIMOTreatmentSelfQualificationEvidenceBuilder {
    /// Length of the noise-only tail used for the SNR, as a fraction of the response, and the shortest tail that counts.
    static let noiseTailFraction = 0.25
    static let minimumNoiseTailSeconds = 0.08
    /// The signal is the largest band-filtered sample within this long after the start of the response.
    static let signalWindowSeconds = 0.3

    // MARK: Evidence

    static func build(
        sampleRate: Double, seats: [MultichannelCalibrationSeat], baselines: [MultichannelCalibrationMeasurement],
        design: MIMOTreatmentDesignRecord, laneCount: Int, protectedLaneCount: Int, quietZoneActuatorPresent: Bool
    ) -> MIMOTreatmentSelfQualificationEvidence {
        let includedSources = design.included.indices.filter { design.included[$0] }
        let factor = MIMOTreatmentController.analysisFactor(lowRateHz: design.filters.lowRateHz)
        let analysisRate = design.filters.lowRateHz * Double(factor)
        var captures: [MIMOTreatmentSelfQualificationEvidence.Capture] = []
        for seat in seats where seat.included && seat.weight > 0 {
            for (lane, sourceIndex) in includedSources.enumerated() {
                guard let found = baselines.last(where: { $0.seatID == seat.id && $0.source == design.sources[sourceIndex] }),
                      !found.channel.impulseResponse.isEmpty else { continue }
                let centres = MIMOTreatmentProbeLimits.bandCentersHz.filter {
                    $0 >= design.supportLowHz[sourceIndex] && $0 <= design.supportHighHz[sourceIndex]
                }
                let analysed = analyse(found.channel.impulseResponse, sampleRate: found.sampleRate, factor: factor,
                                       analysisRate: analysisRate, centres: centres)
                captures.append(MIMOTreatmentSelfQualificationEvidence.Capture(
                    seatID: seat.id, lane: lane, sampleRate: found.sampleRate, microphoneUID: seat.microphone?.deviceUID,
                    reliableBands: analysed.reliableBands, thirdOctaveSNRDB: analysed.snrDB,
                    digest: digest(found.channel.impulseResponse, sampleRate: found.sampleRate)))
            }
        }
        let budgetedCount = includedSources.filter { design.headroomBudgetDB[$0] < MIMOTreatmentDesignRecord.unboundedBudgetDB }.count
        let budgets = includedSources.enumerated().map { lane, index in
            MIMOTreatmentSelfQualificationEvidence.SourceBudget(
                source: lane,
                headroomReserveDB: design.headroomBudgetDB[index] - design.peakGainDB[index],
                excursionLimitHz: design.excursionLimitHz[index],
                effortSlopeBelowLimitDBPerOctave: design.excursionLimitHz[index].map {
                    effortSlopeDBPerOctave(design.filters, source: index, limitHz: $0)
                } ?? 0)
        }
        let thermal = includedSources.map { design.thermalDB[$0] }.max()
        return MIMOTreatmentSelfQualificationEvidence(
            sampleRate: sampleRate, routed: design.routed, sourceCount: includedSources.count,
            seats: seats.map { .init(id: $0.id, included: $0.included && $0.weight > 0, weight: $0.weight) },
            captures: captures, headroomBudgetedSources: budgetedCount, laneCount: laneCount,
            protectedLaneCount: protectedLaneCount, quietZoneActuatorPresent: quietZoneActuatorPresent, budgets: budgets,
            thermalDeltaRMSDB: thermal, predictedDecay: design.predictedDecay, predictedSpatial: design.predictedSpatial,
            probeResult: nil)
    }

    private static func digest(_ ir: [Float], sampleRate: Double) -> String {
        var hasher = SHA256()
        ir.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        hasher.update(data: Data(String(format: "|%.1f", sampleRate).utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Per-capture quality (SQ2)

    /// Reliable third-octave decay bands (25 to 160 Hz) and the in-band SNR of each third octave in `centres`. An analysis that
    /// fails gives no bands and no SNR, which the evaluator refuses (never a pass by default).
    static func analyse(
        _ ir: [Float], sampleRate: Double, factor: Int, analysisRate: Double, centres: [Double]
    ) -> (reliableBands: Int, snrDB: [Double]) {
        guard let low = try? MIMOTreatmentController.decimate(ir, rate: sampleRate), !low.isEmpty,
              let lowRate = try? MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: sampleRate).lowRateHz else { return (0, []) }
        let upsampled = MIMOTreatmentController.upsample(low, by: factor)
        let bands = (try? MIMOTreatmentVerifier.decayBands(impulseResponse: upsampled, sampleRate: analysisRate)) ?? []
        let snr = thirdOctaveSNRDB(low, lowRateHz: lowRate, centres: centres)
        return (bands.filter { $0.seconds != nil }.count, snr ?? [])
    }

    /// In-band SNR per third octave: the response is band-passed (RBJ biquad, one third octave wide); the signal is the largest
    /// filtered sample in the first 0.3 s and the noise is the RMS of the last quarter, which must be at least 80 ms long.
    /// Reverberant tail left in that quarter counts as noise, so the figure errs low. Nil when the response is too short.
    static func thirdOctaveSNRDB(_ low: [Float], lowRateHz: Double, centres: [Double]) -> [Double]? {
        let tail = max(Int(Double(low.count) * noiseTailFraction), 1)
        guard Double(tail) / lowRateHz >= minimumNoiseTailSeconds, !centres.isEmpty else { return nil }
        let signalEnd = min(low.count - tail, max(1, Int(signalWindowSeconds * lowRateHz)))
        var out: [Double] = []
        for centre in centres {
            guard centre < 0.45 * lowRateHz else { return nil }
            let w0 = 2 * Double.pi * centre / lowRateHz
            let bandwidth = 1.0 / 3.0
            let alpha = sin(w0) * sinh(log(2.0) / 2 * bandwidth * w0 / sin(w0))
            let a0 = 1 + alpha
            let b0 = alpha / a0, b2 = -alpha / a0
            let a1 = -2 * cos(w0) / a0, a2 = (1 - alpha) / a0
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            var peak = 0.0, noise = 0.0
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

    // MARK: Excursion (SQ4)

    /// How fast the designed effort of `source` (the delta it adds, over every feed) falls below `limitHz`, in dB per octave: the
    /// worst of its level at the limit against the level one, two and three octaves lower. Each level is the mean power at five
    /// frequencies within a sixth of an octave of the point. A source whose design adds nothing at the limit adds nothing below it
    /// either, and reports a slope far above the criterion.
    static func effortSlopeDBPerOctave(_ filters: MIMOTreatmentFilterSet, source: Int, limitHz: Double) -> Double {
        guard limitHz.isFinite, limitHz > 0, source < filters.sourceCount else { return 0 }
        let reference = effortPower(filters, source: source, centreHz: limitHz)
        guard reference > 1e-14 else { return 120 }
        var slope = Double.infinity
        for octaves in 1...3 {
            let below = effortPower(filters, source: source, centreHz: limitHz / pow(2, Double(octaves)))
            let drop = 10 * log10(reference / max(below, 1e-18)) / Double(octaves)
            slope = min(slope, drop)
        }
        return slope
    }

    private static func effortPower(_ filters: MIMOTreatmentFilterSet, source: Int, centreHz: Double) -> Double {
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

    // MARK: Predicted treated response (SQ3)

    /// The PR75 spatial report of the predicted treated response, source by source: for each included source `r` played alone at
    /// the stage input (the probe's own condition), the response at each seat is `sum over outputs s of plant(s) convolved with
    /// the output s filter`, with and without the designed delta. Baseline and treated come from the same plants and the same
    /// direct path, so only the design differs. Frequency responses are taken from the low-rate responses at the low rate.
    /// `plants[source][seat]` are device-rate responses through the downstream chain; `feeds[source]` the programme feed at the stage.
    static func predictedSpatialReport(
        plants: [[[Float]]], filters: MIMOTreatmentFilterSet, feeds: [[Float]], included: [Bool],
        sources: [MultichannelCalibrationSource], seats: [MultichannelCalibrationSeat], sampleRate: Double
    ) throws -> MIMORoomTreatmentVerificationReport {
        let count = filters.sourceCount
        let tauIndex = Int((filters.tauSeconds * filters.lowRateHz).rounded())
        let lowFeeds: [[Float]] = try (0..<count).map { source in
            guard source < feeds.count else { return [1] }
            return Array(MIMOUnroutedPlantModel.trimmed(try MIMOTreatmentController.decimate(feeds[source], rate: sampleRate)).prefix(256))
        }
        let lowPlants: [[[Float]]] = try plants.map { try $0.map { try MIMOTreatmentController.decimate($0, rate: sampleRate) } }

        func outputs(solo r: Int, withDelta: Bool) -> [[Float]] {
            (0..<count).map { s in
                var f = [Float](repeating: 0, count: max(filters.tapCount, tauIndex + 1) + 256)
                if s == r { for (t, v) in lowFeeds[r].enumerated() { f[tauIndex + t] += v } }
                if withDelta {
                    let base = (s * count + r) * filters.tapCount
                    for t in 0..<filters.tapCount {
                        let e = filters.taps[base + t]
                        if e == 0 { continue }
                        for (k, v) in lowFeeds[r].enumerated() { f[t + k] += e * v }
                    }
                }
                return f
            }
        }

        var baseline: [MultichannelCalibrationMeasurement] = []
        var treated: [MultichannelCalibrationMeasurement] = []
        var used: [MultichannelCalibrationSource] = []
        let seatList = seats.filter { $0.included && $0.weight > 0 }
        for r in 0..<count where included[r] {
            used.append(sources[r])
            let before = outputs(solo: r, withDelta: false)
            let after = outputs(solo: r, withDelta: true)
            for (index, seat) in seatList.enumerated() {
                let seatPlants = (0..<count).map { lowPlants[$0][index] }
                for (filtersForSeat, isTreated) in [(before, false), (after, true)] {
                    let ir = try MeasurementCore.predictTreatedIR(plants: seatPlants, filters: filtersForSeat)
                    // The verifier reads the frequency response only; the response itself is at the low rate.
                    let channel = RoomCorrectionChannelMeasurement(
                        capturedAt: Date(timeIntervalSince1970: 0), rawCapture: [], impulseResponse: ir,
                        transferFunction: MIMOTreatmentController.transferFunction(of: ir, sampleRate: filters.lowRateHz),
                        quality: RoomCorrectionMeasurementQuality(sweepComplete: true))
                    let measurement = MultichannelCalibrationMeasurement(
                        seatID: seat.id, source: sources[r], sampleRate: sampleRate, channel: channel)
                    if isTreated { treated.append(measurement) } else { baseline.append(measurement) }
                }
            }
        }
        return try MIMORoomTreatmentVerifier().verify(
            sources: used, seats: seatList, baselineMeasurements: baseline, treatedMeasurements: treated, sampleRate: sampleRate)
    }
}
