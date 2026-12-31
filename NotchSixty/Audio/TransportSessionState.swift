import Foundation

/// E23 S4 part 4 (G20): the stereo and binaural session handles, head-tracking status, archived counters and the
/// applied speaker routing of `AudioIOEngine`. Fields are `private(set)`; the transport and setter extensions change
/// them only through these methods, and the counters can only grow by archiving a session's counters.
///
/// Main actor only. Never touched from an audio callback.
@MainActor
@Observable
final class TransportSessionState {
    private(set) var session: CoreAudioTransportSession?
    private(set) var binauralHeadphoneSession: CoreAudioBinauralHeadphoneTransportSession?
    private(set) var headTrackingController: SpatialHeadTrackingController?
    private(set) var headTrackingRuntimeStatus = HeadTrackingRuntimeStatus.disabled
    /// The matrix of the session that is running or being built; the protection merge keys on it.
    private(set) var foldMatrixInUse: FoldDownMatrix?
    /// E35 S3 part 5 (G6): whether the running fold is the virtual-speaker render, or why it is not.
    private(set) var programSurroundStatus = ProgramSurroundStatus.fold
    private(set) var lifetimeArchivedCounters = AudioTransportCounters()
    private(set) var processingSessionArchivedCounters = AudioTransportCounters()
    private(set) var speakerRoutingConfiguration: SpeakerRoutingConfiguration?
    /// E8 S14: mute, solo, Identify and the held first start for the routed session. Session only; never persisted.
    private(set) var commissioning = SpeakerCommissioningState()
    /// E8 S14: the user's "right driver" answers, per way and device UID (loaded on first use).
    private(set) var commissioningConfirmations: SpeakerCommissioningConfirmations?
    @ObservationIgnored var commissioningConfirmationStore = SpeakerCommissioningConfirmationStore()
    /// The HRTF asset the running binaural graph renders.
    private(set) var renderedBinauralProfile: BinauralProfileReference?
    /// Arm token for live treatment targets; advances on every teardown and every disarm.
    @ObservationIgnored private(set) var liveTreatmentGeneration: UInt64 = 0
    /// E38 I6: told of every lifecycle state the engine enters (the raw state, before the processing-off mapping).
    /// Main actor; never called from an audio callback. Nil unless `ProcessingOffSilenceCoordinator` attached one.
    @ObservationIgnored var lifecycleObserver: (@MainActor (AudioLifecycleState) -> Void)?
    /// E23 (G135): what the pages hold now. A stop and start in one step builds a session that asked for nothing while
    /// no page saw the engine stopped, so each session that starts running is told. Set by the pages' demand holders.
    @ObservationIgnored var analysisDemandLedger: AnalysisDemandLedger?
    @ObservationIgnored var heldDetailedMetering: (@MainActor () -> Bool)?
    /// E38 I6 fix: processing is off for the user but the session keeps running and renders silence, so its own
    /// `.mutedWhenTapped` tap keeps other apps off the output. Survives sleep, recovery and internal rebuilds; ends on
    /// Start, `failed`, `endProcessingOffHold` and Quit.
    private(set) var processingOffHold = false
    /// Set by the coordinator: flag on, switch on, permission known and not quitting. Off: Stop tears down as before.
    @ObservationIgnored var processingOffHoldAllowed = false
    /// E38 I6 fix: the input switch stopped a silent processing-off session; its restarts (and retries) start silent.
    @ObservationIgnored var inputSwitchRestartsSilent = false
    /// E36 G47: processing was off when the engine last failed (the failure clears the hold).
    @ObservationIgnored var failedWhileProcessingOff = false
    /// E36 G55: set while an input switch stops or starts the engine, so the staged plug-in rack survives.
    @ObservationIgnored var keepsStagedRack = false
    /// E36 G56: the user Stop count when a setup change left playback stopped that should be playing. Nil otherwise.
    @ObservationIgnored var setupLeftStoppedAtStops: Int?
    /// E36 G56: that change's stop dropped the plug-in rack, and the next switch that plays builds it again.
    @ObservationIgnored var owesRackRebuild = false
    /// Set by the coordinator: starts the session silent again (with its plug-in rack) after a rebuild while held.
    @ObservationIgnored var processingOffRestart: (@MainActor () -> Void)?
    /// E39 S6d: set by `ProductProfileController`: why playback must not start (a stored crossover is not in the engine).
    @ObservationIgnored var storedCrossoverBlock: (@MainActor () -> StoredCrossoverMissingError?)?
    /// E36 S13: whether the optional driver can be turned on, for the refusal's wording.
    @ObservationIgnored var driverInstalled: (@MainActor () -> Bool)?
    /// E39 S6d: set by `ProductController`: starts playback again after a system switch stopped it to change the crossover.
    @ObservationIgnored var setupChangeRestart: (@MainActor () -> Void)?
    /// E39 S6f: set by `ProductController`: the normal start, awaited by a setup change that stopped playback. It starts
    /// nothing once `userStops` differs from the count it is given.
    @ObservationIgnored var setupChangeStart: (@MainActor (_ userStops: Int) async throws -> Void)?
    /// E36 S10: keeps the Mac silent while the Dashboard moves its output; installed by `ProductController`.
    @ObservationIgnored var macOutputHold: MacOutputHold?
    /// E36 S10: the Dashboard's output switch is between its stop and its start.
    private(set) var outputSwitchInProgress = false
    func setOutputSwitchInProgress(_ on: Bool) { outputSwitchInProgress = on }
    /// E39 S6f: a setup change is being written or is starting playback again; a second one is refused.
    @ObservationIgnored var setupChangeRunning = false
    /// E39 S6f (G56): restarts asked for by `setupChangeRestart` that have not ended. Tones and sweeps wait for them.
    @ObservationIgnored var setupRestartsPending = 0
    /// E39 S6f (G91): called when a setup change is over; following a new default output waited for it.
    @ObservationIgnored var setupChangeEnded: (@MainActor () -> Void)?
    /// E39 S6f (G70): how often Stop was asked for. A restart that began before a Stop gives way to it.
    @ObservationIgnored private(set) var userStops = 0
    func noteUserStop() { userStops &+= 1 }
    /// Bumped by every take (`takeDeviceFromProcessingOffHold`). A silent start remembers it before its awaits and
    /// installs its session only if it is unchanged, on the same actor, so a take can never be overtaken (G32).
    @ObservationIgnored var processingOffTakeGeneration = 0
    /// Set by the coordinator while its silent start runs, so a take during the start's awaits is still a take.
    @ObservationIgnored var processingOffStartInFlight = false
    /// Set by the coordinator: told when a task takes the device from the silent session (true) and when that teardown
    /// has finished (false), so the coordinator can silence the output again once the task's own session has ended (G32).
    @ObservationIgnored var processingOffDeviceTaken: (@MainActor (Bool) -> Void)?
    #if DEBUG
    /// E23 G77: tests run this before the Core Audio build, so a fake device can refuse a build (for example with
    /// '!hog') through `start()` and the recovery attempt. Debug builds only; nil unless a test sets it.
    @ObservationIgnored var buildTransportInterceptorForTesting: ((AudioOutputDevice) throws -> Void)?
    /// E39 S6f (G85): told the name of each engine setter step and of the profile save, just before it runs. A throw is
    /// that step's refusal. Debug builds only; nil unless a test sets it.
    @ObservationIgnored var setupWriteObserverForTesting: ((String) throws -> Void)?
    /// E37 G31: when set, `buildRoutedTransport` makes its session here instead of on the HAL, so a test can run the
    /// production routed build (and its satellite wiring) on a fake driver. Debug builds only; nil unless a test sets it.
    @ObservationIgnored var routedSessionFactoryForTesting: ((RoutedSessionRequest) throws -> CoreAudioNChannelTransportSession)?
    #endif

    func setSession(_ value: CoreAudioTransportSession?) { session = value }
    func setBinauralHeadphoneSession(_ value: CoreAudioBinauralHeadphoneTransportSession?) { binauralHeadphoneSession = value }
    func setHeadTrackingController(_ value: SpatialHeadTrackingController?) { headTrackingController = value }
    func setHeadTrackingRuntimeStatus(_ value: HeadTrackingRuntimeStatus) { headTrackingRuntimeStatus = value }
    func setFoldMatrixInUse(_ value: FoldDownMatrix?) { foldMatrixInUse = value }
    func setProgramSurroundStatus(_ value: ProgramSurroundStatus) { programSurroundStatus = value }
    func setSpeakerRoutingConfiguration(_ value: SpeakerRoutingConfiguration?) { speakerRoutingConfiguration = value }
    func setCommissioning(_ value: SpeakerCommissioningState) { commissioning = value }
    func setCommissioningConfirmations(_ value: SpeakerCommissioningConfirmations) { commissioningConfirmations = value }
    func setRenderedBinauralProfile(_ value: BinauralProfileReference?) { renderedBinauralProfile = value }
    func advanceLiveTreatmentGeneration() { liveTreatmentGeneration &+= 1 }
    func setProcessingOffHold(_ value: Bool) { if processingOffHold != value { processingOffHold = value } }

    /// Adds a finished session's counters to both archives; the buffered-frame gauge does not carry over.
    func archive(_ counters: AudioTransportCounters) {
        lifetimeArchivedCounters = lifetimeArchivedCounters + counters
        lifetimeArchivedCounters.bufferedFrames = 0
        processingSessionArchivedCounters = processingSessionArchivedCounters + counters
        processingSessionArchivedCounters.bufferedFrames = 0
    }

    /// A new processing session starts counting from zero; the lifetime archive keeps its total.
    func resetProcessingSessionCounters() { processingSessionArchivedCounters = AudioTransportCounters() }
}

extension AudioIOEngine {
    /// Read-forwarders so callers and the UI keep the old names.
    var transportSession: CoreAudioTransportSession? { transport.session }
    var binauralHeadphoneTransportSession: CoreAudioBinauralHeadphoneTransportSession? { transport.binauralHeadphoneSession }
    var headTrackingController: SpatialHeadTrackingController? { transport.headTrackingController }
    var headTrackingRuntimeStatus: HeadTrackingRuntimeStatus { transport.headTrackingRuntimeStatus }
    var foldMatrixInUse: FoldDownMatrix? { transport.foldMatrixInUse }
    var programSurroundStatus: ProgramSurroundStatus { transport.programSurroundStatus }
    var lifetimeArchivedCounters: AudioTransportCounters { transport.lifetimeArchivedCounters }
    var processingSessionArchivedCounters: AudioTransportCounters { transport.processingSessionArchivedCounters }
    var speakerRoutingConfiguration: SpeakerRoutingConfiguration? { transport.speakerRoutingConfiguration }
    var renderedBinauralProfile: BinauralProfileReference? { transport.renderedBinauralProfile }
    var liveTreatmentGeneration: UInt64 { transport.liveTreatmentGeneration }
}
