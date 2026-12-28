import Combine
import SwiftUI
import UniformTypeIdentifiers

// E12 S29: split out of ProductionSystemSetupFlowView.swift with no change in behaviour.

/// Drives the reducer from the UI. Topology is written through the profile API when the user
/// leaves that step; Cancel restores the bass-management snapshot exactly.
@MainActor
final class SystemSetupFlowModel: ObservableObject, SpeakerArrangementEditing {
    @Published var flow = SystemSetupFlow()
    @Published var topologyPreset = SystemSetupTopologyPreset(topology: .stereo)
    /// E38 S9: set from `e38.crossover-phase-modes`; tests switch it directly. The wizard writes the choice with the
    /// rest of the topology when the Speakers step is left.
    var crossoverPhaseEnabled = FeatureFlags().isEnabled(.crossoverPhaseModes)
    /// E39 S4: `e39.multi-dac`, read by Swift only. Off: one output device, as before.
    var outputGroupsEnabled = FeatureFlags().isEnabled(.multiDAC)
    var crossoverPhaseContext: CrossoverPhaseContext? {
        crossoverPhaseEnabled ? .current(engine: engine, notice: crossoverPhaseNotice) : nil
    }
    /// E38 S10 (G45, Q18): the guided step's notice: the phase picked here differs from the one playing and the stored
    /// room correction corrects timing. A notice, never a refusal.
    var crossoverPhaseNotice: String? {
        let playing = CrossoverPhaseResolver.requestedMode(engine.bassManagementConfiguration)
        guard topologyPreset.phase.mode != playing,
              CrossoverPhaseNotice.applies(to: engine.roomCorrectionConfiguration) else { return nil }
        return CrossoverPhaseNotice.message
    }
    /// E25 S3: the Speakers step's choices (layout, subs, bass handling); the arrangement is rebuilt from them.
    @Published var speakerChoices = SystemSetupSpeakerChoices()
    @Published private(set) var level = SystemSetupLevelPlan()
    @Published var message: String?
    @Published private(set) var alignment: SystemSetupAlignment?
    @Published private(set) var noiseIsPlaying = false
    @Published private(set) var isMeasuring = false
    @Published private(set) var bass: SystemSetupBassDesign?
    /// E25 S4: class C's mono-bass crossover designed from the feeds, and the bass settings it replaced.
    @Published private(set) var monoBass: SystemSetupMonoBassDesign?
    private var bassManagementBeforeMono: BassManagementConfiguration?
    @Published var correctionMode = SystemSetupCorrectionMode.default
    /// E38 S5 (I2, Q9): the "Correct" choice, level and timing or timing only. Read through `effectiveCorrectionKind`.
    @Published private(set) var correctionKind = RoomCorrectionCorrectionKind.levelAndTiming
    /// E38 S5: set from `e38.timing-only-correction`; tests switch it directly. Off hides the choice.
    var timingOnlyEnabled = FeatureFlags().isEnabled(.timingOnlyCorrection)
    /// E38 S12 (I5): set from `e38.crossover-suggest`; tests switch it directly. Off: no suggestion line, and the bass
    /// design keeps the optimiser's default split.
    var crossoverSuggestEnabled = FeatureFlags().isEnabled(.crossoverSuggest)
    /// E38 S12: the Bass step's "Suggested: 90 Hz (2.1 dB; now 3.4 dB)" line; nil hides it.
    @Published private(set) var crossoverSuggestion: CrossoverSuggestionLine?
    /// E38 S12: the running suggestion scan (tests await it); a newer scan supersedes an older one.
    private(set) var crossoverSuggestionTask: Task<Void, Never>?
    private var crossoverSuggestionGeneration = 0
    /// E38 S5: plans the timing-only install at every output rate, off the main actor (the all-pass check refuses a
    /// plan that changes level). Tests inject a refusal.
    var timingOnlyPlans: @Sendable (RoomCorrectionLaneInstall, [Double], RoomCorrectionRateCache) throws -> Void = {
        install, rates, cache in
        _ = try RoomCorrectionTimingOnlyPlanner.plans(for: install.design, sampleRates: rates, cache: cache)
    }
    @Published var correctionTarget = SystemSetupCorrectionTarget.default
    /// Built-in sounds plus the target library's saved and imported room targets (E13 S1).
    @Published private(set) var correctionTargetChoices = SystemSetupCorrectionTarget.all
    @Published private(set) var seatPredictions: [SystemSetupSeatPrediction] = []
    /// E12 S30: what Apply predicted, for the Correction graph, and the graphs' detail (simple: one curve per line of the story).
    @Published private(set) var correctionPrediction: SystemSetupGraphBuilder.CorrectionPrediction?
    @Published var graphDetail = SystemSetupGraphDetail.expert
    @Published private(set) var correctionIsPrepared = false
    @Published private(set) var verificationReport: SystemSetupVerificationReport?
    @Published private(set) var verificationSummary: SystemSetupVerificationSummary?
    @Published private(set) var isVerifying = false
    @Published private(set) var roomInsights: [SystemSetupRoomInsight] = []
    @Published private(set) var savedProfileName: String?
    /// E24 S9: the open blind ABX (Save step), its preparation state and why it cannot open.
    @Published private(set) var abx: RoomCorrectionABXController?
    @Published private(set) var abxPreparing = false
    @Published var abxMixedFitsEveryRate = true
    /// E12 S29: shown in a dialog that stays until dismissed when Cancel or Close could not put the old settings back.
    @Published var restoreFailure: String?
    /// E12 S29: the page after Save, and the before/after state of its "Compare before and after" button.
    @Published private(set) var summary: SystemSetupSummary?
    @Published private(set) var comparingBefore = false
    /// E12 S29: true while a resumed session applies its trial settings again; Next waits for it.
    @Published private(set) var isReapplying = false
    private(set) var reapplyTask: Task<Void, Never>?
    /// E39 S6f (G103): the Playback System this run started with, and what tells a finished wait that the run is over
    /// (`runRevision`) or that another system was selected meanwhile (`awayCount`). See `+SystemBinding`.
    private(set) var startingSystem: StartingSystem?
    private(set) var runRevision = 0
    private(set) var awayCount = 0
    /// E39 S6g (`+SetupChange`): the speaker setup from before the run, and whether it is what plays now. Saved with the
    /// session before the run's first write; nil with `e39.multi-dac` off and in sessions saved before S6g.
    var earlierSetup: SystemSetupEarlierSetup?
    /// E39 S6i (G108): see `SystemSetupSession.parked`.
    var parkedRun: SystemSetupFlow?
    /// E39 S6i (G107): puts the earlier settings back once more, offered in the alert that says it did not work.
    var restoreRetry: (() -> Void)?
    /// Why everything waits while playback starts again with a changed setup; nil otherwise.
    @Published var setupChangeText: String?
    var setupChangeTask: Task<Void, Never>?
    /// The speakers or the output were chosen anew and Next on Speakers has not applied them yet.
    var speakersPending = false
    /// Cancel or Close is putting the earlier settings back; the window closes when it is done.
    @Published var isLeaving = false
    /// The alert after leaving is about something else than settings that could not be put back.
    @Published var earlierSettingsAreBack = false
    /// G87/G97: the speakers would lower a tweeter's high-pass by more than an octave; the view asks.
    @Published var pendingLowering: HighPassLowering?
    /// What was asked: the dialog clears `pendingLowering` before it reports the answer.
    var askedLowering: HighPassLowering?
    /// Nil before `begin` and after Close: a closed run is still `running` on disk, but a selection must not go on with it.
    var selectedSystemWatch: AnyCancellable?

    let engine: AudioIOEngine
    let profiles: ProductProfileController
    /// E38 S25: where a finished setup is remembered so the Dashboard banner hides for this system.
    var bannerStore = SystemSetupBannerStore()
    let microphone: RoomCorrectionCalibrationController
    let calibration: MultichannelCalibrationController
    private let fullNoise: SystemSetupNoisePlaying
    /// E38 S22: the simple setup's tone plays through the engine's live graph only, so no microphone session opens.
    private let toneNoise: SystemSetupNoisePlaying
    private var noise: SystemSetupNoisePlaying { flow.preset == .simple ? toneNoise : fullNoise }
    /// The Level step's meter; the level session feeds it while noise plays.
    let levelMonitor: MeasurementInputMonitor
    private let laneChoices: @MainActor () -> [(index: Int, name: String, isLFE: Bool)]
    /// The flow's own Room Correction project (its own folder), so it never overwrites the project
    /// the user keeps in the Room Correction workspace.
    let roomProjects: RoomCorrectionProjectController
    private var settingsBeforeBass: MeasurementCalibrationSnapshot?
    /// G50: Alignment was applied on top of the bass step, so the sub levels in force are its own, not the bass step's.
    private var alignmentFollowsBass = false
    /// E39 S6b: what Alignment changed, for Revert.
    var settingsBeforeAlignment: MeasurementCalibrationSnapshot?
    /// E24 S3c: what Bass Apply replaced (the room configuration and its summary), the room-only lane design that
    /// Correction produced, and the bass design's grids; the installed `lanes` is always their composition.
    private var roomBeforeBass: (configuration: RoomCorrectionConfiguration, summary: RoomCorrectionCalibrationSummary?)?
    private(set) var roomOnlyInstall: RoomCorrectionLaneInstall?
    /// E38 S3: why the last lane design did not use the moving-mic source as asked (stale, or mixed-phase refused).
    private(set) var laneSourceNotice: String?
    var bassLanePlan: RoomCorrectionBassApplyPlan?
    private let verifier: SystemSetupPostApplyMeasuring
    private let seats: SystemSetupSeatMeasuring
    let sessions: SystemSetupSessionStore
    private var verificationTask: Task<Void, Never>?
    private let abxPlayer: RoomCorrectionABXPlaying
    private let abxDirectory: URL
    private let abxSwitchHold: TimeInterval
    /// The two room-only designs the open ABX compares (minimum and mixed phase); Keep applies one of them.
    private var abxRooms: (minimum: RoomCorrectionLaneInstall, mixed: RoomCorrectionLaneInstall)?
    /// E38 S5: true while the open ABX compares correction off (A) against timing only (B).
    @Published private(set) var abxIsTimingOnly = false
    /// The running measure task, so Stop can cancel the seat measurer's pass.
    private var measureTask: Task<Void, Never>?
    static let verificationTimeoutSeconds = 60.0

    init(engine: AudioIOEngine, profiles: ProductProfileController, microphone: RoomCorrectionCalibrationController,
         calibration: MultichannelCalibrationController,
         services: ProductionSystemSetupServices? = nil,
         sessions: SystemSetupSessionStore = SystemSetupSessionStore(directory: SystemSetupSessionStore.defaultDirectory()),
         roomProjectsDirectory: URL = SystemSetupSessionStore.defaultDirectory()
             .appendingPathComponent("RoomCorrection", isDirectory: true),
         abxDirectory: URL? = nil, abxSwitchHold: TimeInterval = ComparisonSwitchTiming.fixedSeconds) {
        self.abxSwitchHold = abxSwitchHold
        let services = services ?? ProductionSystemSetupServices.production(
            engine: engine, profiles: profiles, microphone: microphone, calibration: calibration)
        self.seats = services.seats
        self.verifier = services.verifier
        self.sessions = sessions
        self.engine = engine
        self.profiles = profiles
        self.microphone = microphone
        self.calibration = calibration
        self.fullNoise = services.noise
        self.toneNoise = EngineSystemSetupNoisePlayer(host: engine)
        self.levelMonitor = services.monitor
        self.abxPlayer = services.abx
        self.abxDirectory = abxDirectory ?? RoomCorrectionABXLog.defaultDirectory()
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-ABX", isDirectory: true)
        self.laneChoices = services.laneChoices
        self.roomProjects = RoomCorrectionProjectController(
            profiles: profiles,
            store: RoomCorrectionProjectStore(rootDirectory: roomProjectsDirectory))
        fullNoise.setStopHandler { [weak self] reason in self?.noiseEndedOnItsOwn(reason) }
        services.measurer.candidateProvider = { [weak self] rate in
            guard let self else { throw SystemSetupVerificationError.couldNotMeasure("The setup window closed.") }
            return try self.verificationCandidate(sampleRate: rate)
        }
        // E15 S6: a new system for a wireless output starts with the no-added-delay correction mode (design note 15).
        correctionMode = WirelessOutputPolicy.defaultCorrectionMode(
            transport: engine.selectedOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput))
    }

    /// The selection is stored right after this returns, so what acts on it runs in the next turn.
    func selectedSystemWillBe(_ id: UUID?) {
        guard isRunning, let startingSystem else { return }
        if id != startingSystem.id {
            awayCount += 1
            correctionIsPrepared = false // the project controller follows the selection
            Task { [weak self] in self?.leftOwnSystem() }
        } else if anotherSystemIsSelected {
            Task { [weak self] in self?.returnedToOwnSystem() }
        }
    }

    private func leftOwnSystem() {
        guard selectedSystemWatch != nil, anotherSystemIsSelected else { return }
        stopEverythingRunning()
        endComparison()
        message = anotherSystemReason
    }

    private func returnedToOwnSystem() {
        guard selectedSystemWatch != nil, isRunning, !anotherSystemIsSelected, let startingSystem else { return }
        calibration.prepareForUse() // a page can have loaded the other system's measurements
        if message == changedError(startingSystem).localizedDescription { message = nil }
        continueTrial()
    }

    /// E15 S4 (G17): the selected output is Bluetooth or AirPlay, so measuring is refused and the correction step says so.
    var outputIsWireless: Bool {
        WirelessOutputPolicy.applies(engine.selectedOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput))
    }

    var choices: SystemSetupChoices { flow.choices }
    var step: SystemSetupStep { flow.step }
    var preset: SystemSetupPreset { flow.preset }
    /// The steps this run shows (the simple preset leaves out everything that measures).
    var visibleSteps: [SystemSetupStep] { flow.preset.steps }
    /// E38 S22: set when a simple run has saved: the summary offers "Measure my room for better sound".
    @Published private(set) var simpleFinished = false
    var isRunning: Bool { flow.phase == .running }

    // MARK: Shell (E12 S29)

    /// Bass is listed when there is a subwoofer to blend or a mono bass to design; otherwise it is left out.
    var bassIsListed: Bool { flow.choices.hasDspSubwoofer || bassStepMode == .monoBass }
    var listedSteps: [SystemSetupStep] {
        SystemSetupShell.listedSteps(presetSteps: visibleSteps, bassIsListed: bassIsListed)
    }
    var stepRows: [SystemSetupStepRow] {
        SystemSetupShell.rows(
            listed: listedSteps, current: step, completed: flow.completed, skipped: flow.skipped)
    }
    var stepPosition: (position: Int, total: Int) { SystemSetupShell.position(listed: listedSteps, current: step) }
    var timeRemainingText: String {
        SystemSetupTimeEstimate.label(minutes: SystemSetupTimeEstimate.minutesRemaining(
            listed: listedSteps, from: step, seats: max(flow.choices.seatNames.count, calibration.seats.count)))
    }

    /// The crossover controls write the preset; it is in use from the next Next on Speakers.
    private var crossoverIsPending: Bool {
        guard outputGroupsEnabled, let hz = flow.choices.crossoverHz else { return false }
        return hz != topologyPreset.crossoverHz
            || (flow.choices.crossoverSlope ?? topologyPreset.slope) != topologyPreset.slope
            || (flow.choices.crossoverPhase ?? topologyPreset.phase) != topologyPreset.phase
    }

    /// Opens a finished step from the list.
    func open(_ target: SystemSetupStep) {
        guard !isReapplying, !isVerifying, !isChangingSetup else { return }
        if speakersPending || crossoverIsPending, target.index > SystemSetupStep.topology.index {
            message = "The speakers have changed. Press Next on the Speakers step first, so that they are in use."
            return
        }
        do { try flow.reopen(target); message = nil; persistSession() } catch let refusal as SystemSetupRefusal {
            message = refusal.reason
        } catch { message = error.localizedDescription }
    }

    /// Why Next (or Save) is disabled, shown beside the button; nil when it can be pressed.
    var nextBlockedReason: String? {
        if let reason = anotherSystemReason { return reason }
        if let setupChangeText { return setupChangeText }
        if isLeaving { return "Putting your earlier settings back." }
        if isReapplying { return "Putting your trial settings back." }
        if isVerifying { return "Checking the result." }
        if isMeasuring { return "Measuring." }
        if let why = flow.unmetPrecondition(for: step) { return why }
        if step == .output, let why = groupBlockedReason { return why }
        if step == .save, flow.choices.designKind == .mixedPhase, flow.choices.verificationPassed != true {
            return SystemSetupRefusal.mixedPhaseNeedsVerification.reason
        }
        return nil
    }
    /// Steps built so far; later ones show a placeholder.
    static let builtSteps: Set<SystemSetupStep> = Set(SystemSetupStep.allCases)

    /// The run's own system: Save selects the new one before the session is dropped.
    var ownSystemID: UUID? { startingSystem == nil ? profiles.selectedSystemProfileID : startingSystem?.id }
    var sessionKey: String { ownSystemID?.uuidString ?? "default" }

    func persistSession() {
        try? saveSession()
    }

    func saveSession() throws {
        guard flow.phase == .running else { return }
        try sessions.save(SystemSetupSession(playbackSystemKey: sessionKey, updatedAt: Date(), flow: flow, before: earlierSetup, parked: parkedRun))
    }

    /// Resumes the saved session for this playback system at its last completed step. A different output
    /// device or rate drops the measurement steps; measurements the controller no longer holds do the same.
    private func resumeSession(preset wanted: SystemSetupPreset) -> Bool {
        guard let session = sessions.load(key: sessionKey), session.flow.phase == .running,
              session.flow.preset == wanted else { return false }
        if outputGroupsEnabled { resumeAsSetupChange(session); return true }
        var saved = session.flow
        earlierSetup = nil  // this path does not keep it up to date; with the flag on again the snapshot decides
        let device = engine.selectedOutputDevice
        saved.outputConfigurationChanged(outputUID: device?.uid, sampleRate: device?.nominalSampleRate)
        resumeSpeakerChoices(&saved, device: device)
        flow = saved
        yieldByEarTrimsToLaterEdits(since: session.flow.snapshot)
        if flow.choices.keptMeasurements == true { restoreKeptMeasurements() } else { putBackSimpleSpeakers() }
        finishResume()
        return true
    }

    /// The Speakers step's choices of a saved run.
    func resumeSpeakerChoices(_ saved: inout SystemSetupFlow, device: AudioOutputDevice?) {
        topologyPreset = SystemSetupTopologyPreset.current(from: saved.snapshot ?? profiles.captureSystemState())
        if let topology = saved.choices.topology { topologyPreset.topology = topology }
        if let hz = saved.choices.crossoverHz { topologyPreset.crossoverHz = hz }
        if let slope = saved.choices.crossoverSlope { topologyPreset.slope = slope }
        if let phase = saved.choices.crossoverPhase { topologyPreset.phase = phase }
        resumeArrangement(&saved, device: device)
    }

    /// The rest of a resume, once the speakers of the run are in use again.
    func finishResume() {
        calibration.prepareForUse()
        // E38 S51: a simple run has no Measure step to go back to (G199: a two-channel pair neither).
        flow.resumed(measurementsAvailable: !calibration.measurements.isEmpty || preset == .simple)
        if flow.choices.measurementIDs.isEmpty { flow.choices.trialToReapply = nil }
        if flow.choices.trialToReapply != nil {
            // The app ended halfway through putting a trial back, without Close: the stages that were back are due again too.
            noteTrialToReapply()
            flow.trialSuspended()
        }
        restoreCorrectionChoices(flow.choices)
        syncMeasurementChoices()
        message = flow.invalidationReason ?? message ?? "Resumed where you left off."
        if flow.choices.trialToReapply != nil {
            message = "Resumed where you left off. Putting your trial settings back."
            continueTrial()
        }
    }

    var keptCampaigns: MultichannelCalibrationCampaignStore {
        MultichannelCalibrationCampaignStore(rootDirectory: sessions.directory.appendingPathComponent("KeptCampaigns", isDirectory: true))
    }

    func discardKeptMeasurements() {
        guard let systemID = ownSystemID else { return }
        try? FileManager.default.removeItem(at: keptCampaigns.url(for: systemID))
    }

    /// A session closed to continue later left its settings restored, which dropped the routing the measurements were
    /// taken with. Put that routing back, then the measurements that were kept aside.
    func restoreKeptMeasurements() {
        guard flow.choices.keptMeasurements == true else { return }
        flow.choices.keptMeasurements = nil
        guard let systemID = ownSystemID,
              let archive = try? keptCampaigns.load(systemID) else {
            flow.choices.trialToReapply = nil
            return
        }
        do {
            if !outputGroupsEnabled, flow.step.index > SystemSetupStep.topology.index { try applyArrangement() }
            try calibration.restoreKeptCampaign(archive)
        } catch {
            flow.choices.trialToReapply = nil
            message = "Your measurements could not be put back: \(error.localizedDescription)"
        }
    }

    func restoreCorrectionChoices(_ choices: SystemSetupChoices) {
        if let id = choices.correctionModeID, let mode = SystemSetupCorrectionMode(rawValue: id) { correctionMode = mode }
        correctionKind = choices.correctionKind ?? .levelAndTiming
        if effectiveCorrectionKind == .timingOnly { correctionMode = .music }
        refreshCorrectionTargets()
        if let id = choices.correctionTargetID, let target = correctionTargetChoices.first(where: { $0.id == id }) {
            correctionTarget = target
        }
    }

    /// E12 S29: applies the trial stages that were taken off when the setup was closed, in order, from the measurements
    /// that were kept. A stage that fails sends the flow back to its step with the reason.
    /// E39 S6f (G104): a stage leaves `trialToReapply` only once it is on. When another system is selected, or the setup is
    /// closed, before the end, nothing more is written: the rest is put back when the run's own system is selected again,
    /// or when the setup is resumed.
    func reapplyTrial() async {
        guard let stages = flow.choices.trialToReapply, !isReapplying else { return }
        guard !stages.isEmpty, !flow.choices.measurementIDs.isEmpty else {
            flow.choices.trialToReapply = nil
            persistSession()
            return
        }
        let run = runToken()
        isReapplying = true
        defer { if isSameRevision(run) { isReapplying = false } }
        for stage in SystemSetupDesignStage.inOrder where stages.contains(stage) {
            let start = runToken()
            guard isSameRun(run) else { return trialInterrupted(run) }
            switch stage {
            case .alignment:
                await computeAlignment()
                guard isSameRun(run) else { return trialInterrupted(run) }
                applyAlignment()
            case .bass:
                computeBass()
                await applyBass()
            case .correction:
                prepareCorrection()
                await applyCorrection()
            }
            if isApplied(stage) {
                flow.choices.trialToReapply?.removeAll { $0 == stage }
                continue
            }
            // Not a failure of the stage when another system was selected meanwhile, even if it is gone again.
            guard isSameRun(run), stayedOnOwnSystem(since: start) else { return trialInterrupted(run) }
            let reason = "Your \(stage.rawValue) settings could not be put back: \(message ?? "try applying them again.")"
            flow.choices.trialToReapply = nil
            flow.trialReapplyFailed(stage, reason: reason)
            message = reason
            persistSession()
            return
        }
        flow.choices.trialToReapply = nil
        message = anotherSystemReason ?? "Your trial settings are back."
        persistSession()
    }

    /// The stages that are on, and those a resumed trial had not put back yet.
    func noteTrialToReapply() {
        let waiting = flow.choices.trialToReapply ?? []
        let stages = SystemSetupDesignStage.inOrder.filter { isApplied($0) || waiting.contains($0) }
        flow.choices.trialToReapply = stages.isEmpty ? nil : stages
    }

    private func isApplied(_ stage: SystemSetupDesignStage) -> Bool {
        switch stage {
        case .alignment: return flow.choices.alignmentApplied
        case .bass: return flow.choices.bassApplied
        case .correction: return flow.choices.correctionApplied
        }
    }

    /// The rest of the trial stays noted. After Cancel or Close the session on disk is already right.
    private func trialInterrupted(_ run: RunToken) {
        guard isSameRevision(run) else { return }
        isReapplying = false
        if let reason = anotherSystemReason {
            message = reason
            persistSession()
        } else {
            continueTrial() // the run's own system is selected again already
        }
    }

    func continueTrial() {
        guard flow.choices.trialToReapply != nil, !isReapplying else { return }
        reapplyTask = Task { await reapplyTrial() }
    }

    func begin(preset: SystemSetupPreset = .full, entry: SystemSetupEntry = .fresh) {
        // E39 S6d (G68): setup starts from the engine's settings and puts them back on Cancel; they are not this system's.
        // Refused before a saved run is resumed or set aside.
        if let block = profiles.storedCrossoverBlock {
            message = block.localizedDescription
            return
        }
        // E36 G67: a setup change can still be waiting for the holding tap, before the engine counts it as running.
        if setupChangeText != nil, engine.transport.outputSwitchInProgress {
            message = SpeakerSetupRefusal.changeRunning.localizedDescription
            return
        }
        runRevision += 1
        isReapplying = false
        startingSystem = StartingSystem(id: profiles.selectedSystemProfileID, name: profiles.selectedSystemProfileName)
        selectedSystemWatch = watchSelectedSystem()
        simpleFinished = false
        savedProfileName = nil
        summary = nil
        comparingBefore = false
        restoreFailure = nil
        restoreRetry = nil
        earlierSettingsAreBack = false
        earlierSetup = nil
        parkedRun = nil
        pendingLowering = nil
        askedLowering = nil
        speakersPending = false
        let wanted: SystemSetupPreset = entry == .fresh ? preset : .full
        if outputGroupsEnabled, engine.transport.setupChangeRunning {
            message = SpeakerSetupRefusal.changeRunning.localizedDescription
            return
        }
        if resumeSession(preset: wanted) { return }
        if outputGroupsEnabled { return setAsideAsSetupChange { self.startRun(preset: wanted, entry: entry, setAside: $0) } }
        let setAside = setAsideSavedSession()
        if setAside != nil { flow = SystemSetupFlow() }
        startRun(preset: wanted, entry: entry, setAside: setAside)
    }

    private func startRun(preset wanted: SystemSetupPreset, entry: SystemSetupEntry, setAside: String?) {
        if outputGroupsEnabled {
            earlierSetup = captureEarlierSetup()
        }
        let snapshot = profiles.captureSystemState()
        var initial = SystemSetupChoices()
        initial.outputUID = engine.selectedOutputDevice?.uid
        initial.sampleRate = engine.selectedOutputDevice?.nominalSampleRate
        initial.microphoneUID = microphone.selectedInputUID
        initial.microphoneCalibrationFile = microphone.microphoneCalibration?.sourceName
        topologyPreset = SystemSetupTopologyPreset.current(from: snapshot)
        initial.topology = topologyPreset.topology
        let detected = Int(engine.selectedOutputDevice?.outputChannelCount ?? 0)
        let migrated = SystemArrangementMigration.derive(from: snapshot, detectedChannelCount: detected)
            ?? SystemSetupArrangementPlanner.arrangement(
                deviceUID: initial.outputUID ?? "", detectedChannelCount: detected, channelsInUse: 2,
                choices: SystemSetupSpeakerChoices())
        initial.arrangement = migrated
        speakerChoices = SystemSetupArrangementPlanner.choices(from: migrated)
        if outputGroupsEnabled { startOnGroupLeader(&initial) }
        do {
            try flow.start(snapshot: snapshot, choices: initial, preset: wanted)
            message = setAside
            if entry != .fresh { try openAtShortcut(entry) }
        } catch let refusal as SystemSetupRefusal {
            message = refusal.reason
        } catch {
            message = error.localizedDescription
        }
    }

    /// E38 S25 fix: a saved unfinished run of the other preset (a full setup when Simple is asked for, or the reverse) must
    /// not take over the request. It is set aside the way Cancel does it: its settings from before the run go back, and the
    /// session and its kept measurements are dropped (one session is kept per system, and the new run replaces it).
    private func setAsideSavedSession() -> String? {
        guard let saved = sessions.load(key: sessionKey)?.flow, saved.phase == .running else { return nil }
        sessions.delete(key: sessionKey)
        discardKeptMeasurements()
        if let snapshot = saved.snapshot { restoreFailure = restore(snapshot, byEarTrims: saved.choices.byEarTrims) }
        return "Your unfinished \(saved.preset == .simple ? "simple" : "full") setup was set aside."
    }

    // MARK: Second runs (E12 S31, decision 36)

    /// Opens the run at a shortcut's step with the rest kept: the output, the speakers and the microphone come from
    /// the system as it is now. "Change the sound" measures nothing: it needs the measurements already taken and says
    /// so, and stays at the start, when they are no longer there.
    private func openAtShortcut(_ entry: SystemSetupEntry) throws {
        calibration.prepareForUse()
        if entry.dropsMeasurements {
            try calibration.resetMeasurements()
        }
        if entry == .changeSound {
            guard !calibration.measurements.isEmpty else {
                message = "The measurements from the last run are not kept. Use Measure again instead."
                return
            }
            // The arrangement the measurements were taken with is the one the system has now.
            if outputGroupsEnabled { return try applySpeakersForShortcut { try self.openShortcutStep(entry) } }
            try applyArrangement()
        }
        try openShortcutStep(entry)
    }

    private func openShortcutStep(_ entry: SystemSetupEntry) throws {
        syncMeasurementChoices()
        if entry == .changeSound {
            let wanted = flow.choices.seatNames.count
            guard wanted > 0, flow.choices.measurementIDs.count == wanted else {
                message = "The measurements from the last run are incomplete. Use Measure again instead."
                return
            }
            // The sweep level is not needed again: no sweep runs.
            if flow.choices.sweepLevelDBFS == nil { flow.choices.sweepLevelDBFS = level.levelDB }
        }
        if outputGroupsEnabled { try saveBeforeFirstWrite() }  // the steps from here on write settings
        try flow.startAt(entry.startStep)
        persistSession()
    }

    // MARK: Outputs and Speakers (E25 S3)

    var detectedChannelCount: Int { Int(chosenOutputDevice?.outputChannelCount ?? 0) }
    var arrangement: SystemArrangement? { flow.choices.arrangement }

    /// A schema-1 session has no arrangement: derive it from the topology.
    func resumeArrangement(_ saved: inout SystemSetupFlow, device: AudioOutputDevice?) {
        guard saved.choices.arrangement == nil else {
            if let a = saved.choices.arrangement { speakerChoices = SystemSetupArrangementPlanner.choices(from: a) }
            return
        }
        let topology = saved.choices.topology ?? .stereo
        let migrated = SystemSetupArrangementPlanner.migrate(
            topology: topology, deviceUID: device?.uid ?? saved.choices.outputUID ?? "",
            detectedChannelCount: Int(device?.outputChannelCount ?? 0))
        saved.choices.arrangement = migrated.arrangement
        speakerChoices = SystemSetupArrangementPlanner.choices(from: migrated.arrangement)
        if migrated.resumeAtSpeakers, let note = migrated.note { saved.resumeAtSpeakers(note: note) }
    }

    /// Rebuilds the arrangement after the device, channel count or a Speakers choice changed.
    func rebuildArrangement(channelsInUse: Int? = nil) {
        let previous = flow.choices.arrangement
        if refusedForAnotherSystem() { // the selected output can be the other system's
            if let previous { speakerChoices = SystemSetupArrangementPlanner.choices(from: previous) }
            return
        }
        speakersPending = outputGroupsEnabled
        let uid = chosenOutputDevice?.uid ?? flow.choices.outputUID ?? ""
        flow.choices.arrangement = SystemSetupArrangementPlanner.arrangement(
            deviceUID: uid, detectedChannelCount: detectedChannelCount,
            channelsInUse: channelsInUse ?? previous?.outputs.channelsInUse ?? 2,
            choices: speakerChoices, keeping: previous, group: groupForRebuild(previous: previous, channelsInUse: channelsInUse))
        if let a = flow.choices.arrangement {
            // The chosen layout is kept even when this arrangement stores stereo (a wider layout needs a downstream
            // bass handling): picking the layout first and the receiver second must still give a 5.1 arrangement.
            let layout = speakerChoices.layout
            speakerChoices = SystemSetupArrangementPlanner.choices(from: a)
            speakerChoices.layout = layout
        }
        persistSession()
    }

    func chooseChannelCount(_ count: Int) {
        let capped = detectedChannelCount > 0 ? min(count, detectedChannelCount) : count
        if capped == 2 {
            if speakerChoices.bass == .dspToSubOutputs, !outputGroupIsMulti { speakerChoices.bass = .fullRange }
        } else if speakerChoices.bass.isDownstream || speakerChoices.bass == .dspMonoToMains {
            speakerChoices.bass = .fullRange
        }
        rebuildArrangement(channelsInUse: capped)
    }

    func chooseLayout(_ layout: OutputProgramLayout) { speakerChoices.layout = layout; rebuildArrangement() }
    func chooseBass(_ bass: BassHandling) {
        speakerChoices.bass = bass
        if bass == .dspToSubOutputs || bass.isDownstream, speakerChoices.subwooferCount == 0 { speakerChoices.subwooferCount = 1 }
        rebuildArrangement()
    }
    /// E26 S1: how the receiver or powered sub handles bass. Quiet Zone through it needs a declaration.
    func chooseReceiverBass(_ receiverBass: ReceiverBass) {
        speakerChoices.receiverBass = receiverBass
        rebuildArrangement()
    }
    func chooseSubwooferCount(_ count: Int) {
        speakerChoices.subwooferCount = min(max(count, 0), SystemArrangement.maxSubwoofers)
        rebuildArrangement()
    }

    /// The capability card for the arrangement as it stands.
    var capabilityRows: [(feature: SystemFeature, availability: CapabilityAvailability)] {
        guard let a = flow.choices.arrangement else { return [] }
        return SystemSetupArrangementPlanner.capabilityRows(a, deviceChannelCount: detectedChannelCount)
    }

    /// Compiles the arrangement and writes it: the profile, bass management, the stored arrangement and the stereo
    /// session's mono-bass and feed calibration. Throws a user-readable reason when the arrangement cannot be used.
    func applyArrangement() throws {
        try requireOwnSystem()
        guard let arrangement = flow.choices.arrangement, var base = flow.snapshot else { return }
        // E38 S51: compiled with the by-ear trims already on the new layout's speakers (the compiler keeps a speaker's
        // calibration), so one write sets them and nothing plays louder in between.
        if flow.choices.byEarTrims != nil {
            let layout = try SystemArrangementApplier.target(
                for: arrangement, base: base, topologyPreset: topologyPreset, allowsOutputGroups: outputGroupsEnabled)
            if let trimmed = layout.state.outputDeviceProfile.flatMap(puttingBackByEarTrims) { base.outputDeviceProfile = trimmed }
        }
        try SystemArrangementApplier.apply(
            arrangement, base: base, topologyPreset: topologyPreset, profiles: profiles, engine: engine,
            allowsOutputGroups: outputGroupsEnabled)
        settingsBeforeAlignment = nil  // of the speakers before these
        try writeByEarRoutingTrims()  // E38 S53: the applier leaves one device's routing as it is
    }

    /// Forgets a group trial whose settings are gone from the engine.
    func clearGroupTrial(keepsCorrection: Bool) {
        forgetTrialValues(keepsCorrection: keepsCorrection)
        flow.choices.alignmentApplied = false
        flow.choices.bassApplied = false
        guard !keepsCorrection else { return }
        flow.choices.correctionApplied = false
        flow.choices.verificationPassed = nil
        seatPredictions = []
        correctionPrediction = nil
    }

    /// What the steps kept for their Revert, and the lanes they installed (G55): the setup they belong to is gone.
    func forgetTrialValues(keepsCorrection: Bool) {
        settingsBeforeBass = nil
        settingsBeforeAlignment = nil
        alignmentFollowsBass = false
        bassManagementBeforeMono = nil
        bassLanePlan = nil
        roomBeforeBass = nil
        guard !keepsCorrection else { return }
        roomOnlyInstall = nil
        abxRooms = nil
        abxIsTimingOnly = false
    }

    /// E39 S4: stores `group` on the arrangement and rebuilds the arrangement across it (its leader is the selected output).
    func setArrangementGroup(_ group: OutputGroup, subOutputs: [PhysicalOutputEndpoint]? = nil) {
        if refusedForAnotherSystem() { return }
        guard var a = flow.choices.arrangement else { return }
        a.outputs.group = group
        if let subOutputs { a.subOutputs = subOutputs }
        flow.choices.arrangement = a
        rebuildArrangement()
    }

    /// The output picker changed the leader: the group keeps its other devices; a leader that was not a member replaces
    /// the old one.
    private func moveGroupLeader(to device: AudioOutputDevice?) {
        guard outputGroupsEnabled, let device, var a = flow.choices.arrangement, !a.outputs.group.isSingleDevice,
              a.outputs.group.leaderUID != device.uid else { return }
        var group = a.outputs.group
        if group.member(device.uid) == nil, let index = group.members.firstIndex(where: { $0.deviceUID == group.leaderUID }) {
            group.members[index] = OutputGroupMember(
                deviceUID: device.uid, detectedChannelCount: Int(device.outputChannelCount),
                channelsInUse: max(2, min(group.members[index].channelsInUse, max(Int(device.outputChannelCount), 2))))
        }
        group.leaderUID = device.uid
        a.outputs.group = group
        flow.choices.arrangement = a
    }

    func chooseOutput(uid: String) {
        do {
            try requireOwnSystem()
            if outputGroupsEnabled {
                // A choice only: the engine follows at Next on Speakers.
                chose(try connectedOutput(uid))
                return
            }
            // E36 G71: with the Mac kept silent the Mac's output moves behind the holding tap. Every step waits for it.
            guard !isChangingSetup else { return }
            let run = runRevision
            let task = SilentOutputChange.run(
                to: uid, engine: engine, change: { [self] in
                    guard run == runRevision else { throw CancellationError() }  // Cancel or Close came first
                    try engine.selectOutput(uid: uid)
                }
            ) { [self] result in
                setupChangeText = nil
                setupChangeTask = nil
                guard run == runRevision else { return }
                switch result {
                case .success: chose(engine.selectedOutputDevice)
                case .failure(let error): message = error.localizedDescription
                }
            }
            if let task { (setupChangeText, setupChangeTask) = ("Changing the output…", task) }
        } catch {
            message = error.localizedDescription
        }
    }

    private func chose(_ device: AudioOutputDevice?) {
        flow.outputConfigurationChanged(outputUID: device?.uid, sampleRate: device?.nominalSampleRate)
        moveGroupLeader(to: device)
        if speakerChoices.bass == .dspToSubOutputs, Int(device?.outputChannelCount ?? 0) < 3, !outputGroupIsMulti {
            speakerChoices.bass = .fullRange
        }
        rebuildArrangement(channelsInUse: min(flow.choices.arrangement?.outputs.channelsInUse ?? 2,
                                              max(Int(device?.outputChannelCount ?? 2), 2)))
        message = nil
    }

    func selectMicrophone(uid: String?) {
        microphone.selectInput(uid: uid)
        flow.choices.microphoneUID = microphone.selectedInputUID
        flow.choices.microphoneCalibrationFile = microphone.microphoneCalibration?.sourceName
    }

    /// Reloads the saved targets; keeps the current choice when it still exists, else the default.
    func refreshCorrectionTargets(library: TargetLibrary = TargetLibrary()) {
        correctionTargetChoices = SystemSetupCorrectionTarget.choices(library: library.loadAll().records)
        if !correctionTargetChoices.contains(correctionTarget) { correctionTarget = .default }
    }

    /// Channels the noise can play on right now, in lane order.
    var noiseChannels: [(index: Int, name: String, isLFE: Bool)] { laneChoices() }

    /// Plays one channel at a time (or all channels) for the Level step. Switching channel stops the current noise,
    /// returns to that channel's starting level and starts it again if noise was playing.
    func selectNoiseTarget(lane: Int?, includeLFE: Bool = false) {
        let wasPlaying = noiseIsPlaying
        if wasPlaying { stopNoise(); if noiseIsPlaying { return } }
        level.recordLevel()
        if let lane, let channel = noiseChannels.first(where: { $0.index == lane }) {
            level.selectTarget(.lane(lane), isLFE: channel.isLFE)
        } else {
            level.selectTarget(.allProgram(includeLFE: includeLFE), isLFE: false)
        }
        if wasPlaying, !noiseIsPlaying { toggleNoise() }
    }

    /// E38 S51: the by-ear tone on another speaker of a wide layout, at the level it already has, so the speakers can be
    /// compared. The LFE keeps a level of its own.
    func selectByEarTarget(lane: Int) {
        guard let channel = noiseChannels.first(where: { $0.index == lane }) else { return }
        level.selectByEarTarget(lane: lane, isLFE: channel.isLFE)
    }

    /// "All channels" has two modes: without the LFE (default) and with it (full-band noise reaches the sub).
    func selectCombinedMode(includeLFE: Bool) {
        selectNoiseTarget(lane: nil, includeLFE: includeLFE)
    }

    func raiseLevel() { level.raise(); republishNoise() }
    /// E38 S22: Levels by ear keeps the tone inside the safe range (-30 to -6 dBFS).
    func levelEnterByEarRange() { level.enterByEarRange(); republishNoise() }
    func lowerByEarLevel() { level.lowerByEar(); republishNoise() }
    func toggleNoiseIfStopped() { if !noiseIsPlaying { toggleNoise() } }

    // MARK: Automatic level (E12 S31, decision 33)

    @Published private(set) var autoLevelRunning = false
    /// Why the automatic level stopped, or that it finished.
    @Published private(set) var autoLevelStatus: String?
    private var autoLevelTask: Task<Void, Never>?
    /// Pause between a step and the next look at the meter (the slow reading needs about a second to settle).
    var autoLevelSettle: Duration = .milliseconds(1_500)
    /// Test seam: the C-weighted reading; nil reads the Level step's meter.
    var autoLevelReading: (@MainActor () -> Double?)?

    /// Starts the meter with the noise, so nobody has to press them in a particular order.
    func startLevelMeter() {
        // E38 S22: the simple setup never touches the microphone.
        guard flow.preset != .simple, !levelMonitor.isRunning, let device = microphone.selectedInputDevice else { return }
        levelMonitor.weighting = .c
        levelMonitor.start(microphone: device, channel: microphone.selectedInputChannelIndex)
    }

    func stopLevelMeter() { levelMonitor.stop() }

    /// E30 G51: the meter reads loudness in the room only while the chosen microphone channel has an absolute calibration.
    /// Without one its reading cannot be compared with a dB(C) target. With the flag off every reading counts, as before.
    var levelReadsLoudness: Bool {
        guard engine.masterVolume.seatLevel.isEnabled else { return true }
        guard let device = microphone.selectedInputDevice, let held = levelMonitor.absoluteCalibration else { return false }
        return held.input == MeasurementInputKey(uid: device.uid, channel: microphone.selectedInputChannelIndex)
    }

    /// Plays the noise and raises it in small steps until the meter reads the target. It never passes the plan's
    /// ceiling, stops when the reading does not rise, and stops on `stopAutoLevel`.
    func startAutoLevel() {
        guard !autoLevelRunning else { return }
        autoLevelStatus = nil
        guard levelReadsLoudness else { return }  // the button is off and the step says why
        if !noiseIsPlaying { toggleNoise() }
        guard noiseIsPlaying else { return }
        startLevelMeter()
        autoLevelRunning = true
        autoLevelTask = Task { [weak self] in
            var auto = SystemSetupAutoLevel()
            while !Task.isCancelled {
                guard let settle = self?.autoLevelSettle else { return }
                try? await Task.sleep(for: settle)
                guard let self, !Task.isCancelled, self.autoLevelRunning else { return }
                guard self.noiseIsPlaying else { self.endAutoLevel("The noise stopped, so the automatic level stopped."); return }
                guard self.levelReadsLoudness else {
                    self.endAutoLevel("The microphone is no longer calibrated, so the automatic level stopped.")
                    return
                }
                let reading = self.autoLevelReading?() ?? self.levelMonitor.reading?.slowDB
                switch auto.decide(reading: reading, atCeiling: self.level.atCeiling) {
                case .wait: continue
                case .raise(let step):
                    self.level.raise(byDB: step)
                    self.republishNoise()
                case .finished(let text), .stopped(let text):
                    self.endAutoLevel(text)
                    return
                }
            }
        }
    }

    func stopAutoLevel() {
        guard autoLevelRunning else { return }
        autoLevelTask?.cancel()
        endAutoLevel("Stopped. The noise is still playing at the level it reached.")
    }

    private func endAutoLevel(_ text: String) {
        autoLevelTask = nil
        autoLevelRunning = false
        autoLevelStatus = text
    }
    func lowerLevel() { level.lower(); republishNoise() }

    /// Plays the Level step's noise through the E11 generator, or says why it cannot.
    func toggleNoise() {
        if noiseIsPlaying { stopNoise(); return }
        do {
            try requireOwnSystem()
            try noise.start(noiseSettings(), selection: level.target)
            noiseIsPlaying = noise.isPlaying
            message = nil
            if noiseIsPlaying { startLevelMeter() }
        } catch {
            noiseIsPlaying = false
            message = error.localizedDescription
        }
    }

    /// Auto-stop and output-change stops arrive here with the text to show.
    private func noiseEndedOnItsOwn(_ reason: String) {
        noiseIsPlaying = noise.isPlaying
        message = reason
    }

    func stopNoise() {
        if autoLevelRunning {
            autoLevelTask?.cancel()
            endAutoLevel("The noise was stopped, so the automatic level stopped.")
        }
        noise.stop()
        if fullNoise.isPlaying { fullNoise.stop() }
        if toneNoise.isPlaying { toneNoise.stop() }
        noiseIsPlaying = noise.isPlaying
        if noiseIsPlaying { message = "The noise could not be stopped. Stop playback from the main window." }
    }

    /// The level step's settings. By ear on a wide layout the tone also carries the speaker's trim (E38 S51).
    private func noiseSettings() throws -> SignalGeneratorSettings {
        var settings = try level.validatedGeneratorSettings(
            sampleRate: engine.selectedOutputDevice?.nominalSampleRate ?? 48_000)
        settings.levelDB += byEarToneTrimDB
        return settings
    }

    func republishNoise() {
        guard noiseIsPlaying else { return }
        if refusedForAnotherSystem() { return stopNoise() }
        do { try noise.start(noiseSettings(), selection: level.target) } catch { stopNoise(); message = error.localizedDescription }
    }

    // MARK: Measure (design note 3)

    var measureProgress: SystemSetupMeasureProgress {
        SystemSetupMeasureProgress(
            seats: calibration.seats, sources: calibration.sources, measurements: calibration.measurements)
    }

    var measurePlaybackNotice: String? { calibration.playbackNotice }

    func prepareMeasure() {
        if refusedForAnotherSystem() { return }
        stopNoise()
        calibration.prepareForUse()
        syncMeasurementChoices()
    }

    func addSeat() {
        do { try requireOwnSystem(); try calibration.addSeat(); syncMeasurementChoices() } catch { message = error.localizedDescription }
    }

    // E24 S5b1: one microphone per seat. The default is the single moved microphone.
    func setSeatMicrophoneMode(_ mode: SeatMicrophoneMode) {
        do {
            try requireOwnSystem()
            try calibration.setSeatMicrophoneMode(mode)
            if mode == .perSeat { assignDefaultSeatChannels() }
            syncMeasurementChoices()
        } catch { message = error.localizedDescription }
    }

    /// Gives every seat without a microphone the next free channel of the selected input interface.
    private func assignDefaultSeatChannels() {
        guard let device = microphone.selectedInputDevice else { return }
        var used = Set(calibration.seats.compactMap { $0.microphone.map { "\($0.deviceUID)#\($0.channelIndex)" } })
        for seat in calibration.seats where seat.microphone == nil {
            var channel = 0
            while used.contains("\(device.uid)#\(channel)") { channel += 1 }
            used.insert("\(device.uid)#\(channel)")
            try? calibration.setSeatMicrophone(seat.id, MultichannelSeatMicrophone(
                deviceUID: device.uid, channelIndex: channel, calibration: nil))
        }
    }

    /// The input device of one seat's microphone (E24 S5b2). Devices other than the first make the pass use timing chirps.
    func setSeatDevice(_ seatID: UUID, uid: String) {
        guard let seat = calibration.seats.first(where: { $0.id == seatID }) else { return }
        let current = seat.microphone
        do {
            try requireOwnSystem()
            try calibration.setSeatMicrophone(seatID, MultichannelSeatMicrophone(
                deviceUID: uid, channelIndex: current?.channelIndex ?? 0, calibration: current?.calibration))
        } catch { message = error.localizedDescription }
    }

    func setSeatChannel(_ seatID: UUID, channel: Int) {
        guard let seat = calibration.seats.first(where: { $0.id == seatID }),
              let device = microphone.selectedInputDevice else { return }
        let current = seat.microphone
        do {
            try requireOwnSystem()
            try calibration.setSeatMicrophone(seatID, MultichannelSeatMicrophone(
                deviceUID: current?.deviceUID ?? device.uid, channelIndex: max(0, channel), calibration: current?.calibration))
        } catch { message = error.localizedDescription }
    }

    /// A separate calibration file per seat; the seat is measured again to use it.
    func importSeatCalibration(_ seatID: UUID, text: String, sourceName: String?) {
        guard let seat = calibration.seats.first(where: { $0.id == seatID }), let current = seat.microphone else { return }
        do {
            try requireOwnSystem()
            let parsed = try RoomCorrectionMicrophoneCalibrationParser().parse(text, sourceName: sourceName)
            try calibration.setSeatMicrophone(seatID, MultichannelSeatMicrophone(
                deviceUID: current.deviceUID, channelIndex: current.channelIndex, calibration: parsed))
        } catch { message = error.localizedDescription }
    }

    func clearSeatCalibration(_ seatID: UUID) {
        if refusedForAnotherSystem() { return }
        guard let seat = calibration.seats.first(where: { $0.id == seatID }), let current = seat.microphone else { return }
        try? calibration.setSeatMicrophone(seatID, MultichannelSeatMicrophone(
            deviceUID: current.deviceUID, channelIndex: current.channelIndex, calibration: nil))
    }

    func removeSeat(_ id: UUID) {
        do { try requireOwnSystem(); try calibration.removeSeat(id); invalidateDesign(); syncMeasurementChoices() }
        catch { message = error.localizedDescription }
    }

    /// Measures every missing seat and source. The seat measurer owns the loop and, with one microphone per seat,
    /// captures all pending seats in a single pass per source. Playback is stopped first (measurement needs the
    /// output to itself) and the reason is shown.
    func measureAll() async {
        guard !isMeasuring, !refusedForAnotherSystem() else { return }
        isMeasuring = true
        defer { isMeasuring = false; syncMeasurementChoices() }
        // The controller stops playback itself (E24 S2); its notice is shown under the button.
        message = nil
        let pending = calibration.seatsWithPendingWork().compactMap { seat in
            calibration.seats.firstIndex { $0.id == seat.id }
        }
        guard !pending.isEmpty else { return }
        await measureThroughServices(pending)
    }

    /// The Measure button: runs `measureAll` as a task Stop can cancel.
    func startMeasuring() {
        guard !isMeasuring else { return }
        measureTask = Task { await measureAll() }
    }

    func startRemeasure(seatID: UUID) {
        guard !isMeasuring else { return }
        measureTask = Task { await remeasure(seatID: seatID) }
    }

    /// Re-measure one seat: its records are dropped and the seat measurer measures them again (K = 1 with that seat's
    /// own microphone in per-seat mode).
    func remeasure(seatID: UUID) async {
        guard !isMeasuring, !refusedForAnotherSystem(), let index = calibration.seats.firstIndex(where: { $0.id == seatID }) else { return }
        isMeasuring = true
        defer { isMeasuring = false; syncMeasurementChoices() }
        message = nil
        do {
            for source in calibration.sources { try calibration.remeasure(seatID: seatID, source: source) }
            invalidateDesign()
        } catch { message = error.localizedDescription; return }
        await measureThroughServices([index])
    }

    private func measureThroughServices(_ indices: [Int]) async {
        let rate = engine.selectedOutputDevice?.nominalSampleRate ?? flow.choices.sampleRate ?? 48_000
        do {
            _ = try await seats.measureSeats(indices, sampleRate: rate)
        } catch is CancellationError {
            return
        } catch {
            message = error.localizedDescription
        }
    }

    func cancelMeasurement() {
        measureTask?.cancel()
        calibration.cancelMeasurement()
        syncMeasurementChoices()
    }

    /// E12 S11: set from `e12.setup-flow`; tests switch it on directly. Off leaves verdicts and the limit out.
    var verdictsEnabled = FeatureFlags().isEnabled(.setupFlow)

    /// One verdict per included seat that has any measurement, worst source wins.
    var seatVerdicts: [SeatMeasurementVerdict] {
        guard verdictsEnabled else { return [] }
        return calibration.seats.filter { $0.included && $0.weight > 0 }.compactMap { seat in
            let entries = calibration.sources.compactMap { source in
                calibration.measurements.last { $0.seatID == seat.id && $0.source == source }
                    .map { (source: source.displayName, quality: $0.channel.quality) }
            }
            return MeasurementVerdictRules.verdict(forSeat: entries).map { SeatMeasurementVerdict(seatName: seat.name, verdict: $0) }
        }
    }

    /// The correction's upper edge while the microphone has no calibration file; nil when a file lifts it or the flag is off.
    var correctionLimitHz: Double? {
        guard verdictsEnabled else { return nil }
        return SystemSetupCorrectionLimit.limitHz(
            calibrationFile: microphone.microphoneCalibration?.sourceName,
            overrideHz: flow.choices.correctionLimitOverrideHz)
    }

    /// E12 S8 (G86): the control for the no-calibration-file limit (always shown since E38 I11). Values outside 60 to 1,000 Hz are clamped;
    /// nil goes back to the 300 Hz default.
    func setCorrectionLimitOverride(_ hz: Double?) {
        if let hz, hz.isFinite {
            let range = SystemSetupCorrectionLimit.overrideRangeHz
            flow.choices.correctionLimitOverrideHz = min(range.upperBound, max(range.lowerBound, hz))
        } else {
            flow.choices.correctionLimitOverrideHz = nil
        }
        correctionIsPrepared = false
        persistSession()
    }

    /// E30 S2 (`e30.everyday`): the playback system's correction strength, the same value the Room Correction page edits.
    var correctionStrengthEnabled: Bool { roomProjects.everydayEnabled }
    var correctionStrength: Double { roomProjects.correctionStrength }

    /// Stores the strength; the Apply that follows designs with it (the control is fixed once a correction is applied).
    func setCorrectionStrength(_ strength: Double) {
        guard correctionStrengthEnabled, strength.isFinite, !refusedForAnotherSystem() else { return }
        objectWillChange.send()
        roomProjects.replaceStrengthChange()  // also for the stored value: a page change still designing would install its own (G50)
        profiles.setSelectedSystemCorrectionStrength(strength)
        correctionIsPrepared = false
    }

    private func syncMeasurementChoices() {
        guard !anotherSystemIsSelected else { return } // the seats can be the other system's by now
        var choices = flow.choices
        measureProgress.apply(to: &choices)
        choices.seatVerdicts = verdictsEnabled ? seatVerdicts : nil
        flow.choices = choices
    }

    /// New or removed measurements make the alignment stale: revert the trial and ask again.
    private func invalidateDesign() {
        if flow.choices.correctionApplied { revertCorrection() }
        if flow.choices.bassApplied { revertBass() }
        if flow.choices.alignmentApplied { revertAlignment() }
        alignment = nil
        bass = nil
        monoBass = nil
        correctionIsPrepared = false
        seatPredictions = []
        correctionPrediction = nil
    }

    // MARK: Alignment

    /// E25 S4: two channels in use, so the feeds are what is aligned and calibration lands in the stereo session.
    private var usesFeedSession: Bool { SystemSetupAdaptiveSteps.isFeedSession(arrangement, outputGroups: outputGroupsEnabled) }

    /// Class-aware text for the Alignment step: the receiver reason in place of subwoofer controls, or the feed note.
    var alignmentSubNote: String? { SystemSetupAdaptiveSteps.alignmentSubNote(arrangement) }
    var bassStepMode: SystemSetupBassStepMode? { SystemSetupAdaptiveSteps.bassMode(arrangement) }
    var receiverAdvice: String? { SystemSetupAdaptiveSteps.receiverAdvice(arrangement) }
    /// The measurement suite's name for a source: a downstream sub is "not separable" from its feed.
    func sourceLabel(_ source: MultichannelCalibrationSource) -> String {
        SystemSetupAdaptiveSteps.measuredSourceLabel(source, arrangement: arrangement)
    }
    var correctionNote: String? { SystemSetupAdaptiveSteps.correctionNote(arrangement) }

    /// The arrangement with `edit` applied to its stereo alignment, validated by the compiler, stored and sent to the
    /// engine. Rolls the stored arrangement back when the compiler or the engine refuses.
    func editStereoAlignment(_ edit: (inout StereoBassAlignment) -> Void) throws {
        try requireOwnSystem()
        guard let current = flow.choices.arrangement else { return }
        flow.choices.arrangement = try SystemArrangementApplier.editStereoAlignment(
            of: current, edit, profiles: profiles, engine: engine)
    }

    func computeAlignment() async {
        if refusedForAnotherSystem() { return }
        let run = runToken()
        do {
            let design = try await calibration.designCalibration()
            try requireSameRun(run)
            alignment = SystemSetupAlignment.make(
                design: design, seats: calibration.seats, measurements: calibration.measurements)
            message = nil
        } catch {
            alignment = nil
            message = error.localizedDescription
        }
    }

    /// Trial apply: only trim, delay and polarity change; Cancel or Revert restores the snapshot.
    func applyAlignment() {
        if refusedForAnotherSystem() { return }
        if usesFeedSession {
            guard let alignment, let feeds = SystemSetupAdaptiveSteps.feedCalibration(from: alignment) else {
                message = "Work out the alignment first."
                return
            }
            do {
                try editStereoAlignment { $0.left = feeds.left; $0.right = feeds.right }
                profiles.recordMeasuredFeeds(left: feeds.left, right: feeds.right)
                flow.choices.alignmentApplied = true
                message = nil
            } catch { message = error.localizedDescription }
            return
        }
        guard let alignment, let profile = profiles.measurementProfile else {
            message = calibration.outputGroupRefusal ?? "Work out the alignment first."
            return
        }
        do {
            // With bass applied, the state before it: Revert takes the bass off too, so its values must not come back.
            let before = settingsBeforeAlignment ?? (flow.choices.bassApplied ? settingsBeforeBass : nil)
                ?? profiles.measurementCalibrationSnapshot()
            try profiles.applyMeasurementProfile(try alignment.applying(to: profile))
            settingsBeforeAlignment = before
            alignmentFollowsBass = flow.choices.bassApplied
            flow.choices.alignmentApplied = true
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    func revertAlignment() {
        if refusedForAnotherSystem() { return }
        guard let snapshot = flow.snapshot else { return }
        if usesFeedSession {
            let before = snapshot.systemArrangement?.stereoAlignment
            func putBack(_ alignment: inout StereoBassAlignment) {
                alignment.left = before?.left ?? SpeakerFeedCalibration()
                alignment.right = before?.right ?? SpeakerFeedCalibration()
            }
            do {
                // The shared bass was designed on the aligned speakers, so it goes with them (G27).
                if flow.choices.bassApplied {
                    guard !bassStartIsUnknown else { return }
                    try putBackMonoBass(also: putBack)
                } else { try editStereoAlignment(putBack) }
                flow.choices.alignmentApplied = false
            } catch { message = "Restoring the previous alignment failed: \(error.localizedDescription)" }
            return
        }
        do {
            // The snapshot's wiring is from before the flow; the speakers in use stay, only their calibration goes back.
            let before = settingsBeforeAlignment
                ?? (engine.activeOutputGroup == nil ? .profile(snapshot.outputDeviceProfile) : nil)
            guard let before else {
                message = Self.appliedBeforeReopening
                return
            }
            guard !bassStartIsUnknown else { return }
            // Shared bass keeps its crossover on the speakers' own bass management, so it has its own way back.
            if flow.choices.bassApplied, bassStepMode == .monoBass {
                revertMonoBass()
                guard !flow.choices.bassApplied else { return }
            }
            // The bass step was designed on the aligned speakers, so it goes with them, in the same write (G27).
            let endsBass = flow.choices.bassApplied
            try profiles.restoreMeasurementCalibration(before, room: endsBass ? roomWithoutBass : nil)
            settingsBeforeAlignment = nil
            flow.choices.alignmentApplied = false
            if endsBass { bassIsOff() }
        } catch {
            message = "Restoring the previous alignment failed: \(error.localizedDescription)"
        }
    }

    // MARK: Bass

    private static let appliedBeforeReopening = "This was applied before the setup was reopened. Choose Close and continue"
        + " later and open the setup again to change it, or Cancel to restore the previous settings."

    /// True, with the reason shown, when the app ended without Close while the bass step was on: what it replaced was not
    /// kept, so taking it off or designing over it would leave its levels or lanes in place. Close puts all of it back.
    private var bassStartIsUnknown: Bool {
        guard flow.choices.bassApplied,
              bassStepMode == .monoBass ? bassManagementBeforeMono == nil : settingsBeforeBass == nil else { return false }
        message = Self.appliedBeforeReopening
        return true
    }

    var hasSubwoofer: Bool { flow.choices.hasDspSubwoofer }

    /// Joint bass design (E10) for the measured seats. E10's mixed-phase flag has been removed, so
    /// the joint optimiser is always allowed here; without a subwoofer the step is skipped.
    func computeBass() {
        guard let rate = flow.choices.sampleRate, !refusedForAnotherSystem() else { return }
        useOwnMeasurements()
        if bassStepMode == .monoBass {
            do {
                monoBass = try SystemSetupMonoBassDesign.make(
                    seats: calibration.seats, measurements: calibration.measurements, sampleRate: rate)
                message = nil
            } catch {
                monoBass = nil
                message = error.localizedDescription
            }
            return
        }
        let bassManagement = engine.bassManagementConfiguration
        do {
            bass = try SystemSetupBassDesign.make(
                sources: calibration.sources, seats: calibration.seats, measurements: calibration.measurements,
                sampleRate: rate, crossoverHz: bassManagement.frequencyHz,
                crossover: crossoverSuggestEnabled ? CrossoverSuggestionPlanner.familyAndOrder(of: bassManagement.topology) : (0, 0),
                jointBassAllowed: true)
            message = nil
        } catch {
            bass = nil
            message = error.localizedDescription
        }
        refreshCrossoverSuggestion()
    }

    /// E38 S12: works out the suggestion line off the main actor from the seat captures and the crossover in use. The
    /// scan runs the joint optimiser once per candidate, so it can take a few seconds at high rates.
    func refreshCrossoverSuggestion() {
        crossoverSuggestionGeneration += 1
        let generation = crossoverSuggestionGeneration
        crossoverSuggestionTask?.cancel()
        guard crossoverSuggestEnabled, bassStepMode != .monoBass, hasSubwoofer else {
            crossoverSuggestion = nil
            crossoverSuggestionTask = nil
            return
        }
        let sources = calibration.sources, seats = calibration.seats, measurements = calibration.measurements
        let rate = flow.choices.sampleRate, bassManagement = engine.bassManagementConfiguration
        crossoverSuggestionTask = Task { [weak self] in
            let line = await Task.detached(priority: .userInitiated) {
                CrossoverSuggestionPlanner.bassLine(
                    sources: sources, seats: seats, measurements: measurements, sampleRate: rate, bass: bassManagement)
            }.value
            guard let self, !Task.isCancelled, generation == self.crossoverSuggestionGeneration else { return }
            self.crossoverSuggestion = line
        }
    }

    /// E38 S12: Use moves the bass-management crossover to the suggestion and re-runs the bass design from the same
    /// captures (no new measurement). Not while a bass design is applied: Revert first.
    func useCrossoverSuggestion() async {
        if refusedForAnotherSystem() { return }
        guard crossoverSuggestEnabled, !flow.choices.bassApplied,
              let line = crossoverSuggestion, line.canUse, let hz = line.suggestedHz else { return }
        var target = profiles.selectedSystemProfile?.state.bassManagement ?? engine.bassManagementConfiguration
        target.frequencyHz = min(max(hz, SystemSetupTopologyPreset.crossoverRangeHz.lowerBound),
                                 SystemSetupTopologyPreset.crossoverRangeHz.upperBound)
        do {
            try profiles.replaceSelectedSystemBassManagement(target)
        } catch {
            message = error.localizedDescription
            return
        }
        topologyPreset.crossoverHz = target.frequencyHz
        if outputGroupsEnabled { noteCrossoverChoices() }
        flow.choices.crossoverHz = target.frequencyHz
        computeBass()
        await crossoverSuggestionTask?.value
    }

    /// Installs the bass step. The sub gain, delay and polarity go to the profile as before; with the unified graph and an
    /// enabled profile the optimiser's low-frequency grids also install on the main and sub lanes through the lane plan
    /// (composed with the room design when Correction already ran), so the step is audible.
    /// Class C trial: the designed crossover frequency goes to bass management and the slope to the stereo session.
    func applyMonoBass() {
        if refusedForAnotherSystem() { return }
        guard let design = monoBass else {
            message = "Work out the bass design first."
            return
        }
        let before = profiles.selectedSystemProfile?.state.bassManagement ?? engine.bassManagementConfiguration
        var target = before
        target.frequencyHz = min(max(design.crossoverHz, SystemSetupTopologyPreset.crossoverRangeHz.lowerBound),
                                 SystemSetupTopologyPreset.crossoverRangeHz.upperBound)
        do {
            try profiles.replaceSelectedSystemBassManagement(target)
            do { try editStereoAlignment { $0.monoBassFilter = design.filter } } catch {
                try? profiles.replaceSelectedSystemBassManagement(before)
                throw error
            }
            bassManagementBeforeMono = before
            flow.choices.bassApplied = true
            message = nil
        } catch { message = error.localizedDescription }
    }

    func revertMonoBass() {
        if refusedForAnotherSystem() || bassStartIsUnknown { return }
        do { try putBackMonoBass() } catch {
            message = "Restoring the previous bass settings failed: \(error.localizedDescription)"
        }
    }

    /// The crossover and the filter from before the shared bass, with `also` in the same arrangement write. All or nothing.
    private func putBackMonoBass(also edit: (inout StereoBassAlignment) -> Void = { _ in }) throws {
        let snapshot = flow.snapshot
        let applied = profiles.selectedSystemProfile?.state.bassManagement ?? engine.bassManagementConfiguration
        if var restored = bassManagementBeforeMono ?? snapshot?.bassManagement {
            restored.enabled = applied.enabled
            try profiles.replaceSelectedSystemBassManagement(restored)
        }
        do {
            try editStereoAlignment {
                $0.monoBassFilter = snapshot?.systemArrangement?.stereoAlignment?.monoBassFilter
                edit(&$0)
            }
        } catch {
            try? profiles.replaceSelectedSystemBassManagement(applied)
            throw error
        }
        bassManagementBeforeMono = nil
        flow.choices.bassApplied = false
    }

    func applyBass() async {
        if refusedForAnotherSystem() { return }
        if bassStepMode == .monoBass { applyMonoBass(); return }
        guard let bass, let profile = profiles.measurementProfile else {
            message = calibration.outputGroupRefusal ?? "Work out the bass design first."
            return
        }
        let run = runToken()
        do {
            let before = profiles.measurementCalibrationSnapshot()
            let roomBefore = (engine.roomCorrectionConfiguration, selectedRoomCorrectionSummary)
            let plan = try await makeBassLanePlan(bass)
            let composed = try plan.map { try composeInstall(room: roomOnlyInstall, bass: $0) }
            if let composed { try await engine.precomputeRoomCorrectionPlans(for: composed) }
            let levels = try bass.applying(to: profile)
            try requireSameRun(run)
            if let composed, calibration.measuresOutputGroup {
                try profiles.applyGroupMeasurementProfile(levels, roomCorrection: RoomCorrectionConfiguration(enabled: true, lanes: composed))
            } else {
                try profiles.applyMeasurementProfile(levels)
            }
            if let composed, !calibration.measuresOutputGroup {
                do {
                    try profiles.replaceSelectedSystemRoomCorrection(
                        RoomCorrectionConfiguration(enabled: true, lanes: composed), calibrationSummary: nil)
                } catch {
                    try? profiles.restoreMeasurementCalibration(before)
                    throw error
                }
            }
            settingsBeforeBass = before
            alignmentFollowsBass = false
            roomBeforeBass = roomBefore
            bassLanePlan = plan
            flow.choices.bassApplied = true
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    func revertBass() {
        if refusedForAnotherSystem() { return }
        if bassStepMode == .monoBass { revertMonoBass(); return }
        guard !bassStartIsUnknown else { return }
        do {
            if alignmentFollowsBass {  // the levels are the alignment's by now; only the lanes are the bass step's (G50)
                if let room = roomWithoutBass {
                    try profiles.replaceSelectedSystemRoomCorrection(room.configuration, calibrationSummary: room.summary)
                }
            } else if let previous = settingsBeforeBass {
                try profiles.restoreMeasurementCalibration(previous, room: roomWithoutBass)
            }
            bassIsOff()
        } catch {
            message = "Restoring the previous bass settings failed: \(error.localizedDescription)"
        }
    }

    /// The room correction once the bass step's lanes are out: the room design alone when Correction ran after the bass
    /// step, otherwise what was there before. nil when the bass step installed no lanes.
    private var roomWithoutBass: (configuration: RoomCorrectionConfiguration, summary: RoomCorrectionCalibrationSummary?)? {
        guard bassLanePlan != nil else { return nil }
        if let room = roomOnlyInstall { return (RoomCorrectionConfiguration(enabled: true, lanes: room), nil) }
        return roomBeforeBass
    }

    private func bassIsOff() {
        bassLanePlan = nil
        roomBeforeBass = nil
        settingsBeforeBass = nil
        alignmentFollowsBass = false
        flow.choices.bassApplied = false
    }

    private var selectedRoomCorrectionSummary: RoomCorrectionCalibrationSummary? {
        profiles.systemProfiles.first { $0.id == ownSystemID }?.state.roomCorrectionCalibration
    }

    /// The lane layout of the enabled profile on the selected output, or nil on the filter path (legacy kernel, no profile).
    private func laneLayout() throws
        -> (shape: UnifiedGraphLayoutShape, subs: Int)? {
        guard let routePlan = try profiles.measurementLaneRoutePlan() else { return nil }
        guard let shape = UnifiedGraphLayoutShape(roles: routePlan.programLayout.roles) else { return nil }
        return (shape, Int(routePlan.subwooferCount))
    }

    private func makeBassLanePlan(
        _ bass: SystemSetupBassDesign
    ) async throws -> RoomCorrectionBassApplyPlan? {
        guard bass.mode == .jointOptimised, let layout = try laneLayout() else { return nil }
        return try bass.lanePlan(
            frontLeft: layout.shape.frontLeft, frontRight: layout.shape.frontRight,
            programLaneCount: layout.shape.laneCount, subwooferCount: layout.subs,
            latencyMode: roomOnlyInstall?.design.latencyMode ?? correctionMode.latencyMode)
    }

    /// The lanes to install: the room design and the bass grids composed (either may be absent).
    private func composeInstall(room: RoomCorrectionLaneInstall?, bass: RoomCorrectionBassApplyPlan?) throws -> RoomCorrectionLaneInstall {
        let layoutSource = room.map { ($0.programLaneCount, $0.subwooferCount) }
            ?? bass.map { ($0.design.laneCount - $0.subLanes.count, $0.subLanes.count) }
        guard let (program, subs) = layoutSource else { throw RoomCorrectionLaneComposerError.nothingToCompose }
        return try RoomCorrectionLaneComposer.compose(
            room: room, bass: bass, name: room?.name ?? "Guided Setup Bass", programLaneCount: program, subwooferCount: subs)
    }

    // MARK: Correction

    /// The kind Apply designs: timing only only while the flag is on.
    var effectiveCorrectionKind: RoomCorrectionCorrectionKind { timingOnlyEnabled ? correctionKind : .levelAndTiming }

    /// The included seats, for the timing-only three-seat rule.
    var includedSeatCount: Int { calibration.seats.filter { $0.included && $0.weight > 0 }.count }

    /// Why timing only cannot be applied with the seats measured, or nil (Q10).
    var timingOnlySeatRefusal: String? {
        effectiveCorrectionKind == .timingOnly ? SystemSetupTimingOnly.seatRefusal(included: includedSeatCount) : nil
    }

    /// Note 6: the user's EQ has its own phase choice; shown with the timing-only choice.
    var timingOnlyEQNote: String? {
        effectiveCorrectionKind == .timingOnly ? SystemSetupTimingOnly.eqNote(engine.stereoEQConfiguration) : nil
    }

    /// G10 (b): shown with the timing-only choice when the Bass step's lanes are applied with it.
    var timingOnlyBassNote: String? {
        effectiveCorrectionKind == .timingOnly && bassLanePlan != nil ? SystemSetupTimingOnly.bassNote : nil
    }

    /// The Correct choice (Q9). Timing only forces the Music latency. An applied correction is reverted first.
    func chooseCorrectionKind(_ kind: RoomCorrectionCorrectionKind) {
        guard timingOnlyEnabled, !flow.choices.correctionApplied else { return }
        correctionKind = kind
        flow.choices.correctionKind = kind == .timingOnly ? .timingOnly : nil
        if kind == .timingOnly { correctionMode = .music }
        persistSession()
    }

    /// Builds the flow's Room Correction project from the seat records (no second measurement),
    /// then designs with the Room Correction workspace's own path.
    func prepareCorrection() {
        guard let rate = flow.choices.sampleRate, let systemID = profiles.selectedSystemProfileID else { return }
        do {
            try requireOwnSystem()
            useOwnMeasurements()
            try profiles.requireGroupCrossoverLoaded()
            let input = microphone.selectedInputDevice
            let sweep = microphone.sweepSettings(sampleRate: rate, levelDBFS: flow.choices.sweepLevelDBFS)
            let mic = RoomCorrectionMicrophone(
                stableID: input?.uid, displayName: input?.name ?? "Measurement Microphone", manufacturer: nil,
                inputChannelIndex: microphone.selectedInputChannelIndex, calibration: microphone.microphoneCalibration)
            let project = try SystemSetupRoomProjectAdapter.project(
                playbackSystemID: systemID, name: "\(profiles.selectedSystemProfileName) Guided Setup",
                seats: calibration.seats, measurements: calibration.measurements, sampleRate: rate,
                sweep: sweep, microphone: mic)
            try roomProjects.adoptProject(project)
            correctionIsPrepared = true
            message = nil
        } catch {
            correctionIsPrepared = false
            message = error.localizedDescription
        }
    }

    /// Trial apply. With the unified graph and an enabled speaker profile the wizard designs one grid per front lane over
    /// the seat impulse responses, precomputes the plan at every rate the output exposes, and deploys the lanes (mixed phase
    /// in music mode when the plan's latency fits the budget at every rate; verification still gates saving). Otherwise
    /// (legacy kernel, no profile) it falls back to the stereo minimum-phase filter through the project controller.
    func applyCorrection() async {
        if let reason = MeasurementVerdictRules.blockingReason(flow.choices.seatVerdicts) {
            message = reason
            return
        }
        guard bassStepMode == .monoBass || !bassStartIsUnknown else { return }
        let run = runToken()
        do {
            try requireOwnSystem()
            try profiles.requireGroupCrossoverLoaded()
            if !correctionIsPrepared { prepareCorrection() }
            guard correctionIsPrepared else { return }
            // E30 G50: this Apply is the later choice than a Room Correction page change that still designs; one made while
            // this designs is later than the Apply.
            roomProjects.replaceStrengthChange()
            let strengthChanges = roomProjects.strengthRevision
            func requireSameStrength() throws {
                guard strengthChanges == roomProjects.strengthRevision else {
                    throw RoomCorrectionProjectControllerError.designInputsChanged
                }
            }
            if effectiveCorrectionKind == .timingOnly {
                try await applyTimingOnlyCorrection(for: run, requireSameStrength: requireSameStrength)
                flow.choices.correctionApplied = true
                message = nil
                return
            }
            try roomProjects.setTarget(correctionTarget.curve)
            if let roomInstall = try await makeLaneInstall() {
                let install = try composeInstall(room: roomInstall, bass: bassLanePlan)
                try await engine.precomputeRoomCorrectionPlans(for: install)
                let rates = engine.setupCorrectionSampleRates(fallback: flow.choices.sampleRate)
                var mixed = false
                var finalInstall = install
                if correctionMode == .music {
                    mixed = try rates.allSatisfy { rate in
                        RoomCorrectionLaneInstall.latencyFits(
                            try engine.roomCorrectionRateCache.plan(for: install.design, sampleRate: rate), mode: install.design.latencyMode)
                    }
                }
                var finalRoom = roomInstall
                if !mixed, install.design.latencyMode.isMixedPhase {
                    try requireSameRun(run)
                    finalRoom = try await makeLaneInstall(forceMode: .video) ?? roomInstall
                    finalInstall = try composeInstall(room: finalRoom, bass: bassLanePlan)
                    try await engine.precomputeRoomCorrectionPlans(for: finalInstall)
                }
                try profiles.requireGroupCrossoverLoaded() // the system can change while the design runs
                try requireSameRun(run)
                try requireSameStrength()
                try profiles.replaceSelectedSystemRoomCorrection(
                    RoomCorrectionConfiguration(enabled: true, lanes: finalInstall), calibrationSummary: nil)
                roomOnlyInstall = finalRoom  // only once it is in force: Revert of the bass step installs it (G58)
                abxRooms = nil
                flow.choices.designKind = mixed ? .mixedPhase : .minimumPhase
                seatPredictions = []
                if let frequencies = try? RoomCorrectionCore.gridFrequencies() {
                    correctionPrediction = .grids(frequenciesHz: frequencies, correctionDB: finalRoom.design.lanes.map(\.grid.correctionDB))
                }
            } else {
                // E38 S23 (I9, G85): the design and its verification run off the main actor; the verification made with
                // the design is remembered, so the report and the deploy check reuse it.
                let design = try await roomProjects.generateDesignOffMain(
                    parameters: SystemSetupCorrectionPlan.parameters(limitHz: correctionLimitHz), name: "Guided Setup \(correctionTarget.title)")
                let report = try await roomProjects.verificationOffMain(for: design)
                try requireSameRun(run)
                try requireSameStrength()
                // Reuses the report above; a project change in between can still make it wait, so it asks again after it.
                try await roomProjects.deploySelectedDesignOffMain {
                    try self.requireSameRun(run)
                    try requireSameStrength()
                    try self.profiles.requireGroupCrossoverLoaded()
                }
                seatPredictions = SystemSetupSeatPrediction.make(from: report)
                if let predicted = design.predictedLeftResponse, let measured = roomProjects.project?.aggregate?.leftResponse {
                    correctionPrediction = .responses(predicted: predicted, measured: measured)
                } else {
                    correctionPrediction = nil
                }
                flow.choices.designKind = correctionMode.designKind(mixedPhaseAllowed: false)
            }
            flow.choices.correctionApplied = true
            message = laneSourceNotice
        } catch {
            message = error.localizedDescription
        }
    }

    /// E38 S5 (I2, note 6): timing only. Zero-dB grids with the seats' shared excess phase on the front lanes, composed
    /// with the Bass step's grids, planned at every output rate; only then is the profile changed. No video fallback:
    /// a plan that does not fit is refused with the reason and the previous correction stays.
    private func applyTimingOnlyCorrection(for run: RunToken, requireSameStrength: () throws -> Void) async throws {
        let included = includedSeatCount
        guard included >= SystemSetupTimingOnly.minimumSeats else {
            throw RoomCorrectionTimingOnlyError.needsThreeSeats(included: included)
        }
        guard let roomInstall = try await makeLaneInstall(kind: .timingOnly) else {
            throw RoomCorrectionTimingOnlyError.needsRoomLanes
        }
        let install = try composeInstall(room: roomInstall, bass: bassLanePlan)
        let rates = engine.setupCorrectionSampleRates(fallback: flow.choices.sampleRate)
        let cache = engine.roomCorrectionRateCache
        let plans = timingOnlyPlans
        try await Task.detached(priority: .userInitiated) { try plans(install, rates, cache) }.value
        try profiles.requireGroupCrossoverLoaded()
        try requireSameRun(run)
        try requireSameStrength()
        try profiles.replaceSelectedSystemRoomCorrection(
            RoomCorrectionConfiguration(enabled: true, lanes: install), calibrationSummary: nil)
        roomOnlyInstall = roomInstall  // as above (G58)
        abxRooms = nil
        // Mixed phase, so verification gates Save as it does for any mixed-phase design.
        flow.choices.designKind = .mixedPhase
        seatPredictions = []
        if let frequencies = try? RoomCorrectionCore.gridFrequencies() {
            correctionPrediction = .timing(
                frequenciesHz: frequencies, phaseRadians: roomInstall.design.lanes.map(\.grid.correctionPhaseRadians))
        }
    }

    /// The lane-plan form of the correction, or nil when the filter path applies (legacy kernel, no enabled profile).
    /// E38 S5: `kind` timing only designs zero-dB mixed-phase grids at the Music latency from the seats alone (the
    /// moving-mic source and the correction limit do not apply to a correction that does not change level).
    private func makeLaneInstall(
        forceMode: RoomCorrectionLatencyMode? = nil, kind: RoomCorrectionCorrectionKind = .levelAndTiming
    ) async throws -> RoomCorrectionLaneInstall? {
        let timingOnly = kind == .timingOnly
        guard let rate = flow.choices.sampleRate,
              let routePlan = try profiles.measurementLaneRoutePlan() else { return nil }
        guard let shape = UnifiedGraphLayoutShape(roles: routePlan.programLayout.roles) else { return nil }
        let included = calibration.seats.filter { $0.included && $0.weight > 0 }
        guard !included.isEmpty else { return nil }
        var mode = timingOnly ? RoomCorrectionLatencyMode.defaultMusic : (forceMode ?? correctionMode.latencyMode)
        // E38 S3 (note 10, Q2): with the moving-mic source the lanes take their magnitude from it above the split and
        // their excess phase from the seats; mixed-phase needs three seats, else minimum-phase with the reason.
        // E38 S5 (note 6): timing only takes no magnitude, so it ignores the moving-mic source.
        let laneSource = timingOnly ? (use: nil, notice: nil) : roomProjects.laneDesignSource()
        laneSourceNotice = laneSource.notice
        if let use = laneSource.use, mode.isMixedPhase,
           let reason = RoomCorrectionSourcePolicy.refusal(.mixedPhase, sweepPositions: included.count, split: use.split) {
            mode = .video
            laneSourceNotice = reason
        }
        let limitHz = timingOnly ? nil : correctionLimitHz
        // E30 S2: the core scales the correction; timing only is never scaled, and 1 leaves the design as before.
        let strength = correctionStrengthEnabled && !timingOnly ? correctionStrength : 1
        let strengthOptions: RoomCorrectionCore.PageDesignOptions? = strength == 1 ? nil : .init(strength: strength)
        let gridFrequencies = limitHz == nil ? [] : try RoomCorrectionCore.gridFrequencies()
        var lanes: [RoomCorrectionLaneDesign] = []
        for (source, lane) in [(MultichannelCalibrationSource.speaker(.frontLeft), shape.frontLeft),
                               (.speaker(.frontRight), shape.frontRight)] {
            guard calibration.sources.contains(source), let lane else { continue }
            let seats = try included.map { seat -> RoomCorrectionCore.SeatImpulseResponse in
                guard let measurement = calibration.measurements.last(where: { $0.seatID == seat.id && $0.source == source }) else {
                    throw SystemSetupBassError.missingMeasurement(seat: seat.name, source: source.displayName)
                }
                guard let arrival = measurement.channel.quality.directArrivalSeconds, arrival.isFinite, arrival >= 0 else {
                    throw SystemSetupBassError.missingArrival(source: source.displayName)
                }
                return .init(samples: measurement.channel.impulseResponse, arrivalFrames: arrival * rate, weight: seat.weight)
            }
            let pair = laneSource.use.map { source == .speaker(.frontLeft) ? $0.source.leftResponse : $0.source.rightResponse }
            let split = laneSource.use?.split
            let laneMode = mode
            var grid = try await Task.detached(priority: .userInitiated) {
                if let pair, let split {
                    return try RoomCorrectionLaneSourceDesign.designGrid(
                        seats: seats, sampleRate: rate, mode: laneMode, pair: pair, split: split, pageOptions: strengthOptions).design
                }
                return try RoomCorrectionCore.designGrid(
                    seats: seats, sampleRate: rate, mainSeat: 0, mode: laneMode, kind: kind, pageOptions: strengthOptions)
            }.value
            if let limitHz { SystemSetupCorrectionLimit.apply(to: &grid, frequenciesHz: gridFrequencies, limitHz: limitHz) }
            lanes.append(RoomCorrectionLaneDesign(lane: lane, grid: grid))
        }
        guard !lanes.isEmpty else { return nil }
        let design = RoomCorrectionMultiLaneDesign(
            latencyMode: mode, laneCount: shape.laneCount + Int(routePlan.subwooferCount), lanes: lanes,
            correctionKind: kind)
        return RoomCorrectionLaneInstall(
            name: timingOnly ? "Guided Setup \(SystemSetupTimingOnly.activeName)" : "Guided Setup \(correctionTarget.title)",
            design: design, programLaneCount: shape.laneCount,
            subwooferCount: Int(routePlan.subwooferCount))
    }

    func revertCorrection() {
        if refusedForAnotherSystem() { return }
        guard let snapshot = flow.snapshot, bassStepMode == .monoBass || !bassStartIsUnknown else { return }
        do {
            try profiles.requireGroupCrossoverLoaded()
            if let bassPlan = bassLanePlan {  // Bass Apply stays in force: its grids go back on their own, in one write (G55)
                try profiles.replaceSelectedSystemRoomCorrection(
                    RoomCorrectionConfiguration(enabled: true, lanes: try composeInstall(room: nil, bass: bassPlan)),
                    calibrationSummary: nil)
            } else {
                try profiles.replaceSelectedSystemRoomCorrection(
                    snapshot.roomCorrection, calibrationSummary: snapshot.roomCorrectionCalibration)
            }
            roomOnlyInstall = nil
            abxRooms = nil
            abxIsTimingOnly = false
            flow.choices.correctionApplied = false
            seatPredictions = []
            correctionPrediction = nil
        } catch {
            message = "Restoring the previous correction failed: \(error.localizedDescription)"
        }
    }

    // MARK: Verify (design note 7)

    /// The main seat's predicted error after correction, from the Correction step.
    var predictedMainSeatErrorDB: Double { seatPredictions.first?.rmsErrorAfterDB ?? 0 }

    /// What the live check compares: the installed plan's lane-0 stage and latency (what the graph actually runs) at the
    /// main seat's measured room, against a sweep played through the running graph. Falls back to the published filter on
    /// the stereo path.
    func verificationCandidate(sampleRate rate: Double) throws -> RoomCorrectionDeployCandidate {
        guard let mainSeat = roomProjects.positions.first else {
            throw SystemSetupVerificationError.couldNotMeasure("No measured main seat is available.")
        }
        let criteria = RoomCorrectionPostApplyCriteria()
        let impulse = mainSeat.left.impulseResponse
        var peak = 0
        for index in impulse.indices where abs(impulse[index]) > abs(impulse[peak]) { peak = index }
        let plan: RoomCorrectionLanePlan
        let stage: RoomCorrectionLaneStage
        var measuredLane = 0
        var kind: RoomCorrectionDeployCandidate.Kind = .minimumPhase
        if let installed = engine.installedRoomCorrectionPlan(sampleRate: rate), let first = installed.stages.first {
            plan = installed
            measuredLane = first.laneMask.trailingZeroBitCount
            stage = installed.stages.first { $0.laneMask & (1 << UInt64(measuredLane)) != 0 } ?? first
            kind = flow.choices.designKind == .mixedPhase ? .mixedPhase : .minimumPhase
        } else {
            guard let design = roomProjects.selectedDesign else {
                throw SystemSetupVerificationError.couldNotMeasure("No correction design is selected.")
            }
            let filter = try design.deploymentFilter()
            stage = RoomCorrectionLaneStage(laneMask: 1, taps: filter.leftTaps)
            plan = RoomCorrectionLanePlan(
                designID: design.id, sampleRate: rate, stages: [stage],
                declaredLatencyFrames: filter.declaredLatencyFrames, laneCount: 2)
        }
        let predicted: RoomCorrectionBandedResponse
        if let paths = try bassPredictionPaths(plan: plan, measuredLane: measuredLane, sampleRate: rate), paths.count > 1 {
            predicted = try RoomCorrectionPostApplyVerifier.prediction(
                paths: paths, declaredLatencyFrames: plan.declaredLatencyFrames, sampleRate: rate, criteria: criteria)
        } else {
            predicted = try RoomCorrectionPostApplyVerifier.prediction(
                roomImpulse: impulse, roomArrivalFrames: Double(peak), stage: stage,
                declaredLatencyFrames: plan.declaredLatencyFrames, sampleRate: rate, criteria: criteria)
        }
        var predictionCheck = RoomCorrectionPredictionCheck(passed: true, rmsErrorDB: predictedMainSeatErrorDB, reasons: [])
        // E38 S5 (note 7): a measured lane that is timing only is first checked as an all-pass of the installed stage.
        if let installed = profiles.selectedSystemProfile?.state.roomCorrection.lanes,
           installed.design.correctionKind == .timingOnly,
           let lane = installed.design.lanes.first(where: { $0.lane == measuredLane }),
           installed.design.correctionKind.synthesisKind(for: lane.grid) == .timingOnly {
            predictionCheck = try RoomCorrectionPredictionCheck.check(
                stage: stage, grid: lane.grid, sampleRate: rate, declaredLatencyFrames: plan.declaredLatencyFrames,
                latencyMode: installed.design.latencyMode, criteria: criteria, kind: .timingOnly)
        }
        return RoomCorrectionDeployCandidate(
            designID: plan.designID.uuidString, kind: kind, sampleRate: rate, lanePlan: plan,
            latencyMode: correctionMode.latencyMode, measuredLane: measuredLane,
            predictionCheck: predictionCheck,
            predicted: predicted, sweepFrames: Int(2 * rate))
    }

    /// With the joint bass installed, a sweep on the measured lane reaches the main seat through that lane's main and through
    /// every subwoofer (the generator sits ahead of bass management): one path each, from the seat's own measurements.
    /// Nil when no bass design is installed. The bass-management crossover is not modelled (an E22 bench item).
    private func bassPredictionPaths(
        plan: RoomCorrectionLanePlan, measuredLane: Int, sampleRate rate: Double
    ) throws -> [RoomCorrectionPredictionPath]? {
        guard let bassPlan = bassLanePlan, let bass, let seat = calibration.seats.first(where: { $0.included && $0.weight > 0 })
        else { return nil }
        // The installed alignment delay on the lane: the room's plus the bass design's.
        let laneDelays = try composeInstall(room: roomOnlyInstall, bass: bassPlan).laneDelays
        let sources = bass.channelSources.enumerated().map { index, source -> RoomCorrectionJointBassSource in
            let measurement = calibration.measurements.last { $0.seatID == seat.id && $0.source == source }
            var item = RoomCorrectionJointBassSource(
                isSubwoofer: { if case .subwoofer = source { return true } else { return false } }(),
                impulse: measurement?.channel.impulseResponse,
                directArrivalSeconds: measurement?.channel.quality.directArrivalSeconds)
            if item.isSubwoofer {
                let row = bass.rows[index]
                item.gainDB = row.gainDB
                item.delayMilliseconds = row.delayMilliseconds
                item.polarityInverted = row.polarityInverted
            }
            return item
        }
        return RoomCorrectionPostApplyVerifier.jointBassPaths(
            sources: sources, mainLanes: bassPlan.mainLanes, subLanes: bassPlan.subLanes, plan: plan,
            measuredLane: measuredLane, laneDelays: laneDelays, sampleRate: rate)
    }

    /// Room insights come from the advisor's analyser over the flow's own Room Correction project.
    func prepareVerify() {
        roomInsights = SystemSetupRoomInsights.make(
            report: roomProjects.project.map { RoomTreatmentAdvisorAnalyzer().analyze(project: $0) })
    }

    /// Measures the main seat again through the live graph. Minimum phase keeps a failed or unavailable
    /// check as "Not verified"; a mixed-phase mismatch, a timeout or a cancel reverts the correction and
    /// returns to Correction.
    func runVerification() {
        guard verificationTask == nil, let rate = flow.choices.sampleRate, !refusedForAnotherSystem() else { return }
        let run = runToken()
        isVerifying = true
        let predicted = predictedMainSeatErrorDB
        let timeout = Self.verificationTimeoutSeconds
        let verifier = self.verifier
        verificationTask = Task { [weak self] in
            var outcome: Result<SystemSetupVerificationReport, Error>
            do {
                let report = try await withThrowingTaskGroup(of: SystemSetupVerificationReport.self) { group in
                    group.addTask {
                        try await verifier.measureMainSeat(predictedErrorDB: predicted, sampleRate: rate)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        throw SystemSetupVerificationError.timedOut(seconds: timeout)
                    }
                    defer { group.cancelAll() }
                    guard let first = try await group.next() else { throw SystemSetupVerificationError.timedOut(seconds: timeout) }
                    return first
                }
                outcome = .success(report)
            } catch { outcome = .failure(error) }
            self?.finishVerification(outcome, run: run)
        }
    }

    func cancelVerification() { verificationTask?.cancel() }

    private func finishVerification(_ outcome: Result<SystemSetupVerificationReport, Error>, run: RunToken) {
        verificationTask = nil
        isVerifying = false
        guard stayedOnOwnSystem(since: run) else {
            // E39 S6f (G103): the sweep did not hear this system's correction, or the setup is over. Nothing is taken off.
            guard isSameRevision(run) else { return }
            verificationReport = nil
            verificationSummary = nil
            flow.choices.verificationPassed = nil
            message = anotherSystemReason ?? "Another Playback System was selected during the check. Verify again."
            persistSession()
            return
        }
        let kind = flow.choices.designKind
        switch outcome {
        case .success(let report):
            verificationReport = report
            if report.passed || kind == .minimumPhase {
                flow.choices.verificationPassed = report.passed
                verificationSummary = .make(report: report, designKind: kind)
            } else {
                failVerification(reason: "Verification did not match the design; the correction was reverted.")
            }
        case .failure(let error):
            var unavailable = error is SystemSetupVerificationError
            if case .timedOut? = error as? SystemSetupVerificationError { unavailable = false }
            if unavailable && kind == .minimumPhase {
                verificationReport = nil
                flow.choices.verificationPassed = false
                verificationSummary = .make(report: nil, designKind: kind, failure: error.localizedDescription)
            } else {
                let reason = error is CancellationError
                    ? "Verification was canceled; the correction was reverted." : error.localizedDescription
                failVerification(reason: reason)
            }
        }
        persistSession()
    }

    private func failVerification(reason: String) {
        revertCorrection()
        // A group's correction that could not be taken off stays marked as applied, so Revert stays available (E39 S6b).
        let notReverted = calibration.measuresOutputGroup && flow.choices.correctionApplied ? message : nil
        verificationReport = nil
        verificationSummary = SystemSetupVerificationSummary(
            verdict: .failed, headline: "Verification failed", detail: notReverted ?? reason)
        flow.verificationFailed(reason: notReverted ?? reason)
        if notReverted != nil { flow.choices.correctionApplied = true }
        message = notReverted ?? reason
    }

    // MARK: Compare by ear (E24 S9, blind ABX)

    /// Why the ABX cannot open right now, or nil.
    var abxUnavailableReason: String? {
        guard flow.choices.correctionApplied, roomOnlyInstall != nil else { return "Apply the correction first." }
        if abxPreparing { return "Preparing the two designs." }
        return abxPlayer.unavailableReason
    }

    /// Opens the blind ABX of minimum against mixed phase: the applied design is kept, the other is designed from the
    /// same seats, both are composed with the bass design and cached at every output rate, then matched on level and
    /// latency at the session rate. The profile is not changed; the engine plays the candidates as an override.
    func openABX() async {
        guard abx == nil, let applied = roomOnlyInstall else { return }
        if refusedForAnotherSystem() { return }
        if let reason = abxUnavailableReason { message = reason; return }
        let run = runToken()
        abxPreparing = true
        defer { abxPreparing = false }
        if SystemSetupTimingOnly.describe(applied).timingOnly {
            await openTimingOnlyABX(applied, run: run)
            return
        }
        do {
            let appliedIsMixed = flow.choices.designKind == .mixedPhase
            let minimum: RoomCorrectionLaneInstall
            let mixed: RoomCorrectionLaneInstall
            if let cached = abxRooms {
                (minimum, mixed) = cached
            } else if appliedIsMixed {
                mixed = applied
                guard let other = try await makeLaneInstall(forceMode: .video) else { throw RoomCorrectionABXError.noProgramLanes }
                minimum = other
            } else {
                minimum = applied
                guard let other = try await makeLaneInstall(
                    forceMode: correctionMode == .music ? .defaultMusic : .music50ms) else { throw RoomCorrectionABXError.noProgramLanes }
                mixed = other
            }
            let installA = try composeInstall(room: minimum, bass: bassLanePlan)
            let installB = try composeInstall(room: mixed, bass: bassLanePlan)
            try await engine.precomputeRoomCorrectionPlans(for: installA)
            try await engine.precomputeRoomCorrectionPlans(for: installB)
            let rates = engine.setupCorrectionSampleRates(fallback: flow.choices.sampleRate)
            let rate = engine.selectedOutputDevice?.nominalSampleRate ?? flow.choices.sampleRate ?? 48_000
            abxMixedFitsEveryRate = try rates.allSatisfy {
                RoomCorrectionLaneInstall.latencyFits(
                    try engine.roomCorrectionRateCache.plan(for: installB.design, sampleRate: $0), mode: installB.design.latencyMode)
            }
            let planA = try engine.roomCorrectionRateCache.plan(for: installA.design, sampleRate: rate)
            let planB = try engine.roomCorrectionRateCache.plan(for: installB.design, sampleRate: rate)
            let common = Set(installA.design.lanes.map(\.lane)).intersection(installB.design.lanes.map(\.lane))
                .filter { $0 < installA.programLaneCount }.sorted()
            let match = try RoomCorrectionABXMatch.make(a: planA, b: planB, programLanes: common)
            let listening = calibration.seats.filter { $0.included && $0.weight > 0 }
            try requireSameRun(run)
            abxRooms = (minimum, mixed)
            abxIsTimingOnly = false
            abx = try RoomCorrectionABXController(
                player: abxPlayer, a: installA, b: installB, match: match, seatCount: listening.count,
                seatNames: listening.map(\.name), logDirectory: abxDirectory, switchHold: abxSwitchHold)
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    /// E38 S5 (note 6): the timing-only blind ABX. A is correction off (the same lanes as pure delays, so level and
    /// latency match by construction), B is the applied timing-only design; both are composed with the Bass step's grids.
    /// These runs are logged under their own names and never count for gate G3.
    private func openTimingOnlyABX(_ applied: RoomCorrectionLaneInstall, run: RunToken) async {
        do {
            var off = applied
            off.design = SystemSetupTimingOnly.offDesign(of: applied.design)
            let installA = try composeInstall(room: off, bass: bassLanePlan)
            let installB = try composeInstall(room: applied, bass: bassLanePlan)
            try await engine.precomputeRoomCorrectionPlans(for: installA)
            try await engine.precomputeRoomCorrectionPlans(for: installB)
            let rate = engine.selectedOutputDevice?.nominalSampleRate ?? flow.choices.sampleRate ?? 48_000
            let planA = try engine.roomCorrectionRateCache.plan(for: installA.design, sampleRate: rate)
            let planB = try engine.roomCorrectionRateCache.plan(for: installB.design, sampleRate: rate)
            let lanes = applied.design.lanes.map(\.lane).filter { $0 < applied.programLaneCount }.sorted()
            let match = try RoomCorrectionABXMatch.make(a: planA, b: planB, programLanes: lanes)
            let listening = calibration.seats.filter { $0.included && $0.weight > 0 }
            try requireSameRun(run)
            abxMixedFitsEveryRate = true
            abxIsTimingOnly = true
            abx = try RoomCorrectionABXController(
                player: abxPlayer, a: installA, b: installB, match: match, seatCount: listening.count,
                seatNames: listening.map(\.name), logDirectory: abxDirectory, switchHold: abxSwitchHold,
                names: (RoomCorrectionABXLog.correctionOffName, RoomCorrectionABXLog.timingOnlyName))
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    /// Whether the applied correction is timing only (the ABX card's words and pair follow it).
    var appliedCorrectionIsTimingOnly: Bool { SystemSetupTimingOnly.describe(roomOnlyInstall).timingOnly }

    /// The ABX sheet's names for A and B, in the order they are compared.
    var abxCandidateNames: (a: String, b: String) {
        abxIsTimingOnly
            ? (RoomCorrectionABXLog.correctionOffName, RoomCorrectionABXLog.timingOnlyName)
            : (RoomCorrectionABXLog.minimumPhaseName, RoomCorrectionABXLog.mixedPhaseName)
    }

    /// Closing without Keep returns to the applied design.
    func closeABX() {
        abx?.close()
        abx = nil
        abxIsTimingOnly = false
    }

    /// Why "Keep B" (mixed phase) is not offered, or nil.
    var keepMixedPhaseUnavailableReason: String? {
        abxMixedFitsEveryRate ? nil : "Mixed phase does not fit the latency budget at every rate this output supports."
    }

    /// Keep A (minimum phase) or Keep B (mixed phase) after a finished run (Q15). The kept design is what Save stores.
    /// Keeping the applied design changes nothing. Keeping the other one writes its install as Apply does, clears the
    /// verification and returns to Verify, because that design has not been verified.
    func keepABXCandidate(_ kind: SystemSetupDesignKind) {
        do {
            try requireOwnSystem()
            try profiles.requireGroupCrossoverLoaded()
        } catch {
            closeABX() // the message shows behind the sheet
            message = error.localizedDescription
            return
        }
        if abxIsTimingOnly {
            keepTimingOnlyABXCandidate(keepTimingOnly: kind == .mixedPhase)
            return
        }
        guard let controller = abx, controller.phase == .finished, let rooms = abxRooms else { return }
        if kind == .mixedPhase, let reason = keepMixedPhaseUnavailableReason { message = reason; return }
        controller.close()
        abx = nil
        guard kind != flow.choices.designKind else { return }
        do {
            let install = try composeInstall(room: kind == .mixedPhase ? rooms.mixed : rooms.minimum, bass: bassLanePlan)
            try profiles.replaceSelectedSystemRoomCorrection(
                RoomCorrectionConfiguration(enabled: true, lanes: install), calibrationSummary: nil)
            roomOnlyInstall = kind == .mixedPhase ? rooms.mixed : rooms.minimum
            abxRooms = (rooms.minimum, rooms.mixed)
            flow.keptDifferentDesign(kind)
            verificationReport = nil
            verificationSummary = nil
            message = "Verify the kept design before saving."
            persistSession()
        } catch {
            message = "Keeping that design failed: \(error.localizedDescription)"
        }
    }

    /// E38 S5: after a finished timing-only run, Keep B (timing only) changes nothing; Keep A (correction off) reverts
    /// the correction as Revert does, leaving the Bass step's grids in force.
    private func keepTimingOnlyABXCandidate(keepTimingOnly: Bool) {
        guard let controller = abx, controller.phase == .finished else { return }
        controller.close()
        abx = nil
        abxIsTimingOnly = false
        guard !keepTimingOnly else { return }
        revertCorrection()
        persistSession()
    }

    // MARK: Save (design notes 7 and 9)

    var savesAsNotVerified: Bool { flow.savesAsNotVerified }

    /// Saves the verified (or, for minimum phase, "Not verified") system as a profile and ends the flow.
    func save() {
        do {
            try requireOwnSystem()
            try engine.requireNoSetupChange()
            try flow.finish()
            let name = SystemSetupSaveNaming.profileName(flow.choices.profileName, notVerified: flow.savesAsNotVerified)
            let previous = profiles.selectedSystemProfileID
            let id = profiles.saveCurrentSystemProfile(named: name)
            // The new saved system, now selected. A save the profiles refused marks nothing.
            if id != previous { bannerStore.markFinished(systemID: id) }
            // E12 S15 (G14): a passing verification is stored with the saved profile, so the Overview reads "verified".
            if flow.choices.verificationPassed == true,
               let design = profiles.selectedSystemProfile?.state.roomCorrectionCalibration?.activeDesignID {
                profiles.recordSystemVerification(designID: design)
            }
            savedProfileName = profiles.systemProfiles.first(where: { $0.id == id })?.name ?? name
            simpleFinished = flow.preset == .simple
            summary = makeSummary()
            sessions.delete(key: sessionKey)
            discardKeptMeasurements()
            message = nil
        } catch let refusal as SystemSetupRefusal {
            message = refusal.reason
        } catch {
            message = error.localizedDescription
        }
    }

    private func makeSummary() -> SystemSetupSummary {
        var arrangementText: String?
        if let arrangement {
            let speakers = arrangement.speakers.count
            let subs = arrangement.subwooferCount
            arrangementText = "\(speakers) \(speakers == 1 ? "speaker" : "speakers")"
                + (subs > 0 ? " and \(subs) \(subs == 1 ? "subwoofer" : "subwoofers")" : "")
        }
        var made = SystemSetupSummary.make(
            profileName: savedProfileName ?? flow.choices.profileName, outputName: engine.selectedOutputDevice?.name,
            sampleRate: flow.choices.sampleRate, arrangementText: arrangementText,
            alignmentApplied: flow.choices.alignmentApplied, bassApplied: flow.choices.bassApplied,
            correctionApplied: flow.choices.correctionApplied, designKind: flow.choices.designKind,
            seatCount: flow.choices.seatNames.count, notVerified: flow.savesAsNotVerified,
            verificationHeadline: verificationSummary?.headline,
            correctionKind: SystemSetupTimingOnly.describe(roomOnlyInstall).timingOnly ? .timingOnly : .levelAndTiming)
        if flow.preset == .simple { made.lines.append(contentsOf: simpleSummaryLines) }
        return made
    }

    /// The summary's "Compare before and after": the same audition switch as the toolbar and the Playback menu.
    func toggleBeforeAfter() {
        do {
            try engine.setAuditionMode(comparingBefore ? .processed : .reference)
            comparingBefore.toggle()
            message = nil
        } catch { message = error.localizedDescription }
    }

    /// Leaves the audition on the processed sound when the summary closes.
    func endComparison() {
        guard comparingBefore else { return }
        try? engine.setAuditionMode(.processed)
        comparingBefore = false
    }

    /// Imports the microphone's calibration file inside the Microphone step.
    func importMicrophoneCalibration(text: String, sourceName: String?) {
        do {
            let imported = try microphone.importMicrophoneCalibration(text: text, sourceName: sourceName)
            flow.choices.microphoneCalibrationFile = imported.sourceName ?? sourceName
            message = nil
            persistSession()
        } catch { message = error.localizedDescription }
    }

    func clearMicrophoneCalibration() {
        microphone.clearMicrophoneCalibration()
        flow.choices.microphoneCalibrationFile = nil
        persistSession()
    }

    func setProfileName(_ name: String) { flow.choices.profileName = name; persistSession() }

    /// The sweep level that reads the target at the main seat. Without a calibrated microphone, or with the noise stopped
    /// (the meter then hears the room), it is the level the noise is set to (E30 G51; owner, 24 Dec 2026).
    func acceptSweepLevel(measuredSPLdBC: Double?) {
        let computes = levelReadsLoudness && (noiseIsPlaying || !engine.masterVolume.seatLevel.isEnabled)
        flow.choices.sweepLevelDBFS = computes
            ? measuredSPLdBC.map { level.sweepLevel(measuredSPLdBC: $0) } ?? level.levelDB : level.levelDB
    }

    func next() {
        guard !isChangingSetup else { return }
        do {
            try requireOwnSystem()
            // The arrangement (with its crossover) is applied when Speakers is left, so Levels by ear plays through it.
            if flow.step == .topology {
                if outputGroupsEnabled { return applySpeakersAndContinue() }
                try applyArrangement()
            }
            try advance()
        } catch let refusal as SystemSetupRefusal {
            message = refusal.reason
        } catch {
            message = error.localizedDescription
        }
    }

    func advance() throws {
        if flow.step == .levels { stopNoise() }
        try flow.next()
        message = nil
        if flow.step == .verify { prepareVerify() }
        if flow.step == .save, flow.choices.profileName.isEmpty {
            flow.choices.profileName = SystemSetupSaveNaming.defaultName(outputName: engine.selectedOutputDevice?.name)
        }
        persistSession()
    }

    func back() {
        guard !isChangingSetup else { return }
        try? flow.back()
        persistSession()
    }

    /// Turns a simple run into the full flow in place (same choices).
    func openFullSetup() {
        do { try flow.openFullSetup(); message = nil; persistSession() } catch { message = error.localizedDescription }
    }

    /// E38 S22: after a simple run saved, starts the full flow over the state the simple run left: the output, the
    /// arrangement, the crossover and the trims come from the saved system, so nothing the user set is reset.
    func beginFullAfterSimple() {
        simpleFinished = false
        savedProfileName = nil
        begin(preset: .full)
    }

    func skip() {
        guard !isChangingSetup else { return }
        if flow.step == .levels { stopNoise() }
        do {
            try flow.skip()
            if flow.step == .save, flow.choices.profileName.isEmpty {
                flow.choices.profileName = SystemSetupSaveNaming.defaultName(outputName: engine.selectedOutputDevice?.name)
            }
            persistSession()
        } catch let refusal as SystemSetupRefusal { message = refusal.reason } catch {}
    }

    /// True once anything has been measured: Cancel then asks first, because it discards the measurements.
    var cancelNeedsConfirmation: Bool { !flow.choices.measurementIDs.isEmpty || parkedRun != nil }

    private func stopEverythingRunning() {
        closeABX()
        stopNoise()
        measureTask?.cancel() // else its loop starts the next sweep
        if isMeasuring || !anotherSystemIsSelected { calibration.cancelMeasurement() } // else it is another page's
        verificationTask?.cancel()
    }

    /// Cancel and Close: what is still being worked out writes nothing any more.
    func endRun() {
        runRevision += 1
        isReapplying = false
        stopEverythingRunning()
    }

    /// The seats and measurements shown and designed from are this system's.
    private func useOwnMeasurements() {
        if let id = startingSystem?.id, isRunning, !calibration.holdsCampaign(of: id) { calibration.prepareForUse() }
    }

    /// Test seam: replaces the restore step so a failed restore can be exercised.
    var restoreOverride: ((PlaybackSystemState) -> String?)?

    /// Puts the settings from before the flow back. Returns why that failed, or nil.
    private func restore(_ snapshot: PlaybackSystemState, byEarTrims: [SystemSetupByEarTrim]? = nil) -> String? {
        if let restoreOverride { return restoreOverride(snapshot) }
        forgetTrialValues(keepsCorrection: false)  // the trial is over; its Revert values belong to it
        let trims = byEarTrims ?? flow.choices.byEarTrims ?? []
        if let startingSystem, profiles.selectedSystemProfileID != startingSystem.id {
            return storeEarlierSettings(snapshot, for: startingSystem, byEarTrims: trims)
        }
        // E38 S52 (G201): by-ear trims go back while the layout plays. Another layout needs playback stopped, with its
        // fade; it stays stopped, so nothing starts on speakers the user did not start.
        earlierSettingsAreBack = false
        let live = engine.takesLiveSpeakerTrims(from: snapshot.outputDeviceProfile)
        // Processing off holds the output silent: it stays held (the profile write rebuilds the hold), never stopped.
        let stops = !live && engine.transportActive && !engine.processingOffHoldBuilt
            && engine.outputDeviceProfileConfiguration != snapshot.outputDeviceProfile
        if stops { engine.switchProcessingOff() }  // with silence-when-off the output stays muted and held
        do {
            if !live { try profiles.replaceSelectedSystemOutputDeviceProfile(nil) }
            try profiles.replaceSelectedSystemBassManagement(snapshot.bassManagement)
            try profiles.replaceSelectedSystemOutputDeviceProfile(snapshot.outputDeviceProfile)
            try profiles.replaceSelectedSystemArrangement(snapshot.systemArrangement)
            try engine.applyStereoAlignment(snapshot.systemArrangement.flatMap { try? SystemArrangementCompiler.compile($0, preserving: snapshot.outputDeviceProfile, allowsOutputGroups: outputGroupsEnabled).get().stereoAlignment })
            try profiles.replaceSelectedSystemRoomCorrection(
                snapshot.roomCorrection, calibrationSummary: snapshot.roomCorrectionCalibration)
            try profiles.putBackSetupRecords(from: snapshot)
            try restoreByEarRoutingTrims(trims)
            guard stops else { return nil }
            earlierSettingsAreBack = true
            return "Playback was stopped so that your earlier speakers could be put back. Press Start to play."
        } catch {
            return "Restoring the previous settings failed: \(error.localizedDescription)"
        }
    }

    /// Cancel: restores the settings from before the flow and discards the session and its measurements.
    func cancel() {
        if outputGroupsEnabled { return cancelAsSetupChange() }
        endRun()
        sessions.delete(key: sessionKey)
        discardKeptMeasurements()
        endComparison()
        guard let snapshot = try? flow.cancel() else { return }
        restoreOrOfferRetry(snapshot)
    }

    /// E12 S29, "Close and continue later" (decision 32): restores the settings from before the flow and keeps the
    /// session and the measurements. The trial stages are noted so resuming applies them again.
    func closeForLater() {
        guard flow.phase == .running, let snapshot = flow.snapshot else { cancel(); return }
        if outputGroupsEnabled { return closeAsSetupChange() }
        endRun()
        selectedSystemWatch = nil
        endComparison()
        keepForResume()
        persistSession()
        restoreOrOfferRetry(snapshot)
    }

    private func restoreOrOfferRetry(_ snapshot: PlaybackSystemState) {
        restoreFailure = restore(snapshot)
        restoreRetry = restoreFailure == nil || earlierSettingsAreBack
            ? nil : { [weak self] in self?.restoreOrOfferRetry(snapshot) }
    }

    /// What a resumed run needs beside its choices: the trial, the sound and the measurements.
    func keepForResume() {
        noteTrialToReapply()
        flow.choices.correctionModeID = correctionMode.rawValue
        flow.choices.correctionTargetID = correctionTarget.id
        noteCrossoverChoices()
        // Measurements kept earlier and not taken up again are still the run's own; what the system holds now is not.
        if parkedRun != nil {  // G108: they belong to the waiting run, which is past Speakers; this one has none yet
            guard parkedRun?.choices.keptMeasurements != true,
                  let archive = calibration.campaignArchiveForKeeping(of: ownSystemID) else { return }
            if (try? keptCampaigns.save(archive)) != nil { parkedRun?.choices.keptMeasurements = true }
            return
        }
        if flow.choices.keptMeasurements != true, let archive = calibration.campaignArchiveForKeeping(of: ownSystemID) {
            do { try keptCampaigns.save(archive); flow.choices.keptMeasurements = true } catch {
                flow.choices.keptMeasurements = nil
            }
        }
    }

    func noteCrossoverChoices() {
        flow.choices.crossoverHz = topologyPreset.crossoverHz
        flow.choices.crossoverSlope = topologyPreset.slope
        flow.choices.crossoverPhase = topologyPreset.phase
    }

    struct SystemSetupApplyError: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

}
