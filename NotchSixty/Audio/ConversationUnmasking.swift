import Foundation

/// E4 S30: Conversation Focus upgrade. Control-plane maths only: it consumes in-memory band levels and an
/// envelope, returns numbers, and never records, transcribes or identifies a speaker. Not called from an
/// audio callback. Built dark behind `e4.conversation-unmasking`; the result is applied through the existing
/// ambient-compensation EQ by a later wiring slice.
///
/// Sources: ANSI S3.5-1997 (Speech Intelligibility Index): one-third-octave band-importance weights
/// (normalised to sum 1; no licensed copy is held, so treat them as approximate until checked) and the
/// audibility ramp A = clamp((SNR + 15) / 30, 0, 1). Speech detection uses the syllable-rate (about 4 Hz)
/// envelope modulation of speech (Houtgast and Steeneken, 1985).
///
/// The maths runs in the core (`n60_measure_sii_*`, `n60_measure_speech_*`, `n60_measure_unmask_*`; E21 S15 part
/// 3f, G105). These types gather the inputs, call it and keep the shell's names.
enum SpeechIntelligibilityBands {
    /// One-third-octave centres 200 Hz to 8 kHz and their band importance.
    static let centersHz: [Double] = bands(n60_measure_sii_centres)
    static let importance: [Double] = bands(n60_measure_sii_importance)

    static func audibility(snrDB: Double) -> Double {
        n60_measure_sii_audibility(snrDB)
    }

    private static func bands(_ fill: (UnsafeMutablePointer<Double>?) -> Void) -> [Double] {
        var out = [Double](repeating: 0, count: Int(N60_MEASURE_SII_BANDS))
        out.withUnsafeMutableBufferPointer { fill($0.baseAddress) }
        return out
    }
}

/// Syllable-rate speech detector on an amplitude envelope (not on audio, so nothing speech-like is kept).
enum SpeechModulationDetector {
    /// Block-RMS envelope of `samples` at `envelopeRateHz` (rectify then average).
    static func envelope(samples: [Float], sampleRate: Double, envelopeRateHz: Double = 100) -> [Double] {
        samples.withUnsafeBufferPointer { x -> [Double] in
            let count = n60_measure_speech_envelope(x.baseAddress, UInt64(x.count), sampleRate, envelopeRateHz, nil, 0)
            guard count > 0 else { return [] }
            var out = [Double](repeating: 0, count: Int(count))
            out.withUnsafeMutableBufferPointer {
                _ = n60_measure_speech_envelope(
                    x.baseAddress, UInt64(x.count), sampleRate, envelopeRateHz, $0.baseAddress, count)
            }
            return out
        }
    }

    /// Speech likelihood 0...1: modulation power at 2...8 Hz relative to 0.5...32 Hz (excluding DC), times a
    /// modulation-depth term. Needs at least 2 s of envelope.
    static func confidence(envelope: [Double], envelopeRateHz: Double = 100) -> Double {
        envelope.withUnsafeBufferPointer {
            n60_measure_speech_confidence($0.baseAddress, UInt64($0.count), envelopeRateHz)
        }
    }
}

struct ConversationUnmaskingConfiguration: Sendable, Equatable {
    /// Largest music cut in any one band.
    var maximumBandCutDB = 6.0
    /// Largest change in overall programme level (power sum, including the untouched bass).
    var maximumOverallCutDB = 3.0
    /// Below this the music is never touched.
    var untouchedBelowHz = 150.0
    var stepDB = 0.5
    /// Speech confidence needed before any cut is planned.
    var minimumSpeechConfidence = 0.5
    /// Per-update movement limits, so a raised voice (Lombard) cannot drive cuts quickly.
    var maximumAttackStepDB = 1.0
    var maximumReleaseStepDB = 0.25
    /// A band is cut only while the music is at least this share of what masks the speech there (music plus
    /// the room's quiet baseline); a band the room noise already masks is left alone.
    var minimumMusicMaskerShare = 0.5
}

struct ConversationUnmaskingInput: Sendable, Equatable {
    /// Speech level at the seat per band (from the ambient residual after playback removal), dB.
    var speechBandLevelsDB: [Double]
    /// Music level at the seat per band (programme through the room position model), dB.
    var musicBandLevelsDB: [Double]
    /// Music level of everything below the first band (untouched), dB; counts toward overall level.
    var lowMusicLevelDB: Double
    var speechConfidence: Double
    /// E4 S30b: the room's quiet-baseline level per band, dB. It masks speech like music does but cannot be
    /// cut. Empty means no noise masker (the pre-S30b behaviour).
    var noiseBandLevelsDB: [Double] = []
}

struct ConversationUnmaskingPlan: Sendable, Equatable {
    /// Positive dB of music cut per band, aligned to `SpeechIntelligibilityBands.centersHz`.
    var bandCutsDB: [Double]
    var siiBefore: Double
    var siiAfter: Double
    var overallChangeDB: Double
}

struct ConversationUnmaskingPlanner: Sendable {
    var configuration = ConversationUnmaskingConfiguration()

    private static let bandCount = Int(N60_MEASURE_SII_BANDS)

    /// Importance-weighted audibility of the speech over the cut music (and the noise, when given); 0 unless every
    /// list has 17 bands.
    func sii(speech: [Double], music: [Double], cuts: [Double], noise: [Double] = []) -> Double {
        let n = Self.bandCount
        guard speech.count == n, music.count == n, cuts.count == n, noise.isEmpty || noise.count == n else { return 0 }
        return speech.withUnsafeBufferPointer { s in
            music.withUnsafeBufferPointer { m in
                cuts.withUnsafeBufferPointer { c in
                    noise.withUnsafeBufferPointer { z in
                        n60_measure_sii(s.baseAddress, m.baseAddress, c.baseAddress, noise.isEmpty ? nil : z.baseAddress)
                    }
                }
            }
        }
    }

    /// Greedy: repeatedly cut the band with the most SII gained per dB, until the limits or no gain remain.
    func plan(_ input: ConversationUnmaskingInput) -> ConversationUnmaskingPlan? {
        let n = Self.bandCount
        let noise = input.noiseBandLevelsDB
        guard input.speechBandLevelsDB.count == n, input.musicBandLevelsDB.count == n,
              noise.isEmpty || noise.count == n else { return nil }
        var config = n60_measure_unmask_config()
        config.struct_size = UInt32(MemoryLayout<n60_measure_unmask_config>.size)
        config.max_band_cut_db = configuration.maximumBandCutDB
        config.max_overall_cut_db = configuration.maximumOverallCutDB
        config.untouched_below_hz = configuration.untouchedBelowHz
        config.step_db = configuration.stepDB
        config.min_speech_confidence = configuration.minimumSpeechConfidence
        config.min_music_masker_share = configuration.minimumMusicMaskerShare
        var result = n60_measure_unmask_plan_result()
        result.struct_size = UInt32(MemoryLayout<n60_measure_unmask_plan_result>.size)
        let status = input.speechBandLevelsDB.withUnsafeBufferPointer { s in
            input.musicBandLevelsDB.withUnsafeBufferPointer { m in
                noise.withUnsafeBufferPointer { z in
                    n60_measure_unmask_plan(
                        &config, s.baseAddress, m.baseAddress, input.lowMusicLevelDB, input.speechConfidence,
                        noise.isEmpty ? nil : z.baseAddress, &result)
                }
            }
        }
        guard status == N60_MEASURE_OK else { return nil }
        let cuts = withUnsafeBytes(of: result.cuts_db) { Array($0.bindMemory(to: Double.self).prefix(n)) }
        return ConversationUnmaskingPlan(
            bandCutsDB: cuts, siiBefore: result.sii_before, siiAfter: result.sii_after,
            overallChangeDB: result.overall_change_db
        )
    }

    /// Moves the applied cuts toward the target with attack and release limits.
    func rateLimited(previous: [Double], target: [Double]) -> [Double] {
        let count = min(previous.count, target.count)
        var out = [Double](repeating: 0, count: count)
        previous.withUnsafeBufferPointer { p in
            target.withUnsafeBufferPointer { t in
                out.withUnsafeMutableBufferPointer {
                    n60_measure_unmask_rate_limit(
                        p.baseAddress, t.baseAddress, UInt32(count), configuration.maximumAttackStepDB,
                        configuration.maximumReleaseStepDB, $0.baseAddress)
                }
            }
        }
        return out
    }

    /// Overall programme change (dB, negative or zero) for these cuts against the same input; the governor uses it to
    /// keep the realised cuts, which move at their own rate limits, inside the overall limit.
    func overallChangeDB(_ input: ConversationUnmaskingInput, cuts: [Double]) -> Double {
        guard cuts.count == input.musicBandLevelsDB.count, cuts.count == Self.bandCount else { return 0 }
        return input.musicBandLevelsDB.withUnsafeBufferPointer { m in
            cuts.withUnsafeBufferPointer { n60_measure_unmask_overall_db(m.baseAddress, input.lowMusicLevelDB, $0.baseAddress) }
        }
    }
}
