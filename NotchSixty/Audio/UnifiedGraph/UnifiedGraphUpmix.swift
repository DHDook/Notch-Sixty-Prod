import Foundation

/// E14 S2 (`e14.upmixer`, graph ABI v60): the UPMIX stage the program DSP adds, and the one rule that decides whether it
/// is added. The stage is the correlation-mask stereo upmix (`core/src/upmix/`) at core position 2.5 (after the input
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
