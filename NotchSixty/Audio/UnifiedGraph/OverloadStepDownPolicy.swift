import Foundation

extension FeatureFlag {
    /// E23 S7: when the engine misses its render deadline, Swift sheds optional stages in a fixed order
    /// (`OverloadStepDownPolicy`) through the core's live shed switch, and disarms an armed live treatment first (disarm
    /// only, never arm). Off: the core still counts late blocks (readback only), and nothing is shed or disarmed for
    /// overload. Graduated in E23 S9 part 7 (available; it only disarms, never arms), with `e23.idle-render`; removed in the
    /// flag-cleanup phase.
    static let overloadStepDown = FeatureFlag(
        id: "e23.overload-step-down",
        title: "Overload step-down",
        epic: "E23",
        graduated: true
    )
}

/// One step of the overload step-down (E23 S7 design note 3, Q18). Steps are taken in this order and are cumulative: at
/// level 2 the kinds of steps 1 and 2 are shed.
enum OverloadStep: Int, CaseIterable, Comparable, Sendable {
    /// Analysis and meters: the analyser taps and the post-EQ meter. METER_IN and FINAL_METER keep running.
    case analysis = 1
    /// Heavy enhancements: denoiser and multiband.
    case heavyEnhancements = 2
    /// Other enhancements: de-esser, stereo image, crosstalk cancellation and speaker crossfeed.
    case otherEnhancements = 3

    static func < (lhs: OverloadStep, rhs: OverloadStep) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .analysis: return "Analysis and meters"
        case .heavyEnhancements: return "Denoiser and multiband"
        case .otherEnhancements: return "De-esser, stereo image, crosstalk and crossfeed"
        }
    }
}

/// The fixed step-down table and its timing (E23 S7 design note 2 and 3; Q16 to Q19 answered by the owner as
/// recommended, 3 Dec 2026). Swift alone chooses what is shed; the core only says what may be (`n60_graph_stage_sheddable`)
/// and refuses everything else, so protection, crossovers, routing, delays, gains, ANC, MIMO, binaural, generator, probe
/// feed, dither, EQ, FIR, room and speaker correction, loudness, dynamics and the AU rack are never in this table.
enum OverloadStepDownPolicy {
    /// Polls (one a second) the trigger looks back over.
    static let windowPolls = 3
    /// Polls with late blocks in that window that make an overload (2 of 3: one spike never steps down).
    static let latePollsToTrigger = 2
    /// Polls after a step during which no further step is taken.
    static let settlePolls = 2
    /// An overload that comes back within this many seconds of Restore all is reported as having come back.
    static let recurrenceSeconds: TimeInterval = 30
    /// The poll period, seconds.
    static let pollSeconds: TimeInterval = 1

    /// The kinds a step sheds.
    static func kinds(for step: OverloadStep) -> Set<UInt32> {
        switch step {
        case .analysis:
            return [N60_STAGE_ANALYSER_TAP_EQ.rawValue, N60_STAGE_ANALYSER_TAP_DYN.rawValue, N60_STAGE_METER_OUT.rawValue]
        case .heavyEnhancements:
            return [N60_STAGE_DENOISER.rawValue, N60_STAGE_MULTIBAND.rawValue]
        case .otherEnhancements:
            return [N60_STAGE_DEESS.rawValue, N60_STAGE_IMAGE.rawValue, N60_STAGE_CROSSTALK.rawValue, N60_STAGE_CROSSFEED.rawValue]
        }
    }

    /// Every kind shed at `level` (0 sheds nothing; steps are cumulative).
    static func shedKinds(level: Int) -> Set<UInt32> {
        OverloadStep.allCases.filter { $0.rawValue <= level }.reduce(into: Set<UInt32>()) { $0.formUnion(kinds(for: $1)) }
    }

    /// The steps that would act on a graph holding `kinds` (a step with nothing active is skipped).
    static func activeSteps(in kinds: Set<UInt32>) -> Set<OverloadStep> {
        Set(OverloadStep.allCases.filter { !self.kinds(for: $0).isDisjoint(with: kinds) })
    }

    /// Kinds whose presence holds the step-down off: changing the chain mid-sweep would spoil the measurement.
    static let holdKinds: Set<UInt32> = [N60_STAGE_GENERATOR.rawValue, N60_STAGE_PROBE_FEED.rawValue]

    /// The user-facing name of a sheddable kind, for the notice ("Paused to stop dropouts: Denoiser, Multiband.").
    static func displayName(kind: UInt32) -> String {
        switch kind {
        case N60_STAGE_ANALYSER_TAP_EQ.rawValue, N60_STAGE_ANALYSER_TAP_DYN.rawValue: return "Analyser"
        case N60_STAGE_METER_OUT.rawValue: return "Post-EQ meter"
        case N60_STAGE_DENOISER.rawValue: return "Denoiser"
        case N60_STAGE_MULTIBAND.rawValue: return "Multiband"
        case N60_STAGE_DEESS.rawValue: return "De-esser"
        case N60_STAGE_IMAGE.rawValue: return "Stereo image"
        case N60_STAGE_CROSSTALK.rawValue: return "Crosstalk cancellation"
        case N60_STAGE_CROSSFEED.rawValue: return "Speaker crossfeed"
        default: return "Stage \(kind)"
        }
    }

    /// Names of the shed stages present in `kinds`, in step order, each once.
    static func pausedNames(shed: Set<UInt32>, present kinds: Set<UInt32>) -> [String] {
        var names: [String] = []
        for step in OverloadStep.allCases {
            for kind in self.kinds(for: step).sorted() where shed.contains(kind) && kinds.contains(kind) {
                let name = displayName(kind: kind)
                if !names.contains(name) { names.append(name) }
            }
        }
        return names
    }
}
