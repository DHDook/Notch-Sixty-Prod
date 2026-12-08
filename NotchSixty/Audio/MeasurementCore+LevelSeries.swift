import Foundation

/// E11 S12: Swift face of the level-series and multitone maths (`n60/measure.h` v8). Offline only, like the rest of
/// `MeasurementCore`: every call may allocate and runs on the main actor or an analysis task, never an audio callback.
extension MeasurementCore {
    /// The owner's stepped-level rules (E11 G3, 7 Dec 2026), read from the core so Swift never restates them.
    struct LevelSeriesRules: Equatable, Sendable {
        var startDBFS: Double
        var stepDB: Double
        var capDBFS: Double
        var thdStopPercent: Double
        var compressionStopDB: Double

        static var standard: LevelSeriesRules {
            let p = defaultLevelParams()
            return LevelSeriesRules(
                startDBFS: p.start_dbfs, stepDB: p.step_db, capDBFS: p.cap_dbfs,
                thdStopPercent: p.thd_stop_percent, compressionStopDB: p.compression_stop_db)
        }

        /// The hard cap no plan may exceed: `N60_MEASURE_LEVEL_CAP_DBFS`.
        static var hardCapDBFS: Double { N60_MEASURE_LEVEL_CAP_DBFS }
    }

    struct LevelStepAssessment: Equatable, Sendable {
        var levelDBFS: Double
        var maxTHDPercent: Double
        var maxTHDFrequencyHz: Double
        var thdPointCount: Int
        var maxCompressionDB: Double
        var maxCompressionFrequencyHz: Double
        /// Octave bands centred 31.25 Hz ... 16 kHz; nil where the band has too few transfer points.
        var bandCompressionDB: [Double?]
        var stoppedForTHD: Bool
        var stoppedForCompression: Bool

        var stops: Bool { stoppedForTHD || stoppedForCompression }
    }

    struct LevelVerdict: Equatable, Sendable {
        var stepsRun: Int
        var stopIndex: Int?
        var stoppedForTHD: Bool
        var stoppedForCompression: Bool
        /// The highest step below the stop; nil when the first step stopped (or none ran).
        var cleanLevelDBFS: Double?
        var reachedCap: Bool
    }

    struct MultitoneResult: Equatable, Sendable {
        var frequencyHz: [Double]
        /// Mean tone power either side of each gap, dB re a full-scale sine.
        var toneDB: [Double]
        /// Distortion and noise in each gap, dB re the tones.
        var distortionAndNoiseDB: [Double]
        var totalDistortionAndNoiseDB: Double
        var totalDistortionAndNoisePercent: Double
    }

    static func defaultLevelParams() -> n60_measure_level_params {
        var p = n60_measure_level_params()
        n60_measure_level_defaults(&p)
        return p
    }

    static var levelBandCentresHz: [Double] {
        (0..<Int(N60_MEASURE_LEVEL_BANDS)).map { n60_measure_level_band_centre_hz(UInt32($0)) }
    }

    /// The planned step levels, ascending: -30, -24, -18, -12, -6 with the defaults.
    static func levelPlan(rules: LevelSeriesRules = .standard) throws -> [Double] {
        var p = defaultLevelParams()
        p.start_dbfs = rules.startDBFS
        p.step_db = rules.stepDB
        p.cap_dbfs = rules.capDBFS
        var levels = [Double](repeating: 0, count: Int(N60_MEASURE_LEVEL_MAX_STEPS))
        var count: UInt32 = 0
        let status = n60_measure_level_plan(&p, &levels, UInt32(levels.count), &count)
        guard status == N60_MEASURE_OK else { throw MeasurementAnalysisError.invalidArguments }
        return Array(levels.prefix(Int(count)))
    }

    /// One step's THD curve and, above the lowest step, its level-normalised transfer delta against the lowest step.
    static func assessLevelStep(
        levelDBFS: Double,
        thdFrequencyHz: [Double], thdDB: [Double],
        deltaFrequencyHz: [Double], transferDeltaDB: [Double],
        lowHz: Double = 20, highHz: Double = 20_000
    ) throws -> LevelStepAssessment {
        guard thdFrequencyHz.count == thdDB.count, deltaFrequencyHz.count == transferDeltaDB.count else {
            throw MeasurementAnalysisError.invalidArguments
        }
        var p = defaultLevelParams()
        p.low_hz = lowHz
        p.high_hz = highHz
        var bands = [Double](repeating: 0, count: Int(N60_MEASURE_LEVEL_BANDS))
        var out = n60_measure_level_step()
        let status = thdFrequencyHz.withUnsafeBufferPointer { tf in
            thdDB.withUnsafeBufferPointer { td in
                deltaFrequencyHz.withUnsafeBufferPointer { df in
                    transferDeltaDB.withUnsafeBufferPointer { dd in
                        n60_measure_level_assess_step(
                            &p, levelDBFS, tf.baseAddress, td.baseAddress, UInt32(tf.count),
                            df.baseAddress, dd.baseAddress, UInt32(df.count), &bands, &out)
                    }
                }
            }
        }
        guard status == N60_MEASURE_OK else { throw MeasurementAnalysisError.invalidArguments }
        return LevelStepAssessment(
            levelDBFS: out.level_dbfs,
            maxTHDPercent: out.max_thd_percent,
            maxTHDFrequencyHz: out.max_thd_hz,
            thdPointCount: Int(out.thd_points),
            maxCompressionDB: out.max_compression_db,
            maxCompressionFrequencyHz: out.max_compression_hz,
            bandCompressionDB: bands.map { $0 <= N60_MEASURE_NO_DATA_DB + 0.5 ? nil : $0 },
            stoppedForTHD: out.stop_flags & N60_MEASURE_LEVEL_STOP_THD != 0,
            stoppedForCompression: out.stop_flags & N60_MEASURE_LEVEL_STOP_COMPRESSION != 0)
    }

    static func levelVerdict(_ steps: [LevelStepAssessment]) throws -> LevelVerdict {
        var p = defaultLevelParams()
        var raw = steps.map { step in
            var s = n60_measure_level_step()
            s.level_dbfs = step.levelDBFS
            s.max_thd_percent = step.maxTHDPercent
            s.max_compression_db = step.maxCompressionDB
            s.stop_flags = (step.stoppedForTHD ? N60_MEASURE_LEVEL_STOP_THD : 0)
                | (step.stoppedForCompression ? N60_MEASURE_LEVEL_STOP_COMPRESSION : 0)
            return s
        }
        var out = n60_measure_level_verdict()
        let status = raw.withUnsafeMutableBufferPointer { n60_measure_level_verdict_of(&p, $0.baseAddress, UInt32($0.count), &out) }
        guard status == N60_MEASURE_OK else { throw MeasurementAnalysisError.invalidArguments }
        return LevelVerdict(
            stepsRun: Int(out.steps_run),
            stopIndex: out.stop_index < 0 ? nil : Int(out.stop_index),
            stoppedForTHD: out.stop_flags & N60_MEASURE_LEVEL_STOP_THD != 0,
            stoppedForCompression: out.stop_flags & N60_MEASURE_LEVEL_STOP_COMPRESSION != 0,
            cleanLevelDBFS: out.clean_level_dbfs <= N60_MEASURE_NO_DATA_DB + 0.5 ? nil : out.clean_level_dbfs,
            reachedCap: out.reached_cap != 0)
    }

    static func multitoneParams(sampleRate: Double, peakDBFS: Double) -> n60_measure_multitone_params {
        var p = n60_measure_multitone_params()
        n60_measure_multitone_defaults(sampleRate, peakDBFS, &p)
        return p
    }

    /// One period of the multitone at `peakDBFS`, for this rate.
    static func makeMultitonePeriod(sampleRate: Double, peakDBFS: Double) throws -> [Float] {
        var p = multitoneParams(sampleRate: sampleRate, peakDBFS: peakDBFS)
        guard p.period_frames > 0 else { throw MeasurementAnalysisError.invalidArguments }
        var out = [Float](repeating: 0, count: Int(p.period_frames))
        let status = out.withUnsafeMutableBufferPointer {
            n60_measure_multitone_generate(&p, $0.baseAddress, UInt64($0.count), nil)
        }
        guard status == N60_MEASURE_OK else { throw levelSeriesError(status) }
        return out
    }

    /// `periods` whole periods of `capture` from `startFrame`.
    static func analyzeMultitone(
        capture: [Float], startFrame: Int, periods: Int, sampleRate: Double, peakDBFS: Double
    ) throws -> MultitoneResult {
        var p = multitoneParams(sampleRate: sampleRate, peakDBFS: peakDBFS)
        guard startFrame >= 0, periods > 0 else { throw MeasurementAnalysisError.invalidArguments }
        let capacity = Int(N60_MEASURE_MULTITONE_MAX_TONES)
        var frequency = [Double](repeating: 0, count: capacity)
        var tone = frequency
        var dn = frequency
        var info = n60_measure_multitone_info()
        let status = capture.withUnsafeBufferPointer { c in
            n60_measure_multitone_analyze(
                &p, c.baseAddress, UInt64(c.count), UInt64(startFrame), UInt32(periods),
                &frequency, &tone, &dn, UInt32(capacity), &info)
        }
        guard status == N60_MEASURE_OK else { throw levelSeriesError(status) }
        let count = Int(info.gap_count)
        return MultitoneResult(
            frequencyHz: Array(frequency.prefix(count)),
            toneDB: Array(tone.prefix(count)),
            distortionAndNoiseDB: Array(dn.prefix(count)),
            totalDistortionAndNoiseDB: info.total_dn_db,
            totalDistortionAndNoisePercent: info.total_dn_percent)
    }

    private static func levelSeriesError(_ status: Int32) -> MeasurementAnalysisError {
        status == N60_MEASURE_ERR_ALLOC ? .allocationFailed : .invalidArguments
    }
}
