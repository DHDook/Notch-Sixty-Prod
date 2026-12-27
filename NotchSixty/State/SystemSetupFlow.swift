import Foundation

// E12 S2: guided-setup flow core. Pure Swift value types plus a small driver; no SwiftUI, no
// engine, nothing here runs on an audio thread. The UI (S3 onward) and the real controllers
// plug in through `SystemSetupServices`.

// MARK: - Steps and choices

enum SystemSetupStep: String, Codable, CaseIterable, Sendable {
    case output, topology, levels, microphone, room, measure, alignment, bass, correction, verify, save

    /// Steps whose results depend on the measurement pass (invalidated by a device or rate change).
    var dependsOnMeasurement: Bool {
        switch self {
        case .measure, .alignment, .bass, .correction, .verify: return true
        default: return false
        }
    }

    var index: Int { Self.allCases.firstIndex(of: self)! }
}

enum SystemSetupTopology: String, Codable, CaseIterable, Sendable {
    case stereo, twoPointOne, twoPointTwo
    var hasSubwoofer: Bool { self != .stereo }
}

enum SystemSetupDesignKind: String, Codable, Sendable {
    case minimumPhase, mixedPhase
}

enum SystemSetupDesignStage: String, Codable, Sendable {
    case alignment, bass, correction
    /// The order they are applied in: each builds on the one before.
    static let inOrder: [SystemSetupDesignStage] = [.alignment, .bass, .correction]
}

/// E38 S22: a step preset. `simple` needs no microphone and measures nothing: Output, Speakers, Levels by ear
/// (skippable) and Done (Save). It is the same flow with the measuring steps passed over, not a second flow, and it
/// applies the arrangement, crossover and trims through the production applier. Everything it sets is in `choices`
/// and the profile, so the full preset opened afterwards shows the same state. (Replaces E12 S10's `quick`.)
enum SystemSetupPreset: String, Codable, CaseIterable, Sendable {
    case full, simple

    /// Steps that the preset passes over without asking. Levels by ear belongs to the simple setup only.
    var passedOver: Set<SystemSetupStep> {
        switch self {
        case .full: return [.levels]
        case .simple: return [.room, .microphone, .measure, .alignment, .bass, .correction, .verify]
        }
    }

    var steps: [SystemSetupStep] { SystemSetupStep.allCases.filter { !passedOver.contains($0) } }
}

struct SystemSetupChoices: Codable, Equatable, Sendable {
    /// True when the setup has a DSP-fed subwoofer to align and design bass for.
    var hasDspSubwoofer: Bool {
        if let arrangement { return arrangement.bass == .dspToSubOutputs && arrangement.subwooferCount > 0 }
        return topology?.hasSubwoofer == true
    }

    var outputUID: String?
    var sampleRate: Double?
    var topology: SystemSetupTopology?
    /// E25 S3 (session schema 2): the outputs and speaker arrangement chosen on the Outputs and Speakers steps.
    /// nil with the flag off, where `topology` decides.
    var arrangement: SystemArrangement?
    var microphoneUID: String?
    var microphoneCalibrationFile: String?
    var sweepLevelDBFS: Double?
    var seatNames: [String] = []
    var measurementIDs: [UUID] = []
    var alignmentApplied = false
    var bassApplied = false
    var correctionApplied = false
    var designKind: SystemSetupDesignKind = .minimumPhase
    var verificationPassed: Bool?
    var profileName: String = ""
    /// E12 S11: one verdict per measured seat (nil with `e12.setup-flow` off, and in sessions saved before it).
    var seatVerdicts: [SeatMeasurementVerdict]?
    /// E12 S11: the expert setting for the no-calibration-file correction limit (nil means the default).
    var correctionLimitOverrideHz: Double?
    /// E12 S29: the trial stages that were applied when the setup was closed to continue later. They are taken off
    /// when it closes and applied again, in order, when it resumes (nil when nothing was applied or on a normal run).
    var trialToReapply: [SystemSetupDesignStage]?
    /// E12 S29: the Correction step's mode and sound at close, so the re-applied correction is the one that was tried.
    var correctionModeID: String?
    var correctionTargetID: String?
    /// E38 S5: the Correct choice (nil is level and timing; sessions saved before it decode as nil).
    var correctionKind: RoomCorrectionCorrectionKind?
    /// E12 S29: the Speakers step's crossover, so a resumed session applies the same arrangement.
    /// E12 S29: the measurements were kept aside when the setup was closed, and are put back on resume.
    var keptMeasurements: Bool?
    var crossoverHz: Double?
    var crossoverSlope: CrossoverTopology?
    /// E38 S10 (G45): the Speakers step's crossover phase choice, so a resumed setup offers it again (nil before S10).
    var crossoverPhase: CrossoverPhaseChoice?
    /// E39 S6i: the question the user confirmed for the speakers in use, so a resumed setup puts them back without asking
    /// again. Another question by then goes back to the Speakers step.
    var confirmedLowering: HighPassLowering?
    /// E38 S51: the trims set by ear, so they survive the Speakers step being applied again and a run closed to continue
    /// later. They are stored and play from the system's output device profile, or its routing (E38 S53).
    var byEarTrims: [SystemSetupByEarTrim]?
}

struct SystemSetupByEarTrim: Codable, Equatable, Sendable {
    var role: OutputProgramRole
    var destination: PhysicalOutputEndpoint
    var trimDB: Double
    /// E38 S53: the trim of one driver in the routing (a group of devices or an active crossover).
    var isRoutedWay: Bool?
    /// A routed driver: which one it is, and its level before the run first moved it.
    var driver: String?
    var earlierDB: Double?
}

// MARK: - Refusals

enum SystemSetupRefusal: Error, Equatable, Sendable {
    case notRunning
    case alreadyRunning
    case preconditionNotMet(SystemSetupStep, String)
    case cannotSkip(SystemSetupStep)
    case atFirstStep
    case atLastStep
    case mixedPhaseNeedsVerification
    case missingName

    var reason: String {
        switch self {
        case .notRunning: return "The setup is not running."
        case .alreadyRunning: return "The setup is already running."
        case .preconditionNotMet(_, let why): return why
        case .cannotSkip(let step): return "The \(step.rawValue) step cannot be skipped."
        case .atFirstStep: return "This is the first step."
        case .atLastStep: return "This is the last step; finish to save."
        case .mixedPhaseNeedsVerification:
            return "A mixed-phase correction cannot be saved until verification passes."
        case .missingName: return "Give the profile a name."
        }
    }
}

// MARK: - Flow reducer

struct SystemSetupFlow: Codable, Equatable, Sendable {
    enum Phase: Codable, Equatable, Sendable {
        case idle, running, failed(String), cancelled, finished
    }

    private(set) var phase: Phase = .idle
    private(set) var step: SystemSetupStep = .output
    private(set) var completed: Set<SystemSetupStep> = []
    private(set) var skipped: Set<SystemSetupStep> = []
    var choices = SystemSetupChoices()
    /// State of the selected playback system when the flow started; Cancel restores it exactly.
    private(set) var snapshot: PlaybackSystemState?
    /// Set when a device or rate change reset the measurement steps.
    private(set) var invalidationReason: String?
    /// E12 S10: nil (and absent in sessions saved before S10) means the full preset.
    private var presetStorage: SystemSetupPreset?
    var preset: SystemSetupPreset { presetStorage ?? .full }

    init() {}

    // MARK: Preconditions

    /// Why `step` cannot be left yet, or nil when it can.
    func unmetPrecondition(for step: SystemSetupStep) -> String? {
        let c = choices
        switch step {
        case .output:
            if c.outputUID == nil { return "Choose an output device." }
            if (c.sampleRate ?? 0) <= 0 { return "The output sample rate is unknown." }
        case .topology:
            if c.arrangement == nil && c.topology == nil { return "Say what speakers you have." }
        case .levels:
            break
        case .microphone:
            if c.microphoneUID == nil { return "Choose a measurement microphone." }
            if c.sweepLevelDBFS == nil { return "Set the sweep level first." }
        case .room:
            break
        case .measure:
            if c.seatNames.isEmpty { return "Add at least one seat." }
            if c.measurementIDs.count != c.seatNames.count { return "Measure every seat." }
            if let reason = MeasurementVerdictRules.blockingReason(c.seatVerdicts) { return reason }
        case .alignment:
            if !c.alignmentApplied { return "Apply the alignment first." }
        case .bass:
            if c.hasDspSubwoofer && !c.bassApplied {
                return "Apply the bass design first."
            }
        case .correction:
            if !c.correctionApplied { return "Apply the correction first." }
        case .verify:
            if c.verificationPassed == nil { return "Run the verification first." }
        case .save:
            if c.profileName.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the profile a name." }
        }
        return nil
    }

    /// Room may be skipped; Bass only when there is no subwoofer; Measure never.
    func canSkip(_ step: SystemSetupStep) -> Bool {
        switch step {
        case .room, .levels: return true
        case .bass: return !choices.hasDspSubwoofer
        default: return false
        }
    }

    // MARK: Actions

    mutating func start(
        snapshot: PlaybackSystemState, choices initial: SystemSetupChoices = .init(), preset: SystemSetupPreset = .full
    ) throws {
        guard phase != .running else { throw SystemSetupRefusal.alreadyRunning }
        self = SystemSetupFlow()
        presetStorage = preset == .full ? nil : preset
        skipped = preset.passedOver
        self.snapshot = snapshot
        self.choices = initial
        phase = .running
    }

    mutating func next() throws {
        try requireRunning()
        if let why = unmetPrecondition(for: step) {
            throw SystemSetupRefusal.preconditionNotMet(step, why)
        }
        guard let following = following(step) else {
            throw SystemSetupRefusal.atLastStep
        }
        completed.insert(step)
        skipped.remove(step)
        step = following
    }

    mutating func back() throws {
        try requireRunning()
        guard let previous = previous(step) else { throw SystemSetupRefusal.atFirstStep }
        step = previous
    }

    mutating func skip() throws {
        try requireRunning()
        guard canSkip(step) else { throw SystemSetupRefusal.cannotSkip(step) }
        guard let following = following(step) else { throw SystemSetupRefusal.atLastStep }
        skipped.insert(step)
        step = following
    }

    mutating func fail(_ reason: String) {
        guard phase == .running else { return }
        phase = .failed(reason)
    }

    /// Resume after a failure at the same step.
    mutating func retry() throws {
        guard case .failed = phase else { throw SystemSetupRefusal.notRunning }
        phase = .running
    }

    /// Ends the flow and returns the snapshot the caller must restore.
    mutating func cancel() throws -> PlaybackSystemState? {
        guard phase == .running || { if case .failed = phase { return true } else { return false } }() else {
            throw SystemSetupRefusal.notRunning
        }
        phase = .cancelled
        return snapshot
    }

    /// Validates the Save step. The caller saves the profile, then the flow is finished.
    mutating func finish() throws {
        try requireRunning()
        guard step == .save else { throw SystemSetupRefusal.preconditionNotMet(step, "Not at the Save step.") }
        if unmetPrecondition(for: .save) != nil { throw SystemSetupRefusal.missingName }
        if choices.designKind == .mixedPhase && choices.verificationPassed != true {
            throw SystemSetupRefusal.mixedPhaseNeedsVerification
        }
        completed.insert(.save)
        phase = .finished
    }

    /// True when the saved profile must be labelled "Not verified".
    var savesAsNotVerified: Bool { preset != .simple && choices.verificationPassed != true }

    /// A failed verification clears the correction and returns to the Correction step.
    mutating func verificationFailed(reason: String) {
        choices.correctionApplied = false
        choices.verificationPassed = nil
        completed.subtract([.correction, .verify])
        step = .correction
        invalidationReason = reason
    }

    /// E24 S9: the listener kept the other design after the blind ABX. The kept design has not been measured, so the
    /// flow goes back to Verify and Save stays blocked until that passes.
    mutating func keptDifferentDesign(_ kind: SystemSetupDesignKind) {
        choices.designKind = kind
        choices.verificationPassed = nil
        completed.subtract([.verify])
        step = .verify
        invalidationReason = "Verify the kept design before saving."
    }

    /// Output device or rate changed: drop everything that came from measuring.
    mutating func outputConfigurationChanged(outputUID: String?, sampleRate: Double?) {
        let changed = outputUID != choices.outputUID || sampleRate != choices.sampleRate
        guard changed else { return }
        let hadMeasurement = !choices.measurementIDs.isEmpty || step.dependsOnMeasurement
        choices.outputUID = outputUID
        choices.sampleRate = sampleRate
        guard hadMeasurement else { return }
        choices.measurementIDs = []
        choices.alignmentApplied = false
        choices.bassApplied = false
        choices.correctionApplied = false
        choices.verificationPassed = nil
        completed.subtract(SystemSetupStep.allCases.filter(\.dependsOnMeasurement))
        skipped.subtract(SystemSetupStep.allCases.filter(\.dependsOnMeasurement))
        if step.index > SystemSetupStep.measure.index { step = .measure }
        invalidationReason = "The output device or sample rate changed, so the measurements were discarded. Measure again."
    }

    /// A resumed session whose measurements are no longer held (the session stores only their IDs) goes
    /// back to the Measure step, and says why.
    mutating func resumed(measurementsAvailable: Bool) {
        guard phase == .running, step.index > SystemSetupStep.measure.index, !measurementsAvailable else { return }
        choices.measurementIDs = []
        choices.alignmentApplied = false
        choices.bassApplied = false
        choices.correctionApplied = false
        choices.verificationPassed = nil
        completed.subtract(SystemSetupStep.allCases.filter(\.dependsOnMeasurement))
        skipped.subtract(SystemSetupStep.allCases.filter(\.dependsOnMeasurement))
        step = .measure
        invalidationReason = "The measurements were not kept, so the setup resumed at Measure seats."
    }

    /// E12 S29: a finished step can be reopened. Nothing it set is undone; later steps stay finished.
    mutating func reopen(_ target: SystemSetupStep) throws {
        try requireRunning()
        guard completed.contains(target), !preset.passedOver.contains(target) else {
            throw SystemSetupRefusal.preconditionNotMet(target, "Finish the steps before this one first.")
        }
        step = target
    }

    /// E39 S6g: a run resumed after its settings were put back starts from the system as it is now.
    mutating func rebase(on snapshot: PlaybackSystemState) { self.snapshot = snapshot }

    /// E12 S29: "Close and continue later" took the trial settings off. What applying them set is earned again when
    /// the session resumes; Save and Verify wait for that.
    mutating func trialSuspended() {
        guard phase == .running else { return }
        choices.alignmentApplied = false
        choices.bassApplied = false
        choices.correctionApplied = false
        choices.verificationPassed = nil
        completed.subtract([.verify])
        if step == .save { step = .verify }
    }

    /// E12 S29: a trial stage could not be applied again on resume; the flow goes back to that stage and says why.
    mutating func trialReapplyFailed(_ stage: SystemSetupDesignStage, reason: String) {
        guard phase == .running else { return }
        let target: SystemSetupStep
        switch stage {
        case .alignment: target = .alignment
        case .bass: target = .bass
        case .correction: target = .correction
        }
        let later = SystemSetupStep.allCases.filter { $0.index >= target.index && $0 != .save }
        completed.subtract(later)
        choices.alignmentApplied = choices.alignmentApplied && target.index > SystemSetupStep.alignment.index
        choices.bassApplied = choices.bassApplied && target.index > SystemSetupStep.bass.index
        choices.correctionApplied = false
        choices.verificationPassed = nil
        if step.index > target.index { step = target }
        invalidationReason = reason
    }

    /// E25 S3: a schema-1 session whose subwoofer cannot keep its output resumes at Speakers, and says why.
    mutating func resumeAtSpeakers(note: String) {
        guard phase == .running else { return }
        if step.index > SystemSetupStep.topology.index {
            let later = SystemSetupStep.allCases.filter { $0.index >= SystemSetupStep.topology.index }
            completed.subtract(later)
            skipped.subtract(later)
            choices.measurementIDs = []
            choices.alignmentApplied = false
            choices.bassApplied = false
            choices.correctionApplied = false
            choices.verificationPassed = nil
            step = .topology
        }
        invalidationReason = note
    }

    /// E38 S22: the simple setup becomes the full flow in place. The measuring steps are no longer passed over, so Next
    /// reaches them; nothing already chosen changes.
    mutating func openFullSetup() throws {
        try requireRunning()
        skipped.subtract(preset.passedOver)
        presetStorage = nil
        skipped.insert(.levels)
    }

    // MARK: Helpers

    /// The step after `step` in this flow's preset.
    func following(_ step: SystemSetupStep) -> SystemSetupStep? {
        var candidate = Self.after(step)
        while let c = candidate, preset.passedOver.contains(c) { candidate = Self.after(c) }
        return candidate
    }

    /// The step before `step` in this flow's preset.
    func previous(_ step: SystemSetupStep) -> SystemSetupStep? {
        var candidate = Self.before(step)
        while let c = candidate, preset.passedOver.contains(c) { candidate = Self.before(c) }
        return candidate
    }

    private func requireRunning() throws {
        guard phase == .running else { throw SystemSetupRefusal.notRunning }
    }

    static func after(_ step: SystemSetupStep) -> SystemSetupStep? {
        let all = SystemSetupStep.allCases
        let i = step.index + 1
        return i < all.count ? all[i] : nil
    }

    static func before(_ step: SystemSetupStep) -> SystemSetupStep? {
        let i = step.index - 1
        return i >= 0 ? SystemSetupStep.allCases[i] : nil
    }
}

// MARK: - Services

struct SystemSetupMeasurementRecord: Equatable, Sendable {
    var id: UUID
    var seatIndex: Int
    var sampleRate: Double
}

struct SystemSetupVerificationReport: Codable, Equatable, Sendable {
    var passed: Bool
    var predictedErrorDB: Double
    var measuredErrorDB: Double
    var sampleRate: Double
    /// E12 S30: the banded response behind the two errors, for the Verify graph. Optional, so stored sessions still decode.
    var centresHz: [Double]? = nil
    var predictedDB: [Double]? = nil
    var measuredDB: [Double]? = nil
    /// E24 S13c (G10): the check's sweep dropped out in its retake as well and was kept with this warning.
    var captureWarning: String? = nil
}

/// The work behind each step. The real implementation wraps the calibration and room-correction
/// controllers (S3 onward); tests use `SimulatedSystemSetupServices`.
protocol SystemSetupServices: SystemSetupSeatMeasuring {
    /// Returns the trial state for the stage, built from `state` and the measurement records.
    func design(
        stage: SystemSetupDesignStage,
        records: [SystemSetupMeasurementRecord],
        state: PlaybackSystemState
    ) async throws -> PlaybackSystemState
    func apply(_ state: PlaybackSystemState) async throws
    func revert(to snapshot: PlaybackSystemState) async throws
    func verify(
        state: PlaybackSystemState,
        records: [SystemSetupMeasurementRecord]
    ) async throws -> SystemSetupVerificationReport
    func save(
        name: String,
        state: PlaybackSystemState,
        report: SystemSetupVerificationReport?
    ) async throws -> PlaybackSystemProfile
}

// MARK: - Session persistence

/// Schema 2 session: step and choices (E25 S3 adds the arrangement) and measurement IDs, never audio buffers.
/// Schema 1 sessions still load; `choices.arrangement` is nil and the model derives it on resume.
struct SystemSetupSession: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion = SystemSetupSession.currentSchemaVersion
    var playbackSystemKey: String
    var updatedAt: Date
    var flow: SystemSetupFlow
    /// E39 S6g: the speaker setup from before the run. Absent with `e39.multi-dac` off and in sessions saved before S6g,
    /// which have only the flow's own snapshot; such a session does not know its earlier wiring (G43).
    var before: SystemSetupEarlierSetup?
    /// E39 S6i (G108): the run as it was, while it waits on the Speakers step for a device that is not connected. Its
    /// measurements are kept beside the session. It goes on once the same speakers are in use. nil in older sessions.
    var parked: SystemSetupFlow?

    init(playbackSystemKey: String, updatedAt: Date, flow: SystemSetupFlow, before: SystemSetupEarlierSetup? = nil,
         parked: SystemSetupFlow? = nil) {
        self.before = before
        self.parked = parked
        self.playbackSystemKey = playbackSystemKey
        self.updatedAt = updatedAt
        self.flow = flow
    }
}

/// E39 S6g: what a run puts back when it is cancelled, closed or set aside.
struct SystemSetupEarlierSetup: Codable, Equatable, Sendable {
    var setup: SpeakerSetupState
    /// What the Playback System had stored, when that is known: a snapshot or a seat preset can play without being stored.
    var stored: SpeakerSetupState?
    /// The system has this setup now: the run has written nothing yet, or has put it back. Then there is nothing to put
    /// back, and what the user has changed since stays. Saved as false before the first write.
    var inEffect: Bool
    /// E39 S6i (G110): the wiring and levels this run played and then changed, newest first, so a speaker that was aligned
    /// and switched off comes back at its aligned level. nil in a session saved before S6i.
    var played: [SpeakerSetupState]?

    static let maximumPlayed = 4

    /// Adds what plays now, before the run changes it. The last setup on each device, and on each
    /// set of devices, always stays, so a run that comes back to it never takes an older one for it.
    mutating func notePlayed(_ setup: SpeakerSetupState) {
        var kept = SpeakerSetupState()
        kept.arrangement = setup.arrangement
        kept.routing = setup.routing
        kept.outputDeviceProfile = setup.outputDeviceProfile
        kept.stereoAlignment = setup.stereoAlignment
        kept.selectedOutputUID = setup.selectedOutputUID
        var seen = Set<Set<String>>()
        played = ([kept] + (played ?? []).filter { $0 != kept }).enumerated().filter { index, one in
            let isLast = seen.insert(one.playedDeviceUIDs).inserted
            return isLast || index < Self.maximumPlayed
        }.map(\.element)
    }
}

struct SystemSetupSessionStore: Sendable {
    let directory: URL

    /// Default location: Application Support/NotchSixty/SystemSetup.
    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NotchSixty/SystemSetup", isDirectory: true)
    }

    private func url(for key: String) -> URL {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "_" }.joined()
        return directory.appendingPathComponent("session-\(safe).json")
    }

    func save(_ session: SystemSetupSession) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(session).write(to: url(for: session.playbackSystemKey), options: .atomic)
    }

    /// Nil when there is no session or it is unreadable or from a newer schema.
    func load(key: String) -> SystemSetupSession? {
        guard let data = try? Data(contentsOf: url(for: key)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var session = try? decoder.decode(SystemSetupSession.self, from: data),
              session.schemaVersion <= SystemSetupSession.currentSchemaVersion else { return nil }
        // What a session puts back is numbered as its system is (E39 S6c, G23).
        if let snapshot = session.flow.snapshot { session.flow.rebase(on: snapshot.numberingLanesWithLFE) }
        if var before = session.before {
            before.setup = before.setup.numberingLanesWithLFE
            before.stored = before.stored?.numberingLanesWithLFE
            before.played = before.played?.map(\.numberingLanesWithLFE)
            session.before = before
        }
        if let snapshot = session.parked?.snapshot { session.parked?.rebase(on: snapshot.numberingLanesWithLFE) }
        return session
    }

    func delete(key: String) {
        try? FileManager.default.removeItem(at: url(for: key))
    }
}

// E12 S31: shortcut entry (see `SystemSetupEntry`).
extension SystemSetupFlow {
    /// Opens the flow at `target`, marking every earlier step of this run finished. The caller has already put the
    /// choices those steps would have made in `choices`.
    mutating func startAt(_ target: SystemSetupStep) throws {
        guard phase == .running else { throw SystemSetupRefusal.notRunning }
        var cursor: SystemSetupStep? = .output
        while let step = cursor, step != target {
            if !preset.passedOver.contains(step) { completed.insert(step) }
            cursor = following(step)
        }
        step = target
    }
}
