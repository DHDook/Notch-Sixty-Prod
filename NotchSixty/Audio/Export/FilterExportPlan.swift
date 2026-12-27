import Foundation

/// E17 S1 (design note 2): what an export can carry. Every stage of the published `UnifiedGraphSpec` is put in exactly one
/// class, and every refusal has a named reason the export sheet lists before saving. Pure value logic, no engine access.
enum FilterExportClass: Equatable, Sendable {
    /// Linear and time-invariant: carried by every target.
    case exported
    /// Static crossfeed or binaural stage (head tracking off): carried by the WAV matrix and Equalizer APO only (Q4).
    case staticOnly
    /// Not a linear time-invariant filter (or not one an export can carry); the reason names why.
    case excluded(reason: String)
    /// Would run outside its authorisation path (ANC, MIMO); never rendered, never carried.
    case neverExported(reason: String)
    /// Does not change the audio the user hears (meters, sanitise, taps, mute, capture points).
    case ignored
}

struct FilterExportStage: Equatable, Sendable {
    var stageId: UInt32
    var kind: UInt32
    var name: String
    var exportClass: FilterExportClass
    /// E38 S46 (G178): an Audio Unit rack that runs inside the Quiet Zone feed; the feed is left out too and gets its own line.
    var holdsQuietZoneFeed = false
}

/// One line of the "this export cannot carry" list.
struct FilterExportExclusion: Equatable, Sendable {
    var name: String
    var reason: String
    /// True for ANC and MIMO stages.
    var neverExported: Bool
    /// What a user can do about it, when there is something (the protection stage's limiter hint).
    var advice: String?
}

struct FilterExportPlan: Equatable, Sendable {
    let sourceSpec: UnifiedGraphSpec
    let stages: [FilterExportStage]
    /// E17 S2b: layout names and the HRTF set behind a BINAURAL stage (see `ExportStaticContext`).
    let staticContext: ExportStaticContext

    init(spec: UnifiedGraphSpec, staticContext: ExportStaticContext = ExportStaticContext()) {
        sourceSpec = spec
        self.staticContext = staticContext
        stages = spec.stages.map { stage in
            let (name, cls) = Self.classify(stage)
            return FilterExportStage(stageId: stage.stageId, kind: stage.kind, name: name, exportClass: cls,
                                     holdsQuietZoneFeed: stage.externalIsQuietZoneFeed && !stage.externalPassesProgramme)
        }
    }

    /// The stages the offline renderer keeps: exported and static-only ones, in graph order.
    var renderedStageIds: Set<UInt32> {
        Set(stages.compactMap { stage -> UInt32? in
            switch stage.exportClass {
            case .exported, .staticOnly: return stage.stageId
            default: return nil
            }
        })
    }

    /// The spec the renderer builds: the source minus every excluded, never-exported and non-audible stage.
    var renderSpec: UnifiedGraphSpec {
        var spec = sourceSpec
        let keep = renderedStageIds
        spec.stages = spec.stages.filter { keep.contains($0.stageId) }
        spec.denoiserPark = nil
        return spec
    }

    /// Excluded and never-exported stages, one entry per name, in graph order. Listed before saving.
    var exclusions: [FilterExportExclusion] {
        var seen = Set<String>()
        var out: [FilterExportExclusion] = []
        for stage in stages {
            let never: Bool
            let reason: String
            switch stage.exportClass {
            case .excluded(let r): never = false; reason = r
            case .neverExported(let r): never = true; reason = r
            default: continue
            }
            if stage.holdsQuietZoneFeed, seen.insert(SignalPathNames.quietZoneFeed).inserted {
                out.append(FilterExportExclusion(
                    name: SignalPathNames.quietZoneFeed, reason: Self.neverReason, neverExported: true, advice: nil))
            }
            guard seen.insert(stage.name).inserted else { continue }
            let advice = stage.kind == N60_STAGE_PROTECTION.rawValue ? "Set a limiter on the target." : nil
            out.append(FilterExportExclusion(name: stage.name, reason: reason, neverExported: never, advice: advice))
        }
        return out
    }

    /// Stages only the WAV matrix and Equalizer APO can carry (crossfeed, headphone, binaural). miniDSP refuses them.
    var staticOnlyStageNames: [String] {
        var seen = Set<UInt32>()
        return stages.filter { $0.exportClass == .staticOnly && seen.insert($0.kind).inserted }.map(\.name)
    }

    /// True when a BINAURAL stage is rendered: its HRTF data ends up in the exported files.
    var hasBinauralStage: Bool { stages.contains { $0.kind == N60_STAGE_BINAURAL.rawValue } }

    /// G1: why the files cannot be written because of the HRTF set's licence, or nil. A binaural chain with no known set is
    /// refused too: the export never writes third-party data it cannot name.
    var licenceRefusal: String? {
        guard hasBinauralStage else { return nil }
        guard let set = staticContext.hrtf else {
            return "The HRTF set behind the binaural stage is not known, so its license cannot be checked."
        }
        return set.verdict.reason
    }

    /// Manifest and README lines for the static stages (empty when there are none).
    func staticRendering(set: ExportImpulseSet) -> ExportStaticRenderingInfo? {
        guard hasStaticOnlyStages else { return nil }
        let filters = set.inputCount * set.outputCount - set.silentPaths.count
        return ExportStaticRenderingInfo(
            mode: "static, no head tracking", headOrientationDegrees: 0, stages: staticOnlyStageNames,
            layout: staticContext.layoutName, filterCount: filters,
            hrtfSet: hasBinauralStage ? staticContext.hrtf?.name : nil,
            hrtfLicence: hasBinauralStage ? staticContext.hrtf?.licence : nil)
    }

    var hasStaticOnlyStages: Bool { stages.contains { $0.exportClass == .staticOnly } }

    /// Why miniDSP cannot take this chain, or nil when it can (as far as the classes go; device budgets are S3).
    var miniDSPRefusal: String? {
        let names = staticOnlyStageNames
        guard !names.isEmpty else { return nil }
        return "miniDSP cannot carry \(names.joined(separator: ", ")); use the WAV set or Equalizer APO."
    }

    /// Nothing audible is left to render.
    var isEmpty: Bool { renderedStageIds.isEmpty }

    // MARK: Classification

    private static let dynamicsReason = "It changes with the signal level, so no fixed filter represents it."
    private static let neverReason = "It runs only under its own authorization path, so it is never exported."

    /// The app's own Quiet Zone feed uses the same kind of stage as an Audio Unit rack (E38 S45, G174).
    static func classify(_ stage: UnifiedGraphStageSpec) -> (name: String, cls: FilterExportClass) {
        stage.externalPassesProgramme ? (SignalPathNames.name(of: stage), .neverExported(reason: neverReason)) : classify(stage.kind)
    }

    static func classify(_ kind: UInt32) -> (name: String, cls: FilterExportClass) {
        func s(_ k: n60_stage_kind) -> UInt32 { k.rawValue }
        switch kind {
        case s(N60_STAGE_GAIN): return ("Input gain", .exported)
        case s(N60_STAGE_PEQ): return ("Parametric EQ", .exported)
        case s(N60_STAGE_MS_ENCODE): return ("Mid/side encode", .exported)
        case s(N60_STAGE_MS_DECODE): return ("Mid/side decode", .exported)
        case s(N60_STAGE_FIR): return ("FIR", .exported)
        case s(N60_STAGE_BASS_MGMT): return ("Bass management", .exported)
        case s(N60_STAGE_STEREO_CROSSOVER): return ("Stereo crossover", .exported)
        case s(N60_STAGE_ROOM_FIR): return ("Room correction FIR", .exported)
        case s(N60_STAGE_ROOM_FIR_TWO_BAND): return ("Room correction FIR (two band)", .exported)
        case s(N60_STAGE_SPEAKER_IR): return ("Speaker impulse response", .exported)
        case s(N60_STAGE_OUTPUT_GAIN): return ("Output gain", .exported)
        case s(N60_STAGE_ROUTE): return ("Speaker routing", .exported)
        case s(N60_STAGE_XOVER): return ("Driver crossover", .exported)
        case s(N60_STAGE_DRIVER_FIR): return ("Driver FIR", .exported)
        case s(N60_STAGE_DRIVER_FIR_TWO_BAND): return ("Driver FIR (two band)", .exported)
        case s(N60_STAGE_LANE_DELAY): return ("Lane delay", .exported)
        case s(N60_STAGE_DELAY): return ("Delay", .exported)
        case s(N60_STAGE_FRAC_DELAY): return ("Fractional delay", .exported)
        case s(N60_STAGE_SOURCE_DELAY): return ("Delay", .exported)
        case s(N60_STAGE_SOURCE_FRAC_DELAY): return ("Fractional delay", .exported)

        case s(N60_STAGE_CROSSFEED): return ("Crossfeed", .staticOnly)
        case s(N60_STAGE_HEADPHONE): return ("Headphone crossfeed and correction", .staticOnly)
        case s(N60_STAGE_BINAURAL): return ("Binaural rendering", .staticOnly)

        case s(N60_STAGE_DYN_EQ): return ("Dynamic EQ", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_COMPRESSOR): return ("Compressor", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_EXPANDER): return ("Expander", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_DYN_RESTORE_HPR): return ("Transients & Contrast", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_CORE_DYNAMICS): return ("Core dynamics", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_MULTIBAND): return ("Multiband compressor", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_DEESS): return ("De-esser", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_LOUDNESS): return ("Loudness", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_CLEANUP): return ("Cleanup", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_DENOISER): return ("Denoiser", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_THERMAL_LIMIT): return ("Thermal limit", .excluded(reason: dynamicsReason))
        case s(N60_STAGE_AMBIENT): return ("Ambient compensation", .excluded(reason: "It follows the room noise at run time."))
        case s(N60_STAGE_IMAGE): return ("Stereo image", .excluded(reason: "It depends on the signal (stereo mode and widener), so no fixed filter represents it."))
        case s(N60_STAGE_CROSSTALK): return ("Crosstalk cancellation", .excluded(reason: "It is built for a measured listening position and is not exported."))
        case s(N60_STAGE_UPMIX): return ("Upmix", .excluded(reason: "It steers each sound by its level between the speakers as it plays, so no fixed filter represents it."))
        case s(N60_STAGE_PAUSE_GATE): return ("Pause gate", .excluded(reason: "It gates on silence, which a fixed filter cannot do."))
        case s(N60_STAGE_EXTERNAL): return ("Audio Unit rack", .excluded(reason: "A third-party Audio Unit has no filter description."))
        case s(N60_STAGE_PROTECTION): return ("Output protection", .excluded(reason: "A limiter changes with the level, so no fixed filter represents it."))

        case s(N60_STAGE_ANC_GUARD): return ("Active noise control guard", .neverExported(reason: neverReason))
        case s(N60_STAGE_ANC_INJECT): return ("Active noise control injection", .neverExported(reason: neverReason))
        case s(N60_STAGE_MIMO): return ("MIMO room treatment", .neverExported(reason: neverReason))
        case s(N60_STAGE_MIMO_ROUTED): return ("MIMO room treatment (routed)", .neverExported(reason: neverReason))

        case s(N60_STAGE_SANITISE), s(N60_STAGE_METER_IN), s(N60_STAGE_METER_OUT), s(N60_STAGE_FINAL_SANITISE),
             s(N60_STAGE_FINAL_METER), s(N60_STAGE_ANALYSER_TAP_EQ), s(N60_STAGE_ANALYSER_TAP_DYN),
             s(N60_STAGE_MUTE), s(N60_STAGE_ANC_CAPTURE),
             s(N60_STAGE_GENERATOR), s(N60_STAGE_PROBE_FEED), s(N60_STAGE_DITHER):
            return ("Non-audible stage", .ignored)
        default:
            return ("Stage \(kind)", .excluded(reason: "This stage is not known to the exporter."))
        }
    }
}

/// E17 S2b (design note 12): what the manifest records about static crossfeed and binaural stages.
struct ExportStaticRenderingInfo: Codable, Equatable, Sendable {
    var mode: String
    var headOrientationDegrees: Double
    var stages: [String]
    var layout: String?
    /// Paths the chain carries, so files written: 2 x N for a binaural render to two ears (the silent lanes are not counted).
    var filterCount: Int
    var hrtfSet: String?
    var hrtfLicence: String?
}
