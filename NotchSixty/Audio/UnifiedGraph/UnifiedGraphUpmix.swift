import Foundation

/// E14 S2 (`e14.upmixer`, graph ABI v60): the UPMIX stage the program DSP adds, and the one rule that decides whether it
/// is added (the N-channel session then applies the buffer floor, `bufferRefusal`). The stage is the correlation-mask stereo upmix (`core/src/upmix/`) at core position 2.5 (after the input
/// meter, before the input gain and the generator), on every program lane of a layout wider than the front pair, with
/// the multichannel pass-through (any real signal on a non-front lane crossfades to the delayed input over one latency, so it is exact from the first multichannel sample heard).
///
/// Parameters (`N60_STAGE_UPMIX` in `n60/graph.h`): [0] strength 0...1 (live, ramped in the core), [1] decorrelator seed
/// (fixed, so a rebuild renders the same), [2 + k] the role code of mask lane k. Swift decides; the engine never reads
/// the flag.
struct UnifiedGraphUpmix: Equatable, Sendable {
    /// Unused by every other stage id the Swift builders emit (`UnifiedGraphProgramDSP` constants, room lanes 2_400,
    /// headphone delays 2_400, analysers 3_x00).
    static let stageId: UInt32 = 3_800
    /// The fixed decorrelator seed.
    static let seed: Float = 14

    var strength: Float
    /// Role code (`n60_channel_role`) of each program lane, in lane order.
    var roleCodes: [UInt32]

    /// Every condition of the E14 S2 builder rule: the flag and the system upmix setting on, a class A (direct
    /// multi-output) session, so the program lanes are the speakers, a layout with a front pair and at least one lane
    /// other than the front pair and the LFE; never in Virtual Speakers or headphones (binaural), and never while a
    /// measurement take or a calibration signal (the live generator) owns the graph. Stereo and fold-down sessions have
    /// two program lanes, so the layout test leaves them out.
    static func plan(
        flagEnabled: Bool,
        playback: PlaybackControlConfiguration,
        shape: UnifiedGraphLayoutShape,
        virtualSpeakers: Bool,
        measuring: Bool
    ) -> UnifiedGraphUpmix? {
        guard flagEnabled, playback.upmixEnabled, !virtualSpeakers, !measuring else { return nil }
        guard isWide(shape) else { return nil }
        let strength = playback.upmixStrength
        guard strength.isFinite, PlaybackControlConfiguration.upmixStrengthRange.contains(strength) else { return nil }
        return UnifiedGraphUpmix(strength: Float(strength), roleCodes: shape.roleCodes)
    }

    /// E14 S4 (G7, owner option B, 7 Dec 2026): the smallest output buffer the stage runs at. The STFT frame scales with
    /// the rate (latency stays 20-24 ms), so one callback can carry a whole frame's FFT work; at 176.4 kHz and above a small
    /// buffer gives that work too short a period (R19 tiny rows, `core/bench/budgets.json`). 96 kHz and below: no floor.
    static func minimumBufferFrames(sampleRate: Double) -> UInt32 {
        if sampleRate > 192_000.5 { return 256 }  // 352.8 and 384 kHz
        if sampleRate > 96_000.5 { return 128 }  // 176.4 and 192 kHz
        return 0
    }

    /// Why the stage steps aside at this output buffer and rate (nil: it runs). Checked by the N-channel session on
    /// every graph build and republish (the session's buffer is fixed while it runs); the page shows the reason.
    static func bufferRefusal(bufferFrames: UInt32, sampleRate: Double) -> String? {
        let floor = minimumBufferFrames(sampleRate: sampleRate)
        guard bufferFrames < floor else { return nil }
        return "Paused at this buffer size: at \(Int(sampleRate.rounded())) Hz the upmixer needs an output buffer of at "
            + "least \(floor) frames (this output uses \(bufferFrames)). Raise the output buffer size (Quiet Zone's low-latency "
            + "buffer keeps it small) or lower the sample rate."
    }

    /// `configuration` with its UPMIX stage held back (`upmixHeldBack`) when the buffer floor refuses it, and the reason;
    /// with the stage in place and nil when the buffer is large enough; unchanged and nil when no upmix is asked for. A
    /// configuration already held back (the session's stored one, republished for Quiet Zone, MIMO or the probe) keeps
    /// its refusal.
    static func applyingBufferFloor(
        _ configuration: UnifiedGraphConfiguration, bufferFrames: UInt32, sampleRate: Double
    ) -> (configuration: UnifiedGraphConfiguration, refusal: String?) {
        guard let dsp = configuration.programDSP, let asked = dsp.upmix ?? dsp.upmixHeldBack else {
            return (configuration, nil)
        }
        var result = configuration
        guard let reason = bufferRefusal(bufferFrames: bufferFrames, sampleRate: sampleRate) else {
            result.programDSP?.upmix = asked
            result.programDSP?.upmixHeldBack = nil
            return (result, nil)
        }
        result.programDSP?.upmix = nil
        result.programDSP?.upmixHeldBack = asked
        return (result, reason)
    }

    /// A front pair plus at least one lane that is neither of them nor the LFE.
    static func isWide(_ shape: UnifiedGraphLayoutShape) -> Bool {
        guard let left = shape.frontLeft, let right = shape.frontRight, shape.roleCodes.count == shape.laneCount else {
            return false
        }
        return (0..<shape.laneCount).contains { $0 != left && $0 != right && $0 != shape.lfeLane }
    }

    /// The stage's parameter block: strength, seed, then one role per mask lane.
    var params: [Float] { [strength, Self.seed] + roleCodes.map { Float($0) } }  // value, not bit pattern

    /// Mask of every program lane.
    var laneMask: UInt64 {
        roleCodes.indices.reduce(UInt64(0)) { $0 | (UInt64(1) << UInt64($1)) }
    }
}

/// E14 S3: what the running graph says about its UPMIX stage (`n60_graph_read_upmix`), control plane only.
struct UnifiedGraphUpmixReading: Equatable, Sendable {
    enum State: UInt32, Sendable {
        case upmixing = 0, toPassThrough = 1, passingThrough = 2, toUpmix = 3
    }

    var state: State
    /// The strength the engine used in its last frame (ramp and warm-up included), 0...1.
    var strength: Float
    /// 0 = upmix, 1 = pass-through.
    var passMix: Float
    var latencyFrames: UInt32
    var laneCount: UInt32
    var passEngagements: UInt64
}
