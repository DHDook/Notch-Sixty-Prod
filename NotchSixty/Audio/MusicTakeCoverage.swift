import Foundation

/// E38 S39 (design note I16, 7; Q49, G142): when a music measurement may feed room correction, and the shading every plot of
/// it draws. The coverage fraction and the gaps come from the core (`n60_measure_range_coverage`, `n60_measure_range_gaps`);
/// this type gathers the stored ranges, calls the core and words the refusal.
enum MusicTakeCoverage {
    /// The correction band a music measurement has to cover: the Room Correction default, 30 Hz to 20 kHz, capped at 0.45 of
    /// the record's sample rate (the response grid ends there).
    static let correctionLowHz = 30.0
    static let correctionHighHz = 20_000.0

    static func correctionBand(sampleRate: Double) -> ClosedRange<Double> {
        correctionLowHz...max(correctionLowHz * 2, min(correctionHighHz, 0.45 * sampleRate))
    }

    /// The core's Q49 threshold (`N60_MEASURE_MUSIC_COVERAGE_MIN`).
    static var minimumCoverage: Double { N60_MEASURE_MUSIC_COVERAGE_MIN }

    /// Fraction (0 to 1) of `band` the confident ranges cover, on the core's 1/24-octave grid.
    static func coverage(of ranges: [MusicTakeConfidence.MusicTakeRange], band: ClosedRange<Double>) -> Double {
        let cRanges = ranges.map { n60_measure_dualfft_range(low_hz: $0.lowHz, high_hz: $0.highHz) }
        return cRanges.withUnsafeBufferPointer {
            n60_measure_range_coverage($0.baseAddress, UInt32($0.count), band.lowerBound, band.upperBound)
        }
    }

    /// The parts of [low, high] outside the confident ranges, ascending (the shading).
    static func gaps(of ranges: [MusicTakeConfidence.MusicTakeRange], low: Double, high: Double)
        -> [MusicTakeConfidence.MusicTakeRange] {
        let cRanges = ranges.map { n60_measure_dualfft_range(low_hz: $0.lowHz, high_hz: $0.highHz) }
        let count = cRanges.withUnsafeBufferPointer { input in
            n60_measure_range_gaps(input.baseAddress, UInt32(input.count), low, high, nil, 0)
        }
        guard count > 0 else { return [] }
        var out = [n60_measure_dualfft_range](repeating: n60_measure_dualfft_range(), count: Int(count))
        let written = cRanges.withUnsafeBufferPointer { input in
            out.withUnsafeMutableBufferPointer {
                n60_measure_range_gaps(input.baseAddress, UInt32(input.count), low, high, $0.baseAddress, UInt32($0.count))
            }
        }
        guard written == count else { return [] }
        return out.map { MusicTakeConfidence.MusicTakeRange(lowHz: $0.low_hz, highHz: $0.high_hz) }
    }

    /// nil when the record may be a correction source: it is not a music measurement, or its confident ranges cover the
    /// correction band by at least `minimumCoverage`. Otherwise the named reason, in words a person can act on.
    static func refusal(for record: MeasurementRecord) -> String? {
        guard record.resolvedMethod == .music else { return nil }
        guard let confidence = record.confidence else {
            return "\(record.name) is a music measurement with no stored confidence, so it cannot feed Room Correction. Measure it again."
        }
        let band = correctionBand(sampleRate: record.sampleRate)
        let covered = coverage(of: confidence.confidentRanges, band: band)
        guard covered < minimumCoverage else { return nil }
        let trusted = confidence.confidentRanges.isEmpty
            ? "nowhere"
            : "only from " + confidence.confidentRanges.map { "\(hz($0.lowHz)) to \(hz($0.highHz))" }.joined(separator: ", ")
        return "\(record.name) is trustworthy \(trusted), which covers \(Int((covered * 100).rounded()))% of the correction band "
            + "(\(hz(band.lowerBound)) to \(hz(band.upperBound))); Room Correction needs at least "
            + "\(Int((minimumCoverage * 100).rounded()))%. Measure again with pink noise, or with a track that has more bass and treble."
    }

    static func hz(_ value: Double) -> String {
        value >= 1_000 ? String(format: "%.3g kHz", value / 1_000) : String(format: "%.0f Hz", value)
    }

    /// The text lines an export carries for a music measurement (REW, FRD and ZMA comment lines).
    static func exportNotes(for record: MeasurementRecord) -> [String] {
        guard record.resolvedMethod == .music, let confidence = record.confidence else { return [] }
        var lines = ["Measured with \(confidence.sourceName) (music take, dual-channel FFT)"]
        lines.append(confidence.confidentRanges.isEmpty
            ? "Confident ranges: none"
            : "Confident ranges: " + confidence.confidentRanges.map { "\(hz($0.lowHz)) to \(hz($0.highHz))" }.joined(separator: ", "))
        lines.append("Outside these ranges the response is not trustworthy")
        if confidence.noiseDuringTake { lines.append("Warning: noise during the take") }
        return lines
    }
}
