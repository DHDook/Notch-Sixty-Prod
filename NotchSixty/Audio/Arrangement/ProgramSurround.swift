import Foundation

// E35 S3 part 5 (G6, flag `e35.speaker-3d`): "surround from two speakers". A 5.1 or 7.1 programme that the E25 fold
// would fold to two feeds is instead rendered to two ear signals by the E13 virtual-speaker renderer, and the stereo
// session's crosstalk canceller (CROSSTALK stage) sends each ear signal mostly to its own ear. The render runs on the
// capture side in place of the fold matrix (`n60/xtc_surround.h`), so the stereo output graph, its canceller and Quiet
// Zone rules are unchanged.
//
// Owner decisions (E35, 5 Dec 2026): an imported SOFA set or an in-ear capture only, never the built-in generic head
// model; a fixed head (head following is V2-28); the canceller keeps its constant regularisation. Control plane only
// (main actor), except `VirtualSpeakerSurroundRenderer.pointer`, which the capture callback reads through the bridge.

/// What a wider programme becomes on two speakers. Stored on `ProgramFoldDown.surround` (nil reads as `.fold`).
enum ProgramSurroundRender: String, Codable, CaseIterable, Sendable {
    /// The E25 ITU fold to the two feeds.
    case fold
    /// The virtual-speaker render into the crosstalk canceller ("3D sound from two speakers" must be on).
    case virtualSpeakers
}

/// What the Program source card shows about the surround render.
enum ProgramSurroundStatus: Equatable, Sendable {
    /// The fold is chosen (or no wider programme runs).
    case fold
    /// Chosen, but the programme is folded for the named reason. Playback is never refused for it.
    case folding(String)
    /// The virtual speakers render the programme into the canceller.
    case active(profileName: String, latencyMilliseconds: Double, gainDB: Double)

    var text: String {
        switch self {
        case .fold: return "The programme is folded to your two speaker feeds."
        case .folding(let reason): return reason + " The programme is folded meanwhile."
        case .active(let name, let latency, let gain):
            let trim = gain < -0.05 ? String(format: ", %.1f dB peak-safe trim", gain) : ""
            return String(format: "Surround from two speakers through %@: %.1f ms render delay%@.", name, latency, trim)
        }
    }

    static let cancellerOffReason = "Surround from two speakers needs 3D sound from two speakers on for this output."
    static let profileMissingReason =
        "Choose a spatial profile for surround from two speakers: an imported SOFA file or an in-ear capture."
    static let genericProfileReason =
        "Surround from two speakers does not use the built-in generic head model. Choose an imported SOFA file or an in-ear capture."
    static let tooManyChannelsReason = "Surround from two speakers takes at most 16 programme channels."
    static func profileUnusableReason(_ name: String, sampleRate: Double) -> String {
        "The spatial profile \(name) cannot be used at \(Int(sampleRate.rounded())) Hz."
    }
    static func bufferTooSmallReason(bufferFrames: UInt32, sampleRate: Double) -> String {
        "Surround from two speakers needs an output buffer of at least \(ProgramSurroundDecision.minimumBufferFramesAbove192k) "
            + "frames at \(Int(sampleRate.rounded())) Hz (this output uses \(bufferFrames))."
    }
}

enum ProgramSurroundDecision {
    /// Why the virtual-speaker render cannot replace the fold for `foldDown` (nil: it can, once the profile loads).
    /// `cancellerActive`: the stereo session at this rate would carry the CROSSTALK stage.
    static func refusal(foldDown: ProgramFoldDown, layout: OutputProgramLayout, cancellerActive: Bool) -> String? {
        guard foldDown.surround == .virtualSpeakers else { return nil }
        guard cancellerActive else { return ProgramSurroundStatus.cancellerOffReason }
        guard let profile = foldDown.virtualSpeakerProfile else { return ProgramSurroundStatus.profileMissingReason }
        if GenericHRTF.isGeneric(profile) { return ProgramSurroundStatus.genericProfileReason }
        if layout.roles.count > Int(N60_XTC_SURROUND_MAX_CHANNELS) { return ProgramSurroundStatus.tooManyChannelsReason }
        return nil
    }

    /// E35 S3 (G14): the smallest output buffer the render runs at above 192 kHz. With the partition work spread, a
    /// 16-frame callback at 384 kHz reads a p99.9 of about 59% of its period on an M4 (R18 tiny row, docs/PERFORMANCE.md),
    /// which would exceed the 80% budget on the M1 the budgets assume; at 32 frames and up, and at 192 kHz and below at
    /// any buffer, it fits.
    static let minimumBufferFramesAbove192k: UInt32 = 32

    /// The small-buffer fallback: why the render folds instead at this output buffer and rate (nil: it runs). Checked
    /// when the session is built; the bridge chunks any buffer, so this guards CPU time only.
    static func bufferRefusal(bufferFrames: UInt32, sampleRate: Double) -> String? {
        guard sampleRate > 192_000.5, bufferFrames < minimumBufferFramesAbove192k else { return nil }
        return ProgramSurroundStatus.bufferTooSmallReason(bufferFrames: bufferFrames, sampleRate: sampleRate)
    }
}

/// The fixed-head responses the capture-side render uses, made from a binaural asset already at the session's rate.
struct VirtualSpeakerSurroundDesign {
    var layout: OutputProgramLayout
    var sampleRate: Double
    var responses: BinauralFixedHeadResponses
    var peakSafe: Bool
    var profileName: String

    static func make(
        asset: BinauralProfileAsset, layout: OutputProgramLayout, sampleRate: Double, peakSafe: Bool, profileName: String
    ) -> VirtualSpeakerSurroundDesign? {
        guard abs(asset.sampleRate - sampleRate) < 0.5,
              layout.roles.count >= 3, layout.roles.count <= Int(N60_XTC_SURROUND_MAX_CHANNELS),
              case .success(let responses) = UnifiedGraphTranslator.binauralFixedHeadResponses(
                asset: asset, layout: layout, sampleRate: sampleRate) else { return nil }
        return VirtualSpeakerSurroundDesign(
            layout: layout, sampleRate: sampleRate, responses: responses, peakSafe: peakSafe, profileName: profileName)
    }

    /// Layout channel c reads capture channel `map[c]`: the stream must carry exactly the layout's roles, once each (the
    /// fold's rule: it never guesses a channel).
    static func sourceChannels(layout: OutputProgramLayout, streamRoles: [OutputProgramRole]) -> [UInt32]? {
        guard streamRoles.count == layout.roles.count, Set(streamRoles) == Set(layout.roles),
              Set(streamRoles).count == streamRoles.count else { return nil }
        return layout.roles.map { role in UInt32(streamRoles.firstIndex(of: role)!) }
    }
}

/// Owns one core renderer (`n60_xtc_surround`). Built on the main actor before IO starts; the bridge's capture callback
/// processes it; freed on deinit, which the session reaches only after the bridge is destroyed.
final class VirtualSpeakerSurroundRenderer {
    let pointer: OpaquePointer
    let latencyFrames: UInt32
    let gain: Float

    init?(design: VirtualSpeakerSurroundDesign, sourceChannels: [UInt32], maxBlockFrames: UInt32 = 0) {
        var layoutC = n60_layout()
        layoutC.structSize = UInt32(MemoryLayout<n60_layout>.size)
        layoutC.identifier = UInt32(N60_LAYOUT_CUSTOM.rawValue)
        layoutC.channelCount = UInt32(design.layout.roles.count)
        withUnsafeMutableBytes(of: &layoutC.roles) { raw in
            let roles = raw.bindMemory(to: UInt32.self)
            for (index, role) in design.layout.roles.enumerated() { roles[index] = UInt32(role.realtimeCType.rawValue) }
        }
        let r = design.responses
        var created: OpaquePointer?
        let status: n60_status = r.early.withUnsafeBufferPointer { early in
            r.tail.withUnsafeBufferPointer { tail in
                sourceChannels.withUnsafeBufferPointer { map in
                    var profile = n60_binaural_profile()
                    profile.structSize = UInt32(MemoryLayout<n60_binaural_profile>.size)
                    profile.taps = UInt32(r.earlyTaps)
                    profile.orientations = 1
                    profile.equalEarChannel = r.equalEarChannel
                    profile.declaredLatency = r.declaredLatency
                    profile.responses = early.baseAddress
                    profile.tailTaps = UInt32(r.tailTaps)
                    profile.tailResponses = r.tailTaps > 0 ? tail.baseAddress : nil
                    return withUnsafePointer(to: &layoutC) { layoutPointer in
                        withUnsafePointer(to: &profile) { profilePointer in
                            var options = n60_xtc_surround_options()
                            options.struct_size = UInt32(MemoryLayout<n60_xtc_surround_options>.size)
                            options.max_block_frames = maxBlockFrames
                            options.sample_rate = design.sampleRate
                            options.layout = layoutPointer
                            options.profile = profilePointer
                            options.source_channel = map.baseAddress
                            options.input_channel_count = UInt32(sourceChannels.count)
                            options.peak_safe = design.peakSafe ? 1 : 0
                            return n60_xtc_surround_create(&options, &created)
                        }
                    }
                }
            }
        }
        guard status == N60_STATUS_OK, let created else { return nil }
        pointer = created
        latencyFrames = n60_xtc_surround_latency_frames(created)
        gain = n60_xtc_surround_gain(created)
    }

    deinit { n60_xtc_surround_free(pointer) }
}
