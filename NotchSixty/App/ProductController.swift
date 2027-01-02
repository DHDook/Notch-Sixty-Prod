import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct ProductDSPConfiguration: Equatable, Sendable {
    var eq: EQConfiguration
    var stereoEQ: StereoEQConfiguration
    var playback: PlaybackControlConfiguration
    var gain: DSPGainConfiguration
    var bassManagement: BassManagementConfiguration
    var dynamics: DynamicsConfiguration
    var roomCorrection: RoomCorrectionConfiguration
    var speakerIR: SpeakerIRConfiguration

    init(
        eq: EQConfiguration = EQConfiguration(),
        stereoEQ: StereoEQConfiguration = StereoEQConfiguration(),
        playback: PlaybackControlConfiguration = PlaybackControlConfiguration(),
        gain: DSPGainConfiguration = DSPGainConfiguration(),
        bassManagement: BassManagementConfiguration = BassManagementConfiguration(),
        dynamics: DynamicsConfiguration = DynamicsConfiguration(),
        roomCorrection: RoomCorrectionConfiguration = RoomCorrectionConfiguration(),
        speakerIR: SpeakerIRConfiguration = SpeakerIRConfiguration()
    ) {
        self.eq = eq
        self.stereoEQ = stereoEQ
        self.playback = playback
        self.gain = gain
        self.bassManagement = bassManagement
        self.dynamics = dynamics
        self.roomCorrection = roomCorrection
        self.speakerIR = speakerIR
    }
}

struct ProductConfiguration: Equatable, Sendable {
    static let currentSchemaVersion = 6

    var schemaVersion: Int
    var selectedOutputUID: String?
    var masterVolume: MasterVolumeConfiguration
    var dsp: ProductDSPConfiguration

    init(
        schemaVersion: Int = ProductConfiguration.currentSchemaVersion,
        selectedOutputUID: String? = nil,
        masterVolume: MasterVolumeConfiguration = MasterVolumeConfiguration(),
        dsp: ProductDSPConfiguration = ProductDSPConfiguration()
    ) {
        self.schemaVersion = schemaVersion
        self.selectedOutputUID = selectedOutputUID
        self.masterVolume = masterVolume
        self.dsp = dsp
    }
}

enum SafeLaunchAnswer {
    case openNormally, bypassPlugIns, restoreLastKnownGood
}

/// Product-level ownership boundary for application state and services.
///
/// `AudioIOEngine` remains the transport/DSP execution controller. Product-facing
/// configuration is exposed here as a compact snapshot so persistence, presets,
/// and the production UI can grow without turning the transport engine into a
/// replacement for the historical monolithic application store.
@MainActor
final class ProductController: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()

    let audioEngine: AudioIOEngine
    /// E16 S2: the media-key monitor and the global hotkeys (installed by `installAutomationInputs`).
    var volumeKeys: VolumeKeyController?
    var hotkeys: HotkeyController?
    /// E12 S24: resume processing on open (Swift only; behind `e12.settings-page`).
    let resume = ResumeProcessingCoordinator()
    /// E12 S25: automatic backups, restore default settings and erase all data (Settings > Data).
    private(set) lazy var settingsData = SettingsDataManager(
        backup: backup,
        isIdle: { [unowned self] in audioEngine.lifecycleState == .idle },
        afterDataChange: { [unowned self] in
            abComparison.clearAll()
            roomCorrectionProjects.prepareForUse()
            profiles.eqProgramAnalyser.setOn(false)
            profiles.eqProgramAnalyser.setMode(.default)
        })
    let audioUnitHost: AudioUnitHostController
    let profiles: ProductProfileController
    let abComparison: ContentABComparisonController
    let calibration: RoomCorrectionCalibrationController
    let multichannelCalibration: MultichannelCalibrationController
    /// E19 S8: the Room Treatment screen's model (shown behind `e19.mimo-treatment`).
    let mimoTreatment: MIMOTreatmentController
    let mimoTreatmentProbe: MIMOTreatmentProbeRunner
    let roomCorrectionProjects: RoomCorrectionProjectController
    let roomTreatmentAdvisor: RoomTreatmentAdvisorController
    let ambientCompensation: AmbientCompensationController
    let activeQuietZone: ActiveQuietZoneController
    let adaptiveQuietZone: AdaptiveQuietZoneShadow
    let feedForwardSurvey: QuietZoneFeedForwardSurveyController
    let feedForwardShadow: QuietZoneFeedForwardShadow
    /// E4 S25 arming: nil unless `e4.feedforward-live` is on.
    let feedForwardArming: FeedForwardLiveArmingController?
    let hardwareAcceptance: HardwareAcceptanceController
    let backup: NotchSixtyBackupService
    /// E31 S6: named configuration snapshots (Signal path page, backup bundle).
    let snapshots: ConfigurationSnapshotService
    let recovery: ProductRecoveryController
    let headroomAssistant: HeadroomAssistantController
    let reference: ProductionReferenceNavigator
    /// E15 S3: Follow macOS output (dark behind `e15.follow-output`; the listener is installed only in follow mode).
    let outputFollow: OutputFollowCoordinator
    private var outputFollowObservers: [AnyObject] = []
    /// E36 S5: the Settings audio input path (tap or virtual driver), owned here so Quit can restore the system output.
    /// E31 S3: its latency source is the engine's lip-sync total (E36 G13), behind `e31.signal-path`.
    let audioInputPath: AudioInputPathModel
    private var calibrationObservation: AnyCancellable?
    private var multichannelCalibrationObservation: AnyCancellable?
    private var ambientCompensationObservation: AnyCancellable?
    private var activeQuietZoneObservation: AnyCancellable?
    private var audioUnitHostObservation: AnyCancellable?
    private var recoveryObservation: AnyCancellable?
    private var terminationObservation: AnyCancellable?
    private var didShutdownForTermination = false
    private var selectedOutputObservation: ObservationSubscription?
    /// E15 S5: read-only developer probe of the tap and device rates (nil unless the flag and developer tools are on).
    private var sourceRateProbe: SourceRateProbe?
    private var sourceRateProbeSubscription: ObservationSubscription?
    /// E23 S7b: the overload step-down (flag `e23.overload-step-down`; off, it only counts late blocks for diagnostics).
    private(set) var overloadStepDown: OverloadStepDownCoordinator?
    /// E38 I6: the processing-off silence tap and its status (flag `e38.silence-when-off`; off, nothing is hooked).
    private(set) var processingOffSilence: ProcessingOffSilenceCoordinator?
    /// E38 I6: processing stayed off at launch, so the silent session starts (no-op with the flag off). Never in an XCTest
    /// host: tests drive their own engines, and a real session there would touch Core Audio.
    var startsSilentAtLaunch = !ProductProcessEnvironment.isHostingTests
    /// E38 I6 (G11): false while processing is off with `e38.silence-when-off` on, for every volume entry point.
    var volumeControlsLive: Bool {
        ProcessingOffPresentation.volumeControlsLive(
            flagEnabled: processingOffSilence?.flagEnabled ?? false, lifecycle: audioEngine.lifecycleState)
    }
    static let selectedOutputDefaultsKey = "audio.selectedOutputUID"

    init() {
        let launchSignpost = AppSignposts.signposter.beginInterval("launchServices")
        defer { AppSignposts.signposter.endInterval("launchServices", launchSignpost) }
        let audioEngine = AudioIOEngine(
            initialRouteConfiguration: AudioRouteConfiguration(
                selectedOutputUID: ProductProcessEnvironment.preferences.string(
                    forKey: Self.selectedOutputDefaultsKey
                )
            ),
            masterVolumeStore: UserDefaultsMasterVolumeStore()
        )
        audioEngine.recovery.muteRecords = SetupMuteRecordStore.forCurrentProcess()  // E39 G98
        audioInputPath = AudioInputPathModel.production(
            openURL: { NSWorkspace.shared.open($0) },
            latencySource: LipSyncLatencySource.make(
                totals: { [weak audioEngine] in audioEngine?.lipSyncTotals() },
                offMain: { [weak audioEngine] in await audioEngine?.lipSyncTotalsOffMain() }))
        // E4 S32: the live-output flags are decided in one place so a test drives the production configuration.
        let adaptiveTonalLive = QuietZoneFlagWiring.configureEngine(audioEngine, flags: FeatureFlags())
        let audioUnitHost = AudioUnitHostController()
        audioUnitHost.rateAdaptEnabled = FeatureFlags().isEnabled(.rateAdapt)
        let profiles = ProductProfileController(
            engine: audioEngine,
            audioUnitHost: audioUnitHost
        )
        let calibration = RoomCorrectionCalibrationController(
            engine: audioEngine
        )
        self.audioEngine = audioEngine
        self.audioUnitHost = audioUnitHost
        self.profiles = profiles
        let abComparison = ContentABComparisonController(profiles: profiles)
        self.abComparison = abComparison
        self.calibration = calibration
        let multichannelCalibration = MultichannelCalibrationController(
            engine: audioEngine,
            profiles: profiles,
            microphone: calibration
        )
        self.multichannelCalibration = multichannelCalibration
        // E19 S12c: the treated repeat measurement's captures, from the cued sweep stimulus and the seat microphone.
        let mimoProbe = MIMOTreatmentProbeRunner(
            treatment: audioEngine.treatment, capturer: MIMOTreatmentProbeCapturer.production(engine: audioEngine, calibration: calibration), armProbe: { [audioEngine] in try await audioEngine.requestMIMOProbeArm() })
        self.mimoTreatmentProbe = mimoProbe
        self.mimoTreatment = MIMOTreatmentController(
            host: audioEngine, flags: FeatureFlags(),
            seats: { multichannelCalibration.seats },
            baseline: { multichannelCalibration.measurements },
            treated: { mimoProbe.treatedMeasurements },
            wayMeasurer: CalibrationTreatmentWayMeasurer(calibration: multichannelCalibration),
            calibrationChanges: multichannelCalibration.$seats.map { _ in () }
                .merge(with: multichannelCalibration.$measurements.map { _ in () }).eraseToAnyPublisher(),
            permitStore: UserDefaultsMIMOTreatmentPermitStore())
        // E19 S12c-ui-b: the guided self-qualification steps (shown only with `e19.self-qualification`).
        self.mimoTreatment.selfQualificationFlow = MIMOTreatmentSelfQualificationFlow(
            controller: self.mimoTreatment, host: audioEngine, runner: mimoProbe, flags: FeatureFlags())
        let roomProjects =
            RoomCorrectionProjectController(profiles: profiles)
        self.roomCorrectionProjects = roomProjects
        let roomTreatmentAdvisor = RoomTreatmentAdvisorController(store: roomProjects.store)
        self.roomTreatmentAdvisor = roomTreatmentAdvisor
        let ambientCompensation = AmbientCompensationController(
            engine: audioEngine,
            profiles: profiles,
            microphone: calibration,
            projects: roomProjects
        )
        self.ambientCompensation = ambientCompensation
        ambientCompensation.unmaskingInputsEnabled = FeatureFlags().isEnabled(.conversationUnmasking)
        ambientCompensation.guidedBaselineEnabled = FeatureFlags().isEnabled(.everyday)
        let activeQuietZone = ActiveQuietZoneController(
            engine: audioEngine,
            profiles: profiles,
            ambient: ambientCompensation
        )
        UnifiedGraphFIRScheme.refresh()
        UnifiedGraphOutputProtection.refresh()
        ParallelRenderPolicy.refresh()
        IdleRenderPolicy.refresh()
        UnifiedGraphLiveHeadphoneTuning.refresh()
        activeQuietZone.subAwareAncEnabled = FeatureFlags().isEnabled(.subAwareAnc)
        if activeQuietZone.subAwareAncEnabled {
            roomProjects.ancBassStamp = { [weak activeQuietZone] in activeQuietZone?.ancBassPathState.fingerprint }
            roomProjects.outputGainStamp = { [weak activeQuietZone] in activeQuietZone?.currentOutputGainDB }
            multichannelCalibration.outputGainStamp = { [weak activeQuietZone] in activeQuietZone?.currentOutputGainDB }
        }
        self.activeQuietZone = activeQuietZone
        QuietZoneFlagWiring.attachControllers(
            to: activeQuietZone, engine: audioEngine, ambient: ambientCompensation, roomProjects: roomProjects,
            adaptiveTonalLive: adaptiveTonalLive, flags: FeatureFlags())
        self.adaptiveQuietZone = AdaptiveQuietZoneShadow(
            quietZone: activeQuietZone,
            ambient: ambientCompensation
        )
        let feedForwardSurvey = QuietZoneFeedForwardSurveyController(
            quietZone: activeQuietZone,
            calibration: calibration
        )
        self.feedForwardSurvey = feedForwardSurvey
        if FeatureFlags().isEnabled(.roomModel) {
            RoomModelLiveWiring.attach(
                projects: roomProjects, advisor: roomTreatmentAdvisor, ambient: ambientCompensation, profiles: profiles,
                engine: audioEngine, quietZone: activeQuietZone, survey: feedForwardSurvey, mimo: mimoTreatment)
        }
        // E4 S28: the design survey's coherence turns the noise survey's reference predictions on.
        activeQuietZone.noiseSurvey?.attach(to: feedForwardSurvey)
        let feedForwardShadow = QuietZoneFeedForwardShadow()
        // E4 S22b2: the drive is only ever requested while `e4.feedforward-live` is on.
        feedForwardShadow.driveSource = audioEngine
        // E4 S25: the engine refuses the weights unless that flag is on, and publishing never arms.
        feedForwardShadow.weightsSink = audioEngine
        feedForwardShadow.echoSink = audioEngine
        feedForwardShadow.referenceDriver = audioEngine
        feedForwardShadow.observe(feedForwardSurvey)
        self.feedForwardShadow = feedForwardShadow
        // E4 S25: user-initiated arming of the feed-forward live output (flag-gated, never persisted).
        if FeatureFlags().isEnabled(.feedForwardLive) {
            let arming = FeedForwardLiveArmingController(
                engine: audioEngine,
                shadowFacts: { [weak feedForwardShadow, weak audioEngine] in
                    guard let feedForwardShadow, let audioEngine else { return .none }
                    return FeedForwardLiveShadowFacts.read(shadow: feedForwardShadow, engine: audioEngine)
                })
            activeQuietZone.attachFeedForwardArming(arming)
            self.feedForwardArming = arming
        } else {
            self.feedForwardArming = nil
        }
        self.hardwareAcceptance = HardwareAcceptanceController()
        self.backup = NotchSixtyBackupService(
            profiles: profiles,
            roomStore: roomProjects.store,
            blindHistory: .shared,
            snapshotStore: .shared
        )
        self.snapshots = ConfigurationSnapshotService(engine: audioEngine, profiles: profiles, store: .shared)
        self.recovery = ProductRecoveryController(
            store: .forCurrentProcess()
        )
        self.headroomAssistant = HeadroomAssistantController(
            engine: audioEngine,
            profiles: profiles,
            abComparison: abComparison
        )
        self.reference = ProductionReferenceNavigator()
        let follow = OutputFollowWiring.make(
            engine: audioEngine, profiles: profiles, recovery: recovery, calibration: calibration,
            multichannel: multichannelCalibration, hardwareAcceptance: hardwareAcceptance, quietZone: activeQuietZone, feedForward: feedForwardArming,
            mimo: mimoTreatment)
        self.outputFollow = follow.coordinator
        outputFollowObservers = follow.observers
        installOverloadStepDown()
        installSourceRateProbe()
        ActiveAcousticsEventWiring.attach(quietZone: activeQuietZone, treatment: mimoTreatment, flags: FeatureFlags())
        installProcessingOffSilence()
        installSetupChangeRestart()
        observeAudioEngine()
        observeTermination()
        // The explicitly selected output is authoritative across launches,
        // including for systems without an associated output.
        selectedOutputObservation = ObservationSubscription(
            value: { audioEngine.routeConfiguration.selectedOutputUID },
            onChange: { uid in
                if let uid {
                    ProductProcessEnvironment.preferences.set(uid, forKey: Self.selectedOutputDefaultsKey)
                } else {
                    ProductProcessEnvironment.preferences.removeObject(forKey: Self.selectedOutputDefaultsKey)
                }
            }
        )
    }

    /// `processingOffSilenceDefaults`: E38 I6; nil (tests) builds no silence coordinator, a store gets the production wiring.
    /// `storageDirectory`: a test's own folder for the Playback Systems, rooms and everything a backup holds; nil, the app's.
    init(
        audioEngine: AudioIOEngine,
        recoveryStore: ProductRecoveryStore =
            ProductRecoveryStore(storageURL: nil),
        processingOffSilenceDefaults: UserDefaults? = nil,
        storageDirectory: URL? = nil,
        audioInputPath injectedInputPath: AudioInputPathModel? = nil
    ) {
        audioInputPath = injectedInputPath ?? AudioInputPathModel.production(
            openURL: { NSWorkspace.shared.open($0) },
            latencySource: LipSyncLatencySource.make(
                totals: { [weak audioEngine] in audioEngine?.lipSyncTotals() },
                offMain: { [weak audioEngine] in await audioEngine?.lipSyncTotalsOffMain() }))
        let audioUnitHost = AudioUnitHostController()
        audioUnitHost.rateAdaptEnabled = FeatureFlags().isEnabled(.rateAdapt)
        let profiles = ProductProfileController(
            engine: audioEngine,
            audioUnitHost: audioUnitHost,
            storageURL: storageDirectory?.appendingPathComponent("profiles-v1.json")
        )
        let calibration = RoomCorrectionCalibrationController(
            engine: audioEngine
        )
        self.audioEngine = audioEngine
        self.audioUnitHost = audioUnitHost
        self.profiles = profiles
        let abComparison = ContentABComparisonController(profiles: profiles)
        self.abComparison = abComparison
        self.calibration = calibration
        let multichannelCalibration = MultichannelCalibrationController(
            engine: audioEngine,
            profiles: profiles,
            microphone: calibration
        )
        self.multichannelCalibration = multichannelCalibration
        // E19 S12c: the treated repeat measurement's captures, from the cued sweep stimulus and the seat microphone.
        let mimoProbe = MIMOTreatmentProbeRunner(
            treatment: audioEngine.treatment, capturer: MIMOTreatmentProbeCapturer.production(engine: audioEngine, calibration: calibration), armProbe: { [audioEngine] in try await audioEngine.requestMIMOProbeArm() })
        self.mimoTreatmentProbe = mimoProbe
        self.mimoTreatment = MIMOTreatmentController(
            host: audioEngine, flags: FeatureFlags(),
            seats: { multichannelCalibration.seats },
            baseline: { multichannelCalibration.measurements },
            treated: { mimoProbe.treatedMeasurements },
            wayMeasurer: CalibrationTreatmentWayMeasurer(calibration: multichannelCalibration),
            calibrationChanges: multichannelCalibration.$seats.map { _ in () }
                .merge(with: multichannelCalibration.$measurements.map { _ in () }).eraseToAnyPublisher(),
            permitStore: UserDefaultsMIMOTreatmentPermitStore())
        // E19 S12c-ui-b: the guided self-qualification steps (shown only with `e19.self-qualification`).
        self.mimoTreatment.selfQualificationFlow = MIMOTreatmentSelfQualificationFlow(
            controller: self.mimoTreatment, host: audioEngine, runner: mimoProbe, flags: FeatureFlags())
        let roomProjects =
            RoomCorrectionProjectController(
                profiles: profiles,
                store: storageDirectory.map { .init(rootDirectory: $0.appendingPathComponent("Rooms")) } ?? .init())
        self.roomCorrectionProjects = roomProjects
        let roomTreatmentAdvisor = RoomTreatmentAdvisorController(store: roomProjects.store)
        self.roomTreatmentAdvisor = roomTreatmentAdvisor
        let ambientCompensation = AmbientCompensationController(
            engine: audioEngine,
            profiles: profiles,
            microphone: calibration,
            projects: roomProjects
        )
        self.ambientCompensation = ambientCompensation
        ambientCompensation.unmaskingInputsEnabled = FeatureFlags().isEnabled(.conversationUnmasking)
        ambientCompensation.guidedBaselineEnabled = FeatureFlags().isEnabled(.everyday)
        let activeQuietZone = ActiveQuietZoneController(
            engine: audioEngine,
            profiles: profiles,
            ambient: ambientCompensation
        )
        UnifiedGraphFIRScheme.refresh()
        UnifiedGraphOutputProtection.refresh()
        ParallelRenderPolicy.refresh()
        IdleRenderPolicy.refresh()
        UnifiedGraphLiveHeadphoneTuning.refresh()
        activeQuietZone.subAwareAncEnabled = FeatureFlags().isEnabled(.subAwareAnc)
        if activeQuietZone.subAwareAncEnabled {
            roomProjects.ancBassStamp = { [weak activeQuietZone] in activeQuietZone?.ancBassPathState.fingerprint }
            roomProjects.outputGainStamp = { [weak activeQuietZone] in activeQuietZone?.currentOutputGainDB }
            multichannelCalibration.outputGainStamp = { [weak activeQuietZone] in activeQuietZone?.currentOutputGainDB }
        }
        self.activeQuietZone = activeQuietZone
        // E4 S32: the same flag wiring as `init()`, so an injected engine gets the production configuration.
        let adaptiveTonalLive = QuietZoneFlagWiring.configureEngine(audioEngine, flags: FeatureFlags())
        QuietZoneFlagWiring.attachControllers(
            to: activeQuietZone, engine: audioEngine, ambient: ambientCompensation, roomProjects: roomProjects,
            adaptiveTonalLive: adaptiveTonalLive, flags: FeatureFlags())
        self.adaptiveQuietZone = AdaptiveQuietZoneShadow(
            quietZone: activeQuietZone,
            ambient: ambientCompensation
        )
        let feedForwardSurvey = QuietZoneFeedForwardSurveyController(
            quietZone: activeQuietZone,
            calibration: calibration
        )
        self.feedForwardSurvey = feedForwardSurvey
        if FeatureFlags().isEnabled(.roomModel) {
            RoomModelLiveWiring.attach(
                projects: roomProjects, advisor: roomTreatmentAdvisor, ambient: ambientCompensation, profiles: profiles,
                engine: audioEngine, quietZone: activeQuietZone, survey: feedForwardSurvey, mimo: mimoTreatment)
        }
        activeQuietZone.noiseSurvey?.attach(to: feedForwardSurvey)
        let feedForwardShadow = QuietZoneFeedForwardShadow()
        // E4 S22b2: the drive is only ever requested while `e4.feedforward-live` is on.
        feedForwardShadow.driveSource = audioEngine
        // E4 S25: the engine refuses the weights unless that flag is on, and publishing never arms.
        feedForwardShadow.weightsSink = audioEngine
        feedForwardShadow.echoSink = audioEngine
        feedForwardShadow.referenceDriver = audioEngine
        feedForwardShadow.observe(feedForwardSurvey)
        self.feedForwardShadow = feedForwardShadow
        // E4 S25: user-initiated arming of the feed-forward live output (flag-gated, never persisted).
        if FeatureFlags().isEnabled(.feedForwardLive) {
            let arming = FeedForwardLiveArmingController(
                engine: audioEngine,
                shadowFacts: { [weak feedForwardShadow, weak audioEngine] in
                    guard let feedForwardShadow, let audioEngine else { return .none }
                    return FeedForwardLiveShadowFacts.read(shadow: feedForwardShadow, engine: audioEngine)
                })
            activeQuietZone.attachFeedForwardArming(arming)
            self.feedForwardArming = arming
        } else {
            self.feedForwardArming = nil
        }
        self.hardwareAcceptance = HardwareAcceptanceController()
        let snapshotStore = storageDirectory.map {
            ConfigurationSnapshotStore(url: $0.appendingPathComponent("snapshots.json"))
        } ?? .shared
        self.backup = NotchSixtyBackupService(
            profiles: profiles,
            roomStore: roomProjects.store,
            labStore: storageDirectory.map { .init(rootDirectory: $0.appendingPathComponent("Lab")) } ?? .init(),
            binauralStore: storageDirectory.map { .init(rootURL: $0.appendingPathComponent("Binaural")) } ?? .init(),
            blindHistory: storageDirectory.map { .init(url: $0.appendingPathComponent("blind.json")) } ?? .shared,
            snapshotStore: snapshotStore
        )
        self.snapshots = ConfigurationSnapshotService(engine: audioEngine, profiles: profiles, store: snapshotStore)
        roomProjects.connectSnapshots(snapshotStore)
        roomProjects.settleStoredStrengths()
        self.recovery = ProductRecoveryController(
            store: recoveryStore
        )
        self.headroomAssistant = HeadroomAssistantController(
            engine: audioEngine,
            profiles: profiles,
            abComparison: abComparison
        )
        self.reference = ProductionReferenceNavigator()
        let follow = OutputFollowWiring.make(
            engine: audioEngine, profiles: profiles, recovery: recovery, calibration: calibration,
            multichannel: multichannelCalibration, hardwareAcceptance: hardwareAcceptance, quietZone: activeQuietZone, feedForward: feedForwardArming,
            mimo: mimoTreatment)
        self.outputFollow = follow.coordinator
        outputFollowObservers = follow.observers
        installOverloadStepDown()
        ActiveAcousticsEventWiring.attach(quietZone: activeQuietZone, treatment: mimoTreatment, flags: FeatureFlags())
        if let processingOffSilenceDefaults {
            installProcessingOffSilence(defaults: processingOffSilenceDefaults)
        }
        installSetupChangeRestart()
        observeAudioEngine()
    }

    var configuration: ProductConfiguration {
        ProductConfiguration(
            selectedOutputUID: audioEngine.routeConfiguration.selectedOutputUID,
            masterVolume: audioEngine.masterVolumeConfiguration,
            dsp: ProductDSPConfiguration(
                eq: audioEngine.eqConfiguration,
                stereoEQ: audioEngine.stereoEQConfiguration,
                playback: audioEngine.playbackControlConfiguration,
                gain: audioEngine.gainConfiguration,
                bassManagement: audioEngine.bassManagementConfiguration,
                dynamics: audioEngine.dynamicsConfiguration,
                roomCorrection: audioEngine.roomCorrectionConfiguration,
                speakerIR: audioEngine.speakerIRConfiguration
            )
        )
    }

    /// E15 S5: the source-rate probe (design note 14). Flag off or developer tools hidden builds nothing.
    private func installSourceRateProbe() {
        let shown = DeveloperToolsPolicy.isShown(
            stored: ProductProcessEnvironment.preferences.bool(forKey: PreferenceKeys.Application.showDeveloperTools),
            settingsPageEnabled: true, policy: FeatureFlags.buildPolicy, arguments: ProcessInfo.processInfo.arguments)
        guard let built = SourceRateProbeWiring.make(
            engine: audioEngine, flagEnabled: FeatureFlags().isEnabled(.followOutput), developerToolsShown: shown)
        else { return }
        sourceRateProbe = built.probe
        sourceRateProbeSubscription = built.subscription
    }

    /// E23 S7b: the step-down polls the live graph once a second; it only ever disarms a treatment, never arms one.
    private func installOverloadStepDown() {
        overloadStepDown = OverloadStepDownWiring.make(
            engine: audioEngine, flags: FeatureFlags(), recovery: recovery, calibration: calibration,
            multichannel: multichannelCalibration, hardwareAcceptance: hardwareAcceptance, quietZone: activeQuietZone,
            feedForward: feedForwardArming, mimo: mimoTreatment, programAnalyser: profiles.eqProgramAnalyser)
    }

    /// E39 S6d: a system switch that changed the crossover while playing stopped the engine; start it again through the
    /// normal start path, whose checks refuse a missing crossover. The engine shows a refusal's reason.
    private func installSetupChangeRestart() {
        audioEngine.transport.setupChangeRestart = { [weak self] in
            // E39 S6f (G70): a Stop pressed while this start prepares is final.
            let stops = self?.audioEngine.transport.userStops
            let gap = self?.audioEngine.recovery.crossoverGap.generation ?? 0
            let transport = self?.audioEngine.transport
            transport?.setupRestartsPending += 1  // G56
            Task { @MainActor [weak self] in
                defer { transport?.setupRestartsPending -= 1 }
                guard let self else { return }
                defer { audioEngine.endCrossoverGap(ifStill: gap) }  // a start has ended it; a refused one ends it here (G61)
                guard audioEngine.lifecycleState == .idle else { return }
                do { try await startProcessing(unlessStoppedSince: stops) } catch { profiles.reportRestartFailure(error) }
            }
        }
        audioEngine.transport.macOutputHold = MacOutputHold.production(  // E36 S10
            engine: audioEngine, driver: audioInputPath.coordinator,
            followsMacOS: { [weak self] in self?.outputFollow.isFollowing == true })
        audioEngine.transport.setupChangeStart = { [weak self] stops in
            try await self?.startProcessing(unlessStoppedSince: stops)
        }
        installSeparateDriverRules()
    }

    /// E36 S13: what the engine, the driver switch and the holding tap know about separate drivers (note 14).
    private func installSeparateDriverRules() {
        let aggregates = SeparateDriverAggregates()  // E36 S14 (G89)
        let uids: () -> Set<String> = { [weak self] in
            guard let self else { return [] }
            var found = audioEngine.separateDriverOutputUIDs.union(
                profiles.crossoverToGuard.map(ActiveSpeakerFailsafe.separateDriverUIDs) ?? [])
            // A stored old Bi-Amp or Tri-Amp the engine does not hold (Safe Launch, a failed load).
            if let state = profiles.selectedSystemProfile?.state, let legacy = state.legacyCrossover {
                found.formUnion(ActiveSpeakerFailsafe.separateDriverUIDs(
                    legacy: legacy, mode: state.bassManagement.physicalOutputMode))
            }
            return aggregates.adding(to: found, outputs: audioEngine.outputDevices)
        }
        audioEngine.transport.macOutputHold?.separateDriverUIDs = uids
        aggregates.changed = { [weak self] in
            guard let hold = self?.audioEngine.transport.macOutputHold else { return }
            hold.startGuardNow()
            Task { @MainActor in await hold.guardSeparateDrivers() }
        }
        audioInputPath.coordinator?.separateDrivers = SeparateDriverHooks(
            uids: uids,
            crossoverUIDs: { [weak self] in
                guard let self else { return [] }
                return audioEngine.crossoverFedDeviceUIDs
                    .union(profiles.crossoverToGuard.map(ActiveSpeakerFailsafe.crossoverDeviceUIDs) ?? [])
                    .union(profiles.selectedSystemProfile?.state.crossoverDeviceUIDs ?? [])
            },
            outputs: { [weak self] in self?.audioEngine.outputDevices ?? [] },
            holdMac: { [weak self] in
                guard let hold = self?.audioEngine.transport.macOutputHold else { return }
                hold.separateDriverUIDs = uids
                hold.startGuardNow()
                Task { @MainActor in await hold.guardSeparateDrivers() }
            })
        audioEngine.transport.driverInstalled = { [weak self] in self?.audioInputPath.status.isUsable == true }
    }

    /// E38 I6: the processing-off silence coordinator. With `e38.silence-when-off` off it is built but hooks nothing.
    private func installProcessingOffSilence(defaults: UserDefaults = ProductProcessEnvironment.preferences) {
        let coordinator = ProcessingOffSilenceCoordinator(
            flagEnabled: FeatureFlags().isEnabled(.silenceWhenOff), defaults: defaults)
        // A silent start stages the plug-in rack exactly as Start does, so Start later resumes with no rebuild.
        // A refused one takes a louder volume back as every start does (E30 G55); one that works leaves that to a later Start.
        coordinator.startSilent = { [weak self] in
            do { try await self?.startProcessing(silentWhileOff: true) } catch {
                self?.profiles.undoSystemVolumeAfterRefusedStart()
                throw error
            }
        }
        coordinator.attach(to: audioEngine)
        // E36 S8: the virtual driver path honours the same policy: silence, or forward the ring at the app's volume.
        coordinator.addPath(DriverProcessingOffPath { [weak self] gain in self?.audioEngine.setDriverForwardGain(gain) })
        audioInputPath.onPathActivity = { [weak coordinator] in coordinator?.inputPathDidChange() }
        processingOffSilence = coordinator
    }

    func prepareForUse() {
        audioInputPath.engineSwitcher?.attach(audioEngine)
        recovery.prepareForLaunch()
        loadMutesFromLastRun()  // E39 G98: before the first device is read
        audioEngine.prepareForUse()
        if !recovery.safeLaunchActive {
            profiles.restoreSelectedLayers()
        }
        roomCorrectionProjects.prepareForUse()
        roomTreatmentAdvisor.prepareForUse()
        calibration.prepareForUse()
        multichannelCalibration.prepareForUse()
        ambientCompensation.prepareForUse()
        activeQuietZone.prepareForUse()
        ambientCompensation.watchMicrophonePresence()
        hardwareAcceptance.prepareForUse()
        outputFollow.reconcile()
        if FeatureFlags().isEnabled(.virtualDriver) {
            audioInputPath.recoverAtLaunch()
            audioInputPath.startMonitoring()
        }
    }

    /// A mute that a crash left on during a setup change becomes this run's; after a crash it waits for Safe Launch (E39 G98).
    func loadMutesFromLastRun() {
        guard audioEngine.loadMutesFromLastRun(), recovery.safeLaunchActive else { return }
        audioEngine.recovery.mutesWaitForSafeLaunch = true
    }

    /// The main window's task, after `prepareForUse()`: Resume Processing, else the silent session. A mute the last run left
    /// behind stays on until one of them runs, or neither will (E39 G98).
    func startAtLaunch() async {
        await audioEngine.holdingMutesFromLastRun {
            await startOnRememberedInputPath { await resumeProcessingIfNeeded() }
        }
    }

    /// E36 G58: `resume`, then the silent session, on the remembered input path. Safe Launch keeps every start refused,
    /// so the driver waits for its answer.
    private func startOnRememberedInputPath(resume: () async -> Void) async {
        func startSilent() { if startsSilentAtLaunch { processingOffSilence?.startSilentIfOff() } }
        guard !recovery.safeLaunchActive else {
            audioInputPath.coordinator?.guardAfterSafeLaunch()  // E36 S13
            await resume()
            return startSilent()
        }
        await audioInputPath.applyingRememberedChoice(
            blocker: { driverRestoreBlocker }, sessionRunning: { audioEngine.transportActive },
            afterFallback: startSilent
        ) { tookDriver in
            // The silent session the path change asked for goes first, so it and Resume never prepare the rack at once.
            if tookDriver { await processingOffSilence?.silentStartTask?.value }
            await resume()
            startSilent()
            if tookDriver { await processingOffSilence?.silentStartTask?.value }
        }
        // E36 G67: a remembered output that is not the Mac's is only said, never moved.
        if startsSilentAtLaunch { audioEngine.transport.macOutputHold?.noteLaunch() }
    }

    /// Why no session could run on the selected output now; the driver is not made the Mac's output then.
    private var driverRestoreBlocker: String? {
        guard let output = audioEngine.selectedOutputDevice, audioEngine.absentGroupMemberUIDs().isEmpty else {
            return "The selected output is not connected."
        }
        return audioEngine.exclusiveHolder(of: output) == nil ? nil : "Another app is using the output on its own."
    }

    /// Safe Launch has its answer: a mute that waited for it comes off once the silent session runs, or now (E39 G98).
    func safeLaunchAnswered() {
        guard audioEngine.recovery.mutesWaitForSafeLaunch || audioInputPath.hasRememberedChoiceToApply else { return }
        audioEngine.recovery.mutesWaitForSafeLaunch = false
        Task { @MainActor in
            await audioEngine.holdingMutesFromLastRun { await startOnRememberedInputPath {} }
        }
    }

    func openNormallyFromSafeLaunch() throws {
        try normalizeRecoveryLifecycleToIdle()
        try profiles.applySelectedLayersNow()
        recovery.openNormally()
        safeLaunchAnswered()
    }

    func openWithPlugInsBypassedFromSafeLaunch() throws {
        try normalizeRecoveryLifecycleToIdle()
        try profiles.applySelectedLayersNow()
        recovery.openWithPlugInsBypassed()
        safeLaunchAnswered()
    }

    /// The Safe Launch buttons: an answer that would change the output of a Mac kept silent runs behind the holding tap
    /// (E36 G71); any other at once.
    @discardableResult
    func answerSafeLaunch(
        _ answer: SafeLaunchAnswer, finished: @escaping (Result<Void, Error>) -> Void
    ) -> Task<Void, Never>? {
        var state = profiles.selectedSystemProfile?.state
        if answer == .restoreLastKnownGood, let good = try? recovery.lastKnownGoodSnapshot() {
            state = good.systemProfiles.first { $0.id == good.selectedSystemProfileID }?.state
        }
        return SilentOutputChange.run(
            to: profiles.outputASwitchWouldSelect(state), engine: audioEngine, change: { [self] in
                switch answer {
                case .openNormally: try openNormallyFromSafeLaunch()
                case .bypassPlugIns: try openWithPlugInsBypassedFromSafeLaunch()
                case .restoreLastKnownGood: try restoreLastKnownGoodFromSafeLaunch()
                }
            }, finished: finished)
    }

    func restoreLastKnownGoodFromSafeLaunch() throws {
        try normalizeRecoveryLifecycleToIdle()
        let previous = profiles.makeBackupSnapshot()
        let lastKnownGood = try recovery.lastKnownGoodSnapshot()

        do {
            let report = try profiles.restoreBackupSnapshot(
                lastKnownGood,
                availableOutputUIDs:
                    Set(audioEngine.outputDevices.map(\.uid)),
                recomputeHardwareRequirements: true
            )
            guard report.hardwareMappingRequiredCount == 0 else {
                throw ProductRecoveryError
                    .lastKnownGoodRequiresHardwareMapping(
                        report.hardwareMappingRequiredCount
                    )
            }
            try profiles.applySelectedLayersNow()
            abComparison.clearAll()
            recovery.resolveAfterLastKnownGoodRestore()
            safeLaunchAnswered()
        } catch {
            _ = try? profiles.restoreBackupSnapshot(
                previous,
                availableOutputUIDs:
                    Set(audioEngine.outputDevices.map(\.uid)),
                recomputeHardwareRequirements: false
            )
            // applySelectedLayersNow() already rolls engine state back to its
            // pre-recovery state on failure. Keep Safe Launch neutral here;
            // the user can still explicitly choose Open Normally afterward.
            throw error
        }
    }

    func startProcessing() async throws { try await startProcessing(unlessStoppedSince: nil) }

    /// Every start goes through here, so a refused one takes back a louder volume a system switch restored (E30 S5).
    /// `unlessStoppedSince` (E39 S6f): a count of `userStops`; the start gives way to a Stop asked for after it was read.
    private func startProcessing(unlessStoppedSince stops: Int?) async throws {
        let asked = stops ?? audioEngine.transport.userStops
        do {
            try await startProcessing(silentWhileOff: false, unlessStoppedSince: stops)
        } catch {
            profiles.undoSystemVolumeAfterRefusedStart()
            throw error
        }
        if asked == audioEngine.transport.userStops { profiles.systemVolumeSwitchStarted() }
        await audioEngine.transport.macOutputHold?.processingStarted()  // E36 S10: a pick made while stopped
    }

    /// `silentWhileOff` (E38 I6 fix): start the session silent while processing stays off (the coordinator only). A
    /// plain Start while the silent session runs resumes it with a fade and no rebuild.
    func startProcessing(silentWhileOff: Bool, unlessStoppedSince stops: Int? = nil) async throws {
        func userStopped() -> Bool { stops.map { $0 != audioEngine.transport.userStops } ?? false }
        if userStopped() { return }
        guard !recovery.safeLaunchActive else {
            throw ProductRecoveryError.safeLaunchDecisionRequired
        }
        // E38 G32: a task that takes the device while this start awaits bumps this; the start then installs nothing.
        let takeGeneration = audioEngine.transport.processingOffTakeGeneration
        // E39 G14: an output group's member rates are set off the main actor first; a Stop meanwhile ends this start.
        guard await audioEngine.prepareOutputGroupRatesForNextStartOffMain() else { return }
        // E38 S24 (G90): the live EQ's FIR at the output's rate is designed off the main actor first, so every check below
        // reads the state after the await and the start then hits the cache.
        await audioEngine.prepareEQFIRForNextStartOffMain()
        if userStopped() { return }
        if audioEngine.processingOffHoldBuilt {
            guard !silentWhileOff else { return }
            try audioEngine.start()
            return
        }
        if silentWhileOff, audioEngine.lifecycleState != .idle { return }
        if audioEngine.lifecycleState == .failed {
            audioEngine.stopFailedBeforeStart()  // not the user's Stop, so it is not counted as one
        }
        let format: AudioUnitRackProcessingFormat
        do {
            format =
                try audioEngine.audioUnitRackProcessingFormatForNextStart()
        } catch {
            recordAudioStartFailure(error)
            throw error
        }

        if recovery.plugInsBypassedForThisLaunch {
            do {
                if try resumedOrStartedSilently(silentWhileOff) { return }
                try audioEngine.stageAudioUnitRackForNextStart(nil)
                guard try startForUser(silentWhileOff, takeGeneration: takeGeneration) else { return }
                recovery.recordSuccessfulStart(
                    profiles: profiles.makeBackupSnapshot(),
                    plugInChainHealthy: false
                )
                return
            } catch {
                recordAudioStartFailure(error)
                throw error
            }
        }

        await audioUnitHost.prepareActiveSlotsForLive(format: format)
        if userStopped() { return }

        let liveRack: AudioUnitLiveRackRuntime?
        do {
            liveRack =
                try await audioUnitHost.makeLiveRackRuntime(
                    format: format
                )
        } catch {
            recovery.recordStartFailure(
                .plugInStart,
                description: error.localizedDescription
            )
            throw error
        }

        do {
            if userStopped() { return }
            if try resumedOrStartedSilently(silentWhileOff) { return }
            // A take cancels the coordinator's start task, so this also covers a take before the generation was read.
            if silentWhileOff, Task.isCancelled || takeGeneration != audioEngine.transport.processingOffTakeGeneration { return }
            try audioEngine.stageAudioUnitRackForNextStart(liveRack)
            guard try startForUser(silentWhileOff, takeGeneration: takeGeneration) else { return }
            recovery.recordSuccessfulStart(
                profiles: profiles.makeBackupSnapshot(),
                plugInChainHealthy:
                    !audioUnitHost.activeRackHasQuarantinedComponent
            )
        } catch {
            // AudioIOEngine owns any staged live rack until the failed state is
            // explicitly stopped. Do not tear it out from under a transport
            // teardown that may still be completing.
            recordAudioStartFailure(error)
            throw error
        }
    }

    /// E39 S6d: a refusal that protects a crossover is not a failed start; counting it would put Safe Launch's question in
    /// front of the reason the user has to act on.
    private func recordAudioStartFailure(_ error: any Error) {
        guard !(error is any CrossoverStartRefusal) else { return }
        recovery.recordStartFailure(.audioStart, description: error.localizedDescription)
    }

    /// E38 I6 fix: starts the engine, silent while processing is off. False when a silent start did not start a session
    /// (not allowed any more, or the engine is busy), so no successful start is recorded.
    private func startForUser(_ silentWhileOff: Bool, takeGeneration: Int) throws -> Bool {
        if silentWhileOff {
            if Task.isCancelled { return false }
            return try audioEngine.startSilentWhileOff(ifTakeGeneration: takeGeneration)
        }
        try audioEngine.start()
        return true
    }

    /// E38 I6 fix: after the rack awaits, another start may have won. A silent session that came up meanwhile is resumed
    /// by a plain Start; any other non-idle engine is left alone. True when there is nothing more to do.
    private func resumedOrStartedSilently(_ silentWhileOff: Bool) throws -> Bool {
        if audioEngine.processingOffHoldBuilt {
            if !silentWhileOff { try audioEngine.start() }
            return true
        }
        return audioEngine.transportActive
    }

    /// Re-instantiates the plug-in rack after a nominal-rate change or output
    /// recovery brought the transport back dry because the previous rack was
    /// bound to another format.
    func rebuildAudioUnitRackAfterFormatChange() async {
        guard audioEngine.transportRunning,  // E38 I6 fix: also while the session runs silent
              !recovery.plugInsBypassedForThisLaunch else { return }
        do {
            let format =
                try audioEngine.audioUnitRackProcessingFormatForMutation()
            await audioUnitHost.prepareActiveSlotsForLive(format: format)
            guard let runtime =
                    try await audioUnitHost.makeLiveRackRuntime(format: format),
                  audioEngine.transportRunning else { return }
            try audioEngine.restoreAudioUnitRackAfterFormatChange(runtime)
        } catch {
            recovery.recordStartFailure(
                .plugInStart,
                description: error.localizedDescription
            )
        }
    }

    func mutateAudioUnitRack(
        _ mutation: AudioUnitRackMutation,
        crossfadeFrames: Int =
            AudioUnitLiveRackSwitchboard.defaultCrossfadeFrames
    ) async throws -> AudioUnitRackMutationActivation {
        let format =
            try audioEngine.audioUnitRackProcessingFormatForMutation()
        let candidate =
            try await audioUnitHost.makeMutationCandidate(
                applying: mutation,
                format: format
            )

        // Activation is the commit barrier. Host/preset-visible state remains
        // unchanged until the live exchange or controlled restart succeeds.
        let activation =
            try await audioEngine.activateAudioUnitRackMutation(
                candidate,
                crossfadeFrames: crossfadeFrames
            )
        try audioUnitHost.commitMutationCandidate(candidate)
        return activation
    }

    /// `keeping`: E33 S18 (G38), the EQ slot to keep when slot B differs from A; without it that case throws
    /// `EQSlotChoiceError.choiceRequired` and nothing changes.
    func selectContentPreset(_ id: UUID, keeping slot: EQComparisonSlot? = nil) async throws {
        guard let preset = profiles.contentPresets.first(where: {
            $0.id == id
        }) else {
            return
        }
        try profiles.resolveEQSlotsBeforePresetSwitch(keeping: slot)
        // E38 S24 (G90): the preset's EQ FIR is designed off the main actor before anything is applied. Only an EQ request
        // made during that design (another preset, an edit) supersedes it; after it, the preset applies as before.
        let eqRequest = audioEngine.beginEQOffMainRequest(editBase: nil)
        try await audioEngine.prepareEQFIRForApplyOffMain(rendering: preset.state.stereoEQ)
        let eqRequestCurrent = audioEngine.isCurrentEQOffMainRequest(eqRequest)
        audioEngine.endEQOffMainRequest(eqRequest)
        guard eqRequestCurrent else { return }

        let previous = profiles.captureContentState()
        let targetRack = preset.state.audioUnitRack
        let rackChanged = targetRack != audioUnitHost.rackConfiguration

        var candidate: AudioUnitRackMutationCandidate?
        if rackChanged {
            let format =
                try audioEngine.audioUnitRackProcessingFormatForMutation()
            candidate =
                try await audioUnitHost.makeMutationCandidate(
                    applying: .replaceConfiguration(targetRack),
                    format: format
                )
        }

        do {
            try profiles.applyContentStateWithoutAudioUnitRack(
                preset.state
            )

            if let candidate {
                _ = try await audioEngine.activateAudioUnitRackMutation(
                    candidate,
                    crossfadeFrames:
                        AudioUnitLiveRackSwitchboard.defaultCrossfadeFrames
                )
                try audioUnitHost.commitMutationCandidate(candidate)
            }

            profiles.commitContentPresetSelection(id)
        } catch {
            try? profiles.applyContentStateWithoutAudioUnitRack(previous)
            throw error
        }
    }

    /// Idempotent: the menu-bar Quit calls this before `terminate`, which then
    /// posts willTerminate and calls it again.
    func shutdownForTermination() {
        guard !didShutdownForTermination else { return }
        didShutdownForTermination = true
        activeQuietZone.stop()
        overloadStepDown?.stop()
        ambientCompensation.stopMonitoring()
        multichannelCalibration.cancelMeasurement()
        calibration.cancelMeasurement()
        resume.noteProcessingRan(target: self)
        resume.recordCleanQuit(target: self)
        // E38 I6: after the Quit record (which reads processing off while held), forget the processing-off hold so the
        // engine's normal teardown removes the session's tap.
        processingOffSilence?.shutdownForTermination()
        audioEngine.shutdownForTermination()
        audioInputPath.coordinator?.shutdownForTermination()
        audioEngine.transport.macOutputHold?.shutdown()  // E36 S10: after the sessions are gone
        audioInputPath.stopMonitoring()
        recovery.markCleanTermination()
    }

    private func normalizeRecoveryLifecycleToIdle() throws {
        if audioEngine.lifecycleState == .failed {
            audioEngine.stop()
        }
        guard audioEngine.lifecycleState == .idle else {
            throw ProductRecoveryError.recoveryRequiresIdle
        }
    }

    func diagnosticsReport(
        version: String,
        build: String
    ) -> String {
        let output = audioEngine.selectedOutputDevice
        let kernel =
            audioEngine.diagnosticsSnapshot().renderKernelDiagnostics

        let outputName = output?.name ?? "None selected"
        let outputUID = output?.uid ?? "None"
        let outputRate = output.map {
            String(
                format: "%.1f kHz",
                $0.nominalSampleRate / 1_000.0
            )
        } ?? "Unavailable"
        let latency: String
        if let kernel, kernel.sampleRate > 0 {
            latency = String(
                format: "%u frames / %.3f ms",
                kernel.latencyFrames,
                Double(kernel.latencyFrames)
                    / kernel.sampleRate * 1_000.0
            )
        } else {
            latency = "Unavailable"
        }

        return ([
            "Notch Sixty Diagnostics",
            "Version: \(version) (\(build))",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Architecture: Apple Silicon",
            "Lifecycle: \(audioEngine.lifecycleState.rawValue)",
            "Output: \(outputName)",
            "Output UID: \(outputUID)",
            "Output Rate: \(outputRate)",
            "Content Preset: \(profiles.selectedContentPresetName)",
            "Playback System: \(profiles.selectedSystemProfileName)",
            "Global Bypass: \(audioEngine.playbackControlConfiguration.globalBypassed ? "On" : "Off")",
            "EQ Phase: \(audioEngine.stereoEQConfiguration.phaseMode.displayName)",
            "EQ Bands Enabled: \(audioEngine.stereoEQConfiguration.enabledBandCount)",
            "Bass Management: \(audioEngine.bassManagementConfiguration.enabled ? "On" : "Off")",
            "Room Correction: \(audioEngine.roomCorrectionConfiguration.enabled ? "On" : "Off")",
            "DSP Latency: \(latency)",
            "Quarantined Plug-ins: \(audioUnitHost.quarantinedComponentCount)",
        ] + recovery.diagnosticsLines() + (sourceRateProbe?.diagnosticsLines() ?? []) + activeQuietZone.flightRecorder.diagnosticsLines()
            + (overloadStepDown?.diagnosticsLines() ?? [])
            + measurementReport(version: version, build: build).diagnosticsLines)
            .joined(separator: "\n")
    }

    /// E4 S31: the reviewer measurement report (S16 readout, S28 predictions, S17 log). Predictions come from
    /// the noise survey when `e4.noise-survey` is on and enough ambient snapshots have been seen.
    func measurementReport(version: String, build: String) -> ANCMeasurementReport {
        ANCMeasurementReport(
            version: version,
            build: build,
            verifiedReadout: activeQuietZone.verifiedReadout,
            survey: activeQuietZone.noiseSurvey?.report,
            recorder: activeQuietZone.flightRecorder
        )
    }

    private func observeAudioEngine() {
        // E38 S7 (G20): the Room Correction page's timing kinds design against the selected output's lane layout.
        let pageProfiles = profiles
        let pageEngine = audioEngine
        roomCorrectionProjects.laneEnvironment = {
            RoomCorrectionPageLaneEnvironment.current(profiles: pageProfiles, engine: pageEngine)
        }
        roomCorrectionProjects.measurementContextProvider = {
            MeasurementContext(stamp: pageProfiles.currentCalibrationStamp())
        }
        roomCorrectionProjects.connectSeatPresetLookups()
        audioEngine.roomCorrectionFilterAdapter = { [weak self] filter, sampleRate in
            self?.roomCorrectionProjects.rateAdaptedDeploymentFilter(
                matching: filter,
                sampleRate: sampleRate
            )
        }
        audioEngine.onAudioUnitRackRequiresRebuild = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.rebuildAudioUnitRackAfterFormatChange()
            }
        }
        // E20 S9: the engine is `@Observable`; views read its properties directly, so no relay.
        calibrationObservation = calibration.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        multichannelCalibrationObservation = multichannelCalibration.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        ambientCompensationObservation = ambientCompensation.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        activeQuietZoneObservation = activeQuietZone.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        audioUnitHostObservation = audioUnitHost.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        recoveryObservation = recovery.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    private func observeTermination() {
        terminationObservation = NotificationCenter.default.mainActorSink(for: NSApplication.willTerminateNotification) {
            [weak self] in self?.shutdownForTermination()
        }
    }
}
