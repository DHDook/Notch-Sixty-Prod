import Foundation

/// The post-apply verifiers' maths, in the core (E21 S15 part 3h, G111; `n60/speaker.h` section 8): the per-seat mean
/// of each capture's response interpolated onto the classified grid, the deployed PEQ's or FIR's expected magnitude,
/// and one source's tracking, persistent and protected statistics. The verifiers keep the evidence checks, thresholds
/// and wording; this only marshals arrays and maps core failures to their errors.
enum SpeakerOptimizerVerificationCore {
    struct SourceStatistics: Equatable {
        var trackingRMSDB: Double
        var persistentBeforeDB: Double
        var persistentAfterDB: Double
        var improvementDB: Double
        var worstSeatRegressionDB: Double
        var protectedRegressionDB: Double
    }

    /// The mean over `responses` of each one interpolated in log frequency at `frequencies`; each response keeps its
    /// own grid. Throws `.invalidResponse` for a malformed response or a frequency outside one.
    static func meanResponse(
        _ responses: [RoomCorrectionFrequencyResponse],
        frequencies: [Double]
    ) throws -> [Double] {
        guard !responses.isEmpty,
              responses.allSatisfy({ $0.frequenciesHz.count == $0.magnitudeDB.count }) else {
            throw SpeakerOptimizerPostApplyVerificationError.invalidResponse
        }
        let grid = responses.flatMap(\.frequenciesHz)
        let magnitudes = responses.flatMap(\.magnitudeDB)
        let counts = responses.map { UInt32($0.frequenciesHz.count) }
        var out = [Double](repeating: 0, count: frequencies.count)
        guard n60_speaker_mean_interpolated_ragged(
            grid, magnitudes, counts, UInt32(responses.count),
            frequencies, UInt32(frequencies.count), &out
        ) == N60_SPEAKER_OK else {
            throw SpeakerOptimizerPostApplyVerificationError.invalidResponse
        }
        return out
    }

    /// The deployed peaking bands' summed magnitude. Throws `.staleOrInvalidApplyReceipt` when a band cannot be designed.
    static func peqMagnitude(
        _ bands: [SpeakerOptimizerDeployedPEQBand],
        frequencies: [Double],
        sampleRate: Double
    ) throws -> [Double] {
        let specs = bands.map {
            n60_speaker_peak_spec(frequency_hz: $0.frequencyHz, q: $0.q, gain_db: $0.gainDB)
        }
        var out = [Double](repeating: 0, count: frequencies.count)
        guard n60_speaker_peq_magnitude_db(
            specs, UInt32(specs.count), sampleRate,
            frequencies, UInt32(frequencies.count), &out
        ) == N60_SPEAKER_OK else {
            throw SpeakerOptimizerPostApplyVerificationError.staleOrInvalidApplyReceipt
        }
        return out
    }

    /// The deployed FIR's magnitude. Throws `.invalidResponse` for no or non-finite taps, a bad rate or a frequency
    /// outside (0, fs / 2).
    static func firMagnitude(
        _ taps: [Float],
        frequencies: [Double],
        sampleRate: Double
    ) throws -> [Double] {
        var out = [Double](repeating: 0, count: frequencies.count)
        guard n60_speaker_fir_magnitude_db(
            taps, UInt32(taps.count), sampleRate,
            frequencies, UInt32(frequencies.count), &out
        ) == N60_SPEAKER_OK else {
            throw SpeakerOptimizerPostApplyVerificationError.invalidResponse
        }
        return out
    }

    /// One source's statistics from the per-seat mean responses before and after the deployment.
    static func sourceStatistics(
        frequencies: [Double],
        expectedDelta: [Double],
        before: [[Double]],
        after: [[Double]],
        persistent: [Int],
        smoothingOctaves: Double
    ) throws -> SourceStatistics {
        let count = frequencies.count
        guard expectedDelta.count == count,
              before.count == after.count,
              before.allSatisfy({ $0.count == count }),
              after.allSatisfy({ $0.count == count }) else {
            throw SpeakerOptimizerPostApplyVerificationError.invalidResponse
        }
        var mask = [UInt8](repeating: 0, count: count)
        for index in persistent where mask.indices.contains(index) {
            mask[index] = 1
        }
        let flatBefore = before.flatMap { $0 }
        let flatAfter = after.flatMap { $0 }
        var stats = n60_speaker_verify_stats()
        guard n60_speaker_verify_source(
            frequencies, UInt32(count), expectedDelta,
            flatBefore, flatAfter, UInt32(before.count),
            mask, smoothingOctaves, &stats
        ) == N60_SPEAKER_OK else {
            throw SpeakerOptimizerPostApplyVerificationError.invalidResponse
        }
        return SourceStatistics(
            trackingRMSDB: stats.tracking_rms_db,
            persistentBeforeDB: stats.persistent_before_db,
            persistentAfterDB: stats.persistent_after_db,
            improvementDB: stats.improvement_db,
            worstSeatRegressionDB: stats.worst_seat_regression_db,
            protectedRegressionDB: stats.protected_regression_db
        )
    }
}
