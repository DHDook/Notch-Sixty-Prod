import Foundation

/// E19 S12c (D15, mechanism B): the engine's probe stimulus feed. The cued sweep (graph ABI v48 words) is injected at the MIMO
/// stage's own input by `N60_STAGE_PROBE_FEED` (graph ABI v51, E19 S12c-sub), after bass management and routing, so every source
/// (mains, subs, routed speakers) is measured through the plant the design models. It is installed once, with the stage
/// unarmed, and afterwards only posts live words: the cue (a new sweep) and the solo (which source plays). A post never rebuilds, so it never goes through `graphRebuilt()` and an armed stage stays armed; a request
/// that would rebuild while the stage is armed throws and changes nothing (decision 1). Control plane, main actor.
extension AudioIOEngine {
    /// The live words of a cued sweep generator.
    struct ProbeCue: Equatable {
        /// 0 plays every source; k plays only source k (1-based, the stage's source order: the group of `probeFeedGroups`).
        var solo = 0
        /// Each change starts the sweep.
        var cue = 0
        /// Word [9]; false returns programme on the mask lanes.
        var active = true
    }

    /// A generator the engine keeps playing across live graph edits. `probe` is set for the cued sweep of the probe.
    struct LiveGenerator: Equatable {
        var settings: SignalGeneratorSettings
        var selection: SignalGeneratorLaneSelection
        var probe: ProbeCue?

        /// The core stage parameters at `sampleRate` (11 floats, or 13 for the cued sweep), or nil when they are not valid.
        func stageParams(sampleRate: Double) -> [Float]? {
            guard let probe else { return settings.stageParams(active: true, sampleRate: sampleRate) }
            return settings.cuedStageParams(active: probe.active, sampleRate: sampleRate, solo: probe.solo, cue: probe.cue)
        }
    }

    /// Installs the probe feed in front of the attached stage. Refuses while the stage is armed (the install rebuilds, which
    /// would disarm it), when no stage is attached, or when another generator is playing. Programme is replaced by silence on
    /// every lane of the stage's mask from here until `removeProbeStimulus`.
    func installProbeStimulus(_ settings: SignalGeneratorSettings) throws {
        guard let session = nChannelTransportSession, liveGraphEditsAvailable else {
            throw LiveNChannelTransportError.configurationChangeRequiresRestart
        }
        guard !mimoGraphTreatment.isArmed else { throw MIMOProbeFeedError.stageArmed }
        guard liveGenerator == nil else { throw MIMOProbeFeedError.generatorBusy }
        guard mimoGraphTreatment.stage != nil else { throw MIMOProbeFeedError.noStage }
        guard settings.kind == .sweep, settings.cuedStageParams(active: true, sampleRate: session.outputFormat.sampleRate, solo: 0, cue: 0) != nil else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.specRejected)
        }
        var wanted = LiveGenerator(settings: settings, selection: .allProgram(includeLFE: false))
        wanted.probe = ProbeCue()
        var inputs = currentLiveGraphInputs
        inputs.generator = wanted
        try republishLiveGraph(inputs)
        liveGenerator = wanted
    }

    /// True while the probe's generator is installed.
    var probeStimulusInstalled: Bool { liveGenerator?.probe != nil }

    /// Starts one sweep on source `solo` (1-based, the stage's source order; 0 = all) by posting the solo and cue words.
    /// Post-only: throws without touching the graph or the arm when the edit would need a rebuild.
    func cueProbeStimulus(solo: Int) throws {
        try postProbeCue { cue in
            guard cue.cue < 16_777_216 else { throw MIMOProbeFeedError.cueExhausted }
            cue.solo = solo
            cue.cue += 1
        }
    }

    /// Posts word [9] (false returns programme on the mask lanes after the 100 ms ramp). Post-only.
    func setProbeStimulusActive(_ active: Bool) throws {
        try postProbeCue { $0.active = active }
    }

    private func postProbeCue(_ change: (inout ProbeCue) throws -> Void) throws {
        guard let session = nChannelTransportSession, var generator = liveGenerator, var probe = generator.probe else {
            throw MIMOProbeFeedError.notInstalled
        }
        try change(&probe)
        generator.probe = probe
        guard var configuration = session.currentGraphConfiguration,
              let params = generator.stageParams(sampleRate: session.outputFormat.sampleRate) else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.specRejected)
        }
        configuration.probeFeedParams = params
        try session.republishGraph(configuration, postOnly: true)
        liveGenerator = generator
    }

    /// Ends the probe's stimulus. The stage is disarmed first (explicitly, then again by the rebuild's own interlock), word [9]
    /// goes to 0 as a post, and only then is the generator removed by a normal republish. A failed removal leaves the generator
    /// installed (programme stays replaced, never half-removed).
    func removeProbeStimulus() throws {
        guard liveGenerator?.probe != nil else { return }
        if mimoGraphTreatment.isArmed { mimoGraphTreatment.userDisarm() }
        try? setProbeStimulusActive(false)
        var inputs = currentLiveGraphInputs
        inputs.generator = nil
        try republishLiveGraph(inputs)
        liveGenerator = nil
    }
}

enum MIMOProbeFeedError: Error, Equatable, LocalizedError {
    case stageArmed
    case generatorBusy
    case notInstalled
    case cueExhausted
    case noStage

    var errorDescription: String? {
        switch self {
        case .stageArmed: return "The measurement stimulus cannot be installed while Room Treatment is armed."
        case .generatorBusy: return "Another test signal is playing; stop it before the treated measurement."
        case .notInstalled: return "The measurement stimulus is not installed."
        case .cueExhausted: return "The measurement stimulus ran out of cues."
        case .noStage: return "Stage a room treatment design before the treated measurement."
        }
    }
}

extension AudioIOEngine: MIMOProbeStimulusFeeding {
    var probeOutputSampleRate: Double? { nChannelTransportSession?.outputFormat.sampleRate }
    var probeStageArmed: Bool { mimoGraphTreatment.isArmed }

    /// The staged design's sources in stage order; source k plays alone as solo k + 1. Every source is addressable: the feed sits
    /// at the stage input, so a sub, a main and a routed speaker are all played the same way. A routed stage's source k is
    /// `routing.speakers[k]` (the plan, the request and the stage agree on order); an unrouted one's is its k-th mask lane.
    func probeSources() -> [MIMOProbeSource] {
        guard let session = nChannelTransportSession, let stage = mimoGraphTreatment.stage else { return [] }
        let roles = session.routePlan.programLayout.roles
        func identity(_ lane: Int) -> MultichannelCalibrationSource {
            lane < roles.count ? .speaker(roles[lane]) : .subwoofer(UInt32(lane - roles.count))
        }
        if stage.routed != nil {
            guard let speakers = speakerRoutingConfiguration?.speakers, speakers.count == stage.sourceLanes.count else { return [] }
            return speakers.enumerated().map { index, speaker in
                let lane = speaker.source.kind == .program ? speaker.source.index : roles.count + speaker.source.index
                let source = identity(lane)
                return MIMOProbeSource(source: source, name: speaker.name.isEmpty ? source.displayName : speaker.name, group: index + 1)
            }
        }
        return stage.sourceLanes.enumerated().map { index, lane in
            MIMOProbeSource(source: identity(lane), name: identity(lane).displayName, group: index + 1)
        }
    }
}
