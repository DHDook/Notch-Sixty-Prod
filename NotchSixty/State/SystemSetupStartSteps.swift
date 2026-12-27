import Foundation

// E12 S3: pure logic behind the first steps of the guided setup (Output, Topology, Microphone and
// level). No SwiftUI, no engine, nothing here runs on an audio thread; the flow view feeds these
// values to the existing profile and generator paths.

// MARK: - Topology presets (design note 4)

/// What the Topology step writes. Today's routing supports a stereo pair with an optional
/// bass-managed subwoofer; E8 replaces the crossover controls, the contract (a bass-management
/// configuration) stays.
struct SystemSetupTopologyPreset: Equatable, Sendable {
    static let crossoverRangeHz = BassManagementConfiguration.frequencyRange
    static let defaultCrossoverHz = 80.0
    static let defaultSlope: CrossoverTopology = .linkwitzRiley24

    var topology: SystemSetupTopology
    var crossoverHz = SystemSetupTopologyPreset.defaultCrossoverHz
    var slope: CrossoverTopology = SystemSetupTopologyPreset.defaultSlope
    /// E38 S9: the crossover phase choice, its latency budget and Video mode (stored on bass management).
    var phase = CrossoverPhaseChoice()

    var title: String {
        switch topology {
        case .stereo: return "2.0 stereo speakers"
        case .twoPointOne: return "2.1 stereo speakers and one subwoofer"
        case .twoPointTwo: return "2.2 stereo speakers and two subwoofers"
        }
    }

    func writeCrossover(to bass: inout BassManagementConfiguration) {
        bass.frequencyHz = min(max(crossoverHz, Self.crossoverRangeHz.lowerBound), Self.crossoverRangeHz.upperBound)
        bass.topology = slope
        phase.write(to: &bass)
    }

    /// Returns `state` with the preset's bass management applied. Nothing else is touched; in
    /// particular no legacy output mode (E8 A2a), no routing, correction, ANC or Active Acoustics setting changes.
    func applying(to state: PlaybackSystemState) -> PlaybackSystemState {
        var next = state
        var bass = state.bassManagement
        if topology.hasSubwoofer {
            bass.enabled = true
            writeCrossover(to: &bass)
        } else {
            bass.enabled = false
        }
        next.bassManagement = bass
        return next
    }

    /// The topology a state already describes, for pre-filling the step.
    static func current(from state: PlaybackSystemState) -> SystemSetupTopologyPreset {
        let bass = state.bassManagement
        guard bass.enabled else { return SystemSetupTopologyPreset(topology: .stereo) }
        return SystemSetupTopologyPreset(
            topology: .twoPointOne, crossoverHz: bass.frequencyHz, slope: bass.topology, phase: CrossoverPhaseChoice(bass))
    }
}

// MARK: - Level plan (design note 5)

/// Safe level ramp for the Level step: band-limited pink noise from the E11 generator, starting at
/// -40 dBFS, raised only on user request, never above the generator ceiling.
struct SystemSetupLevelPlan: Equatable, Sendable {
    static let startLevelDB = -40.0
    static let rampStepDB = 3.0
    static let targetSPLdBC = 75.0
    static let minimumSweepLevelDB = -60.0

    /// The LFE channel starts lower and is band-limited to bass (E12 S4a).
    static let lfeStartLevelDB = -50.0
    static let lfeHighHz = 120.0

    private(set) var levelDB = SystemSetupLevelPlan.startLevelDB
    /// Which program lanes the noise plays on. Default: every lane except the LFE.
    private(set) var target: SignalGeneratorLaneSelection = .allProgram(includeLFE: false)
    private(set) var targetIsLFE = false
    /// The level the user settled on for each single lane (informational; the sweep level comes from the SPL reading).
    private(set) var recordedLevelsDB: [Int: Double] = [:]

    /// True when the noise reaches the LFE together with other lanes. One parameter set serves every lane, so this
    /// pass is full band at the LFE-safe level and the UI must warn that full-band noise goes to the sub.
    var showsFullBandLFEWarning: Bool {
        if case .allProgram(let includeLFE) = target { return includeLFE }
        return false
    }

    private var startLevelForTarget: Double {
        (targetIsLFE || showsFullBandLFEWarning) ? Self.lfeStartLevelDB : Self.startLevelDB
    }

    /// Switches the noise to another lane (or all lanes) and drops back to that target's starting level, or the level
    /// already recorded for that lane. Never carries a raised level onto a new channel (`selectByEarTarget` does, on
    /// purpose: speakers can only be compared at one level).
    mutating func selectTarget(_ newTarget: SignalGeneratorLaneSelection, isLFE: Bool) {
        target = newTarget
        targetIsLFE = isLFE
        if case .lane(let lane) = newTarget, let recorded = recordedLevelsDB[lane] {
            levelDB = min(recorded, Self.ceilingDB)
        } else {
            levelDB = startLevelForTarget
        }
    }

    /// The by-ear tone's level on the speakers of a wide layout, the same on each of them.
    private var byEarSpeakerLevelDB: Double?

    /// E38 S51: moves the by-ear tone to another lane inside the safe range. A speaker gets the level the speaker before
    /// it played at; the LFE keeps its own.
    mutating func selectByEarTarget(lane: Int, isLFE: Bool) {
        if case .lane = target, !targetIsLFE { byEarSpeakerLevelDB = levelDB }
        recordLevel()
        selectTarget(.lane(lane), isLFE: isLFE)
        if !isLFE { levelDB = byEarSpeakerLevelDB ?? Self.byEarFloorDB }
        enterByEarRange()
    }

    /// Remembers the current level for the selected lane.
    mutating func recordLevel() {
        if case .lane(let lane) = target { recordedLevelsDB[lane] = levelDB }
    }

    /// The generator's own ceiling (never above -6 dBFS).
    static var ceilingDB: Double { SignalGeneratorSettings.hardCeilingDB }

    var atCeiling: Bool { levelDB >= Self.ceilingDB }

    /// One user-requested step up; stops at the ceiling.
    mutating func raise() {
        levelDB = min(levelDB + Self.rampStepDB, Self.ceilingDB)
    }

    /// E12 S31: one automatic step of `step` dB (never more than the manual step); stops at the ceiling.
    mutating func raise(byDB step: Double) {
        levelDB = min(levelDB + min(max(step, 0), Self.rampStepDB), Self.ceilingDB)
    }

    /// E38 S22: the safe range for the by-ear tone (owner E11 G3: -30 to -6 dBFS). The ceiling is the generator's own.
    static let byEarFloorDB = -30.0

    /// Puts the level inside the by-ear range (a tone never starts below the floor or above the ceiling).
    mutating func enterByEarRange() { levelDB = min(max(levelDB, Self.byEarFloorDB), Self.ceilingDB) }

    /// One step down, never below the by-ear floor.
    mutating func lowerByEar() { levelDB = max(levelDB - Self.rampStepDB, Self.byEarFloorDB) }

    mutating func lower() {
        levelDB = max(levelDB - Self.rampStepDB, Self.minimumSweepLevelDB)
    }

    mutating func reset() { levelDB = startLevelForTarget }

    /// Generator settings for the current level: band-limited pink noise at the ceiling-clamped level.
    func generatorSettings(sampleRate: Double = 48_000) -> SignalGeneratorSettings {
        var settings = SignalGeneratorSettings()
        settings.highHz = min(settings.highHz, 0.45 * sampleRate)
        settings.kind = .bandLimitedPink
        if targetIsLFE { settings.highHz = min(settings.highHz, Self.lfeHighHz) }
        settings.levelDB = levelDB
        settings.ceilingDB = Self.ceilingDB
        return settings
    }

    /// The sweep level that would give about `targetSPLdBC` at the main seat, from a C-weighted SPL
    /// reading taken while the noise played at the current level. Clamped to the ceiling and floor.
    func sweepLevel(measuredSPLdBC: Double, targetSPLdBC: Double = SystemSetupLevelPlan.targetSPLdBC) -> Double {
        guard measuredSPLdBC.isFinite else { return levelDB }
        let wanted = levelDB + (targetSPLdBC - measuredSPLdBC)
        return min(max(wanted, Self.minimumSweepLevelDB), Self.ceilingDB)
    }
}

// MARK: - Entry points (design note 10)

enum SystemSetupEntryPolicy {
    enum Availability: Equatable, Sendable {
        /// Flag off or nothing to offer.
        case hidden
        /// Headphone outputs are pointed at the Headphones workspace instead.
        case headphonesPointer
        case offer
        /// E12 S31: the system is already set up and verified; the card offers the three shortcuts.
        case setUp
    }

    static func isHeadphoneOutput(name: String?, uid: String?, state: PlaybackSystemState?) -> Bool {
        if let profile = state?.headphoneDeviceProfile, profile.enabled,
           profile.outputDeviceUID == nil || profile.outputDeviceUID == uid {
            return true
        }
        let lowered = (name ?? "").lowercased()
        return ["headphone", "airpods", "earbuds", "earphone", "buds", "headset"].contains { lowered.contains($0) }
    }

    /// Whether the "Set up my system" card shows for the selected output.
    static func availability(
        outputName: String?,
        outputUID: String?,
        state: PlaybackSystemState?,
        calibration: SystemCalibrationStatus,
        offersShortcuts: Bool = false,
        bannerHidden: Bool = false
    ) -> Availability {
        guard outputUID != nil else { return .hidden }
        if isHeadphoneOutput(name: outputName, uid: outputUID, state: state) { return .headphonesPointer }
        if case .verified = calibration { return offersShortcuts ? .setUp : .hidden }
        // E38 S25: a finished or dismissed banner stays hidden for this system.
        return bannerHidden ? .hidden : .offer
    }
}

/// E38 S25: remembers, per system (the saved system profile's ID), that a Simple or Full setup finished or that the
/// "Set up my system" banner was dismissed. A new or different system shows the banner again. Settings storage only.
struct SystemSetupBannerStore {
    /// Stands for the current system before any profile has been saved.
    static let unsavedID = "unsaved"

    var defaults: UserDefaults = ProductProcessEnvironment.preferences

    private func key(_ id: UUID?) -> String { id?.uuidString ?? Self.unsavedID }
    private func contains(_ list: String, _ id: UUID?) -> Bool {
        (defaults.stringArray(forKey: list) ?? []).contains(key(id))
    }
    private func insert(_ list: String, _ id: UUID?) {
        var all = defaults.stringArray(forKey: list) ?? []
        if !all.contains(key(id)) { all.append(key(id)) }
        defaults.set(all, forKey: list)
    }

    func isHidden(systemID: UUID?) -> Bool {
        contains(PreferenceKeys.Application.setupBannerFinishedSystems, systemID)
            || contains(PreferenceKeys.Application.setupBannerDismissedSystems, systemID)
    }
    func markFinished(systemID: UUID?) { insert(PreferenceKeys.Application.setupBannerFinishedSystems, systemID) }
    func dismiss(systemID: UUID?) { insert(PreferenceKeys.Application.setupBannerDismissedSystems, systemID) }
}

/// E38 S25: the Simple setup and Full setup launch actions shown on the Speakers page.
struct SystemSetupLaunchActions {
    struct Item { let title: String; let help: String; let action: () -> Void }
    let items: [Item]

    init(startSimple: (() -> Void)?, startFull: @escaping () -> Void) {
        var items: [Item] = []
        if let startSimple {
            items.append(Item(
                title: "Simple setup",
                help: "A few minutes, no microphone and no measuring: output, speakers, crossover and levels by ear.",
                action: startSimple))
        }
        items.append(Item(
            title: "Full setup", help: "Measures your room in one guided flow with a microphone.", action: startFull))
        self.items = items
    }
}
