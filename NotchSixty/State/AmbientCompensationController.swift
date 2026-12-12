import Combine
import CoreAudio
import Foundation

protocol AmbientMonitorTransporting: AnyObject {
    var sampleRate: Double { get }
    func start() throws
    func stop()
    func readAvailableFrames(maximumFrames: Int) throws -> [Float]
    /// E4 S18b: as `readAvailableFrames`, also giving the host-time anchor of the first frame.
    func readAvailableFramesWithAnchor(
        maximumFrames: Int
    ) throws -> (samples: [Float], anchor: AmbientMonitorTransport.ReadAnchor?)
    func discardBufferedFrames()
}

extension AmbientMonitorTransporting {
    /// Transports without host-time anchors (test doubles) read unanchored.
    func readAvailableFramesWithAnchor(
        maximumFrames: Int
    ) throws -> (samples: [Float], anchor: AmbientMonitorTransport.ReadAnchor?) {
        (try readAvailableFrames(maximumFrames: maximumFrames), nil)
    }
}

extension AmbientMonitorTransport: AmbientMonitorTransporting {}

typealias AmbientMonitorTransportFactory = (
    AudioInputDevice,
    Int
) throws -> any AmbientMonitorTransporting

enum AmbientCompensationMonitorStatus: String, Equatable, Sendable {
    case stopped
    case observing
    case compensating
    case held
    case failed

    var displayName: String {
        switch self {
        case .stopped: return "Stopped"
        case .observing: return "Observing"
        case .compensating: return "Compensating"
        case .held: return "Hold"
        case .failed: return "Fault"
        }
    }
}

enum AmbientCompensationControllerError:
    Error, Equatable, LocalizedError
{
    case playbackSystemRequired
    case microphonePermissionRequired
    case microphoneRequired
    case roomModelRequired
    case roomModelMicrophoneMismatch
    case roomModelSampleRateMismatch(
        measurement: Double,
        monitor: Double
    )
    case playbackReferenceSampleRateMismatch(
        playback: Double,
        monitor: Double
    )
    case insufficientBaselineEvidence

    var errorDescription: String? {
        switch self {
        case .playbackSystemRequired:
            return "Select a Playback System before configuring Ambient Compensation."
        case .microphonePermissionRequired:
            return "Microphone access is required for Ambient Compensation."
        case .microphoneRequired:
            return "Select an ambient/measurement microphone before starting Ambient Compensation."
        case .roomModelRequired:
            return "Choose a retained Room Correction position to model the loudspeakers at the ambient microphone."
        case .roomModelMicrophoneMismatch:
            return "The selected ambient microphone or input channel does not match the microphone used by this Room Correction project."
        case .roomModelSampleRateMismatch(let measurement, let monitor):
            return "The selected room model was measured at \(measurement) Hz but the ambient microphone is running at \(monitor) Hz."
        case .playbackReferenceSampleRateMismatch(let playback, let monitor):
            return "The playback reference is \(playback) Hz but the ambient microphone is \(monitor) Hz; automatic compensation is held."
        case .insufficientBaselineEvidence:
            return "A quiet baseline can be captured only from microphone-only observation or a high-confidence separated ambient estimate."
        }
    }
}

@MainActor
final class AmbientCompensationController: ObservableObject {
    static let pollIntervalNanoseconds: UInt64 = 250_000_000
    static let maximumHistoryFrames = 131_072
    static let preferredAnalysisFrames = 32_768
    /// E4 S30c (G4): the analysis window must span a whole poll or the speech history sees a gap each time (and the
    /// microphone ring drops frames). At 48 kHz a poll is 12,000 frames; at 384 kHz it is 96,000. The window is 1.2
    /// polls, never less than the preferred 32,768 frames, and the read limit is two polls, capped at `maximumHistoryFrames` (at 384 kHz that is about 1.4 polls, still more than one).
    static func analysisFrames(sampleRate: Double) -> Int {
        guard sampleRate.isFinite, sampleRate > 0 else { return preferredAnalysisFrames }
        let poll = sampleRate * Double(pollIntervalNanoseconds) / 1_000_000_000
        return min(max(preferredAnalysisFrames, Int((poll * 1.2).rounded(.up))), maximumHistoryFrames)
    }
    static func readLimitFrames(sampleRate: Double) -> Int {
        guard sampleRate.isFinite, sampleRate > 0 else { return preferredAnalysisFrames }
        let poll = sampleRate * Double(pollIntervalNanoseconds) / 1_000_000_000
        return min(max(preferredAnalysisFrames, Int((poll * 2).rounded(.up))), maximumHistoryFrames)
    }
    static let minimumAnalysisFrames = 4_096
    static let maximumImpulseTaps = 8_192

    let engine: AudioIOEngine
    let profiles: ProductProfileController
    let microphone: RoomCorrectionCalibrationController
    let projects: RoomCorrectionProjectController

    private let transportFactory: AmbientMonitorTransportFactory
    private let planner = AmbientCompensationPlanner()
    private let conversationPlanner =
        ConversationPreservationPlanner()
    private var envelope = AmbientCompensationEnvelope()
    private var monitor: (any AmbientMonitorTransporting)?
    private var pollTask: Task<Void, Never>?
    private var microphoneHistory: [Float] = []
    /// Monotonic count of frames pulled from this uninterrupted monitor session.
    /// A monitor reset changes epoch; never phase-compare across epochs.
    private var spatialMicrophoneFrameEnd: UInt64 = 0
    private var spatialMicrophoneEpoch: UUID = UUID()
    private var spatialLatestWindowEndFrame: UInt64 = 0
    private var playbackLeftHistory: [Float] = []
    private var playbackRightHistory: [Float] = []
    private var quietZoneLeftHistory: [Float] = []
    private var quietZoneRightHistory: [Float] = []
    private var latestQuietZoneRawLeft: [Float] = []
    private var latestQuietZoneRawRight: [Float] = []
    private var activeSystemID: UUID?
    private var quietZoneObservationDemand = false
    /// E4 S30b (`e4.conversation-unmasking`, set by the app shell; off by default). On: each poll feeds the
    /// 4 s speech-envelope history, passes its confidence to the Conversation Focus planner (which then skips
    /// the non-stationary hold for speech), and plans per-band cuts into `latestUnmasking`. Nothing is sent to
    /// the engine until S30c.
    var unmaskingInputsEnabled = false
    /// E29 S7 (`e29.room-model`): the seat chosen on the seat map, for the music estimate. Nil keeps today's prediction.
    var seatMusicFeed: SeatMusicFeed?
    private var speechHistory = SpeechEnvelopeHistory()
    /// The quiet-room spectrum captured with the quiet baseline. Held in memory only (the persisted baseline is
    /// a single level); until S30c persists it, the planner falls back when it is missing.
    private var quietBaselineSpectrum: [AmbientSpectrumBand]?
    /// E30 S1 (`e30.everyday`, set by the app shell; off by default). On: the quiet baseline is captured by the guided
    /// check and stored with its band spectrum and microphone, the stored spectrum feeds the planners after a relaunch,
    /// and a baseline from another microphone is not used (the page asks for a new one). Off: today's one-click capture.
    var guidedBaselineEnabled = false
    /// E30 S1: the guided check's progress and result, for the Playback Adaptation page.
    @Published private(set) var baselineCapture: QuietBaselineCaptureState = .idle
    private var baselineCollector: QuietBaselineCollector?
    private var baselineStopPending = false
    /// E30 S1: consecutive polls with the app running and no playback reference frames. Such windows are skipped (the
    /// first poll after monitoring starts often has none); too many in a row end the check.
    private var baselineUnconfirmedWindows = 0
    static let maximumUnconfirmedBaselineWindows = 8
    /// Positive dB cut per SII band that is currently in the playback reference. Nothing applies cuts until
    /// S30c, which sets this from the cuts it sends.
    private(set) var unmaskingAppliedCutsDB = [Double](
        repeating: 0, count: SpeechIntelligibilityBands.centersHz.count
    )
    /// E4 S30c: rate-limits the planned cuts and releases them (see `ConversationUnmaskingGovernor`).
    private var unmaskingGovernor = ConversationUnmaskingGovernor()
    /// True while the target carries the cut trailer, so a poll with nothing to cut does not flip the graph topology.
    private var unmaskingTrailerSent = false
    private(set) var latestUnmasking: ConversationUnmaskingEvaluation?
    /// E4 S30c: the Conversation Focus card, refreshed each poll; nil with the flag off or outside Conversation Focus.
    @Published private(set) var unmaskingCard: ConversationUnmaskingCardModel?
    /// E4 S6: receives every block of error-microphone frames this controller
    /// reads (frames, sample rate, monitor epoch, and whether frames were
    /// skipped since the previous block). The adaptive Quiet Zone shadow uses
    /// it; it must not retain or modify anything here.
    var microphoneFramesObserver: (([Float], Double, UUID, Bool) -> Void)?
    /// E4 S18b: as `microphoneFramesObserver`, with the host time (mach ticks) of the first frame
    /// (nil when no anchor covers it). While set, reads use the anchored path; unset (the default,
    /// flag off) reads exactly as before.
    var anchoredMicrophoneFramesObserver: (([Float], Double, UUID, Bool, UInt64?) -> Void)?
    /// Set when a poll returns without reading, so the next block is marked
    /// as following a gap.
    private var microphoneFramesSkipped = false
    /// E4 S12: the latest raw-signal fault seen in the error microphone's frames, cleared by
    /// the next clean block. Read by the live-treatment arm switch.
    private(set) var microphoneSignalFault: MicrophoneSignalFault?

    /// Stable UID of the selected measurement microphone, for the arm switch.
    var selectedInputDeviceUID: String? { microphone.selectedInputDevice?.uid }

    @Published private(set) var configuration =
        AmbientCompensationConfiguration()
    @Published private(set) var monitorStatus:
        AmbientCompensationMonitorStatus = .stopped
    @Published private(set) var latestAnalysis:
        AmbientAnalysisSnapshot?
    /// Shared control observation for PR90. Kept out of @Published because the
    /// residual sample window is control data, not UI state.
    private(set) var latestDetailedAnalysis:
        AmbientAnalysisDetailedResult?
    private(set) var analysisRevision: UInt64 = 0

    struct PhaseReferencedMicWindow: Sendable {
        var epoch: UUID
        var revision: UInt64
        var firstSampleIndex: UInt64
        var sampleRate: Double
        var samples: [Float]
        var stationarity: Double
        var toneCandidates: [AmbientTonalComponent]
    }

    /// Only live microphone-only observation. Playing audio through the
    /// speakers while moving the mic invalidates the shared-phase survey.
    func phaseReferencedMicWindow() -> PhaseReferencedMicWindow? {
        guard engine.lifecycleState != .running,
              let detailed = latestDetailedAnalysis,
              detailed.snapshot.separationMode == .microphoneOnly,
              detailed.snapshot.stationarityScore >= 0.85,
              spatialLatestWindowEndFrame
                >= UInt64(detailed.separatedResidualSamples.count)
        else { return nil }
        return PhaseReferencedMicWindow(
            epoch: spatialMicrophoneEpoch,
            revision: analysisRevision,
            firstSampleIndex: spatialLatestWindowEndFrame
                - UInt64(detailed.separatedResidualSamples.count),
            sampleRate: detailed.snapshot.sampleRate,
            samples: detailed.separatedResidualSamples,
            stationarity: detailed.snapshot.stationarityScore,
            toneCandidates: detailed.snapshot.tonalComponents
        )
    }
    /// E12 S20: hold-to-compare. While true the plan is unity, so the existing smoothing envelope fades the
    /// adaptation out and back. Never persisted; cleared when adaptation stops.
    @Published private(set) var compareHeld = false

    func setCompareHeld(_ held: Bool) {
        compareHeld = held && playbackAdaptationActive
    }

    @Published private(set) var appliedTarget =
        AmbientCompensationTarget.unity
    @Published private(set) var lastErrorDescription: String?

    init(
        engine: AudioIOEngine,
        profiles: ProductProfileController,
        microphone: RoomCorrectionCalibrationController,
        projects: RoomCorrectionProjectController,
        transportFactory: @escaping AmbientMonitorTransportFactory = {
            input, channel in
            try AmbientMonitorTransport(
                input: input,
                inputChannelIndex: channel
            )
        }
    ) {
        self.engine = engine
        self.profiles = profiles
        self.microphone = microphone
        self.projects = projects
        self.transportFactory = transportFactory
        // E4 S30d (G14): a transport teardown (rebuild, rate change, device change) drops the graph that held the
        // unmasking cuts, so the governor, the applied-cuts record and the speech history restart with the new session.
        // The observer holds self weakly.
        _ = engine.addTransportTeardownObserver { [weak self] _ in
            self?.resetAnalysisHistory()
        }
    }

    /// E4 S30d: whether the live graph can realise unmasking cuts. The engine's answer unless a test injects one.
    var unmaskingRuntimeAvailableProvider: (() -> Bool)?
    private var unmaskingRuntimeAvailable: Bool {
        unmaskingRuntimeAvailableProvider?() ?? engine.ambientUnmaskingRuntimeAvailable
    }

    /// Test seams (E4 S30d, G13): the planner result of the latest poll, and the configuration, without a monitor.
    func setUnmaskingEvaluationForTesting(_ evaluation: ConversationUnmaskingEvaluation?) {
        latestUnmasking = evaluation
    }
    func installConfigurationForTesting(_ configuration: AmbientCompensationConfiguration) {
        self.configuration = configuration
    }

    var availableModelPositions: [RoomCorrectionMeasurementPosition] {
        guard roomProjectMatchesSelectedMicrophone else { return [] }
        return projects.positions.filter {
            !$0.left.impulseResponse.isEmpty
                && !$0.right.impulseResponse.isEmpty
        }
    }

    var roomProjectMatchesSelectedMicrophone: Bool {
        guard let selected = microphone.selectedInputDevice,
              let projectMic = projects.project?.microphone else {
            return false
        }
        return projectMic.stableID == selected.uid
            && projectMic.inputChannelIndex
                == microphone.selectedInputChannelIndex
            && projectMic.calibration
                == microphone.microphoneCalibration
    }

    var selectedModelPosition: RoomCorrectionMeasurementPosition? {
        guard let id = configuration.playbackModelPositionID else {
            return nil
        }
        return availableModelPositions.first { $0.id == id }
    }

    var currentAmbientDisplayDB: Double? {
        latestAnalysis?.ambientLevelDBSPL
            ?? latestAnalysis?.ambientLevelDBFS
    }

    var currentAmbientDisplayUsesSPL: Bool {
        latestAnalysis?.ambientLevelDBSPL != nil
    }

    var playbackAdaptationMode:
        ActiveAcousticsPlaybackAdaptationMode {
        configuration.effectivePlaybackAdaptationMode
    }

    var playbackAdaptationActive: Bool {
        playbackAdaptationMode != .off
    }

    func prepareForUse() {
        do {
            try synchronizeSelectedPlaybackSystem()
            if (playbackAdaptationActive
                    || quietZoneObservationDemand),
               microphone.permissionStatus == .authorized,
               microphone.selectedInputDevice != nil {
                try startMonitoring()
            } else {
                try engine.clearAmbientCompensationRuntimeTarget()
                monitorStatus = .stopped
            }
            lastErrorDescription = nil
        } catch {
            fail(error)
        }
    }

    /// Legacy PR89 compatibility. New UI should select an explicit playback
    /// adaptation mode instead of toggling Ambient Compensation directly.
    func setEnabled(_ enabled: Bool) throws {
        try setPlaybackAdaptationMode(
            enabled ? .musicFocus : .off
        )
    }

    func setPlaybackAdaptationMode(
        _ mode: ActiveAcousticsPlaybackAdaptationMode
    ) throws {
        guard mode != playbackAdaptationMode else { return }

        var updated = configuration
        updated.playbackAdaptationMode = mode
        // Keep the legacy bit coherent for older exported/system-profile
        // readers while the optional mode is the authoritative PR91 value.
        updated.enabled = mode != .off
        try persist(updated)

        envelope.reset()
        appliedTarget = .unity
        try? engine.clearAmbientCompensationRuntimeTarget()
        resetAnalysisHistory()

        if mode != .off {
            try startMonitoring()
        } else if quietZoneObservationDemand || baselineCollector != nil {
            try startMonitoring()
        } else {
            stopMonitoring()
        }
    }

    func setQuietZoneObservationDemand(
        _ enabled: Bool
    ) throws {
        quietZoneObservationDemand = enabled
        if enabled {
            try startMonitoring()
        } else if !playbackAdaptationActive, baselineCollector == nil {
            stopMonitoring()
        }
    }

    func setStrength(_ strength: Double) throws {
        var updated = configuration
        updated.strength = strength
        try persist(updated)
    }

    func setLevelCompensationEnabled(_ enabled: Bool) throws {
        var updated = configuration
        updated.levelCompensationEnabled = enabled
        try persist(updated)
    }

    func setMaximumLevelCompensationDB(_ value: Double) throws {
        var updated = configuration
        updated.maximumLevelCompensationDB = value
        try persist(updated)
    }

    func setTiming(
        attackSeconds: Double,
        releaseSeconds: Double
    ) throws {
        var updated = configuration
        updated.attackSeconds = attackSeconds
        updated.releaseSeconds = releaseSeconds
        try persist(updated)
    }

    func setMinimumSeparationConfidence(_ value: Double) throws {
        var updated = configuration
        updated.minimumSeparationConfidence = value
        try persist(updated)
    }

    func setPlaybackModelPosition(_ id: UUID?) throws {
        var updated = configuration
        updated.playbackModelPositionID = id
        try persist(updated)
        resetAnalysisHistory()
    }

    func setOptionalSPLReference(_ value: Double?) throws {
        var updated = configuration
        updated.optionalDBSPLAt0DBFS = value
        try persist(updated)
    }

    func captureQuietBaseline() throws {
        guard let analysis = latestAnalysis else {
            throw AmbientCompensationControllerError
                .insufficientBaselineEvidence
        }
        let trusted: Bool
        switch analysis.separationMode {
        case .microphoneOnly:
            trusted = engine.lifecycleState != .running
        case .modeledPlaybackSubtraction:
            trusted = analysis.separationConfidence
                >= configuration.minimumSeparationConfidence
        case .playbackModelUnavailable:
            trusted = false
        }
        guard trusted,
              analysis.character != .nonstationary else {
            throw AmbientCompensationControllerError
                .insufficientBaselineEvidence
        }

        var updated = configuration
        updated.baselineAmbientLevelDBFS =
            analysis.ambientLevelDBFS
        try persist(updated)
        quietBaselineSpectrum = analysis.spectrum
    }

    func clearQuietBaseline() throws {
        var updated = configuration
        updated.baselineAmbientLevelDBFS = nil
        updated.quietBaseline = nil
        try persist(updated)
        quietBaselineSpectrum = nil
        baselineCapture = .idle
    }

    // MARK: E30 S1 guided quiet baseline

    /// The stored guided baseline, when there is one.
    var storedQuietBaseline: QuietBaselineRecord? { configuration.quietBaseline }

    /// True when the guided flow is on and the stored baseline was heard by another microphone or input channel.
    var quietBaselineNeedsNewMicrophone: Bool {
        guard guidedBaselineEnabled, let record = configuration.quietBaseline else { return false }
        return !record.matches(
            microphoneUID: microphone.selectedInputDevice?.uid,
            inputChannelIndex: microphone.selectedInputChannelIndex)
    }

    /// The configuration the planners see: a baseline from another microphone counts as no baseline, so adaptation
    /// holds on "baseline required" until a new one is captured.
    var planningConfiguration: AmbientCompensationConfiguration {
        guard quietBaselineNeedsNewMicrophone else { return configuration }
        var effective = configuration
        effective.baselineAmbientLevelDBFS = nil
        return effective
    }

    /// The quiet-room spectrum for the unmasking planner: this session's capture, else the stored one when it matches
    /// the microphone (guided flow only).
    var effectiveQuietBaselineSpectrum: [AmbientSpectrumBand]? {
        if let quietBaselineSpectrum { return quietBaselineSpectrum }
        guard guidedBaselineEnabled, !quietBaselineNeedsNewMicrophone else { return nil }
        return configuration.quietBaseline?.spectrum
    }

    /// Starts the guided check: the microphone listens for 3 s while playback is paused or the app is stopped, and the
    /// core decides whether the room was steady. Starts monitoring if nothing else has. Never touches playback.
    func beginGuidedQuietBaseline() throws {
        try synchronizeSelectedPlaybackSystem()
        guard microphone.permissionStatus == .authorized else {
            baselineCapture = .refused(.microphonePermissionRequired)
            throw AmbientCompensationControllerError.microphonePermissionRequired
        }
        guard microphone.selectedInputDevice != nil else {
            baselineCapture = .refused(.microphoneRequired)
            throw AmbientCompensationControllerError.microphoneRequired
        }
        baselineStopPending = false
        baselineUnconfirmedWindows = 0
        baselineCollector = QuietBaselineCollector(windowSeconds: Double(Self.pollIntervalNanoseconds) / 1_000_000_000)
        baselineCapture = .collecting(progress: 0)
        do {
            try startMonitoring()
        } catch {
            finishGuidedQuietBaseline(.refused(.interrupted))
            throw error
        }
    }

    func cancelGuidedQuietBaseline() {
        guard baselineCollector != nil else { return }
        finishGuidedQuietBaseline(.idle)
    }

    var guidedQuietBaselineRunning: Bool { baselineCollector != nil }

    /// Test seam: one analysis window as a poll would feed it.
    func feedGuidedBaselineForTesting(_ analysis: AmbientAnalysisSnapshot, playbackPeakDBFS: Double) {
        feedGuidedBaseline(analysis, playbackPeakDBFS: playbackPeakDBFS)
    }

    private func feedGuidedBaseline(_ analysis: AmbientAnalysisSnapshot, playbackPeakDBFS: Double) {
        guard var collector = baselineCollector else { return }
        if playbackPeakDBFS.isNaN {
            // Running with no reference this poll: skip the window rather than guess; give up after a run of them.
            baselineUnconfirmedWindows += 1
            if baselineUnconfirmedWindows > Self.maximumUnconfirmedBaselineWindows {
                finishGuidedQuietBaseline(.refused(.playbackUnconfirmed))
            }
            return
        }
        baselineUnconfirmedWindows = 0
        let outcome = collector.add(
            levelDBFS: analysis.ambientLevelDBFS, spectrum: analysis.spectrum, playbackPeakDBFS: playbackPeakDBFS)
        baselineCollector = collector
        switch outcome {
        case .collecting(let progress):
            baselineCapture = .collecting(progress: progress)
        case .refused(let reason):
            finishGuidedQuietBaseline(.refused(reason))
        case .steady(let level, let bands):
            guard let uid = microphone.selectedInputDevice?.uid else {
                return finishGuidedQuietBaseline(.refused(.microphoneRequired))
            }
            let record = QuietBaselineRecord(
                microphoneUID: uid, inputChannelIndex: microphone.selectedInputChannelIndex,
                capturedAt: Date(), levelDBFS: level, bands: bands)
            var updated = configuration
            updated.baselineAmbientLevelDBFS = level
            updated.quietBaseline = record
            do {
                try persist(updated)
                quietBaselineSpectrum = record.spectrum
                finishGuidedQuietBaseline(.captured(record.capturedAt))
            } catch {
                finishGuidedQuietBaseline(.refused(.interrupted))
            }
        }
    }

    private func finishGuidedQuietBaseline(_ state: QuietBaselineCaptureState) {
        baselineCollector = nil
        baselineCapture = state
        // Monitoring the check started on its own stops at the next poll (not mid-poll).
        baselineStopPending = true
    }

    /// Loudest absolute sample of the newly read playback reference, in dBFS (-inf for digital silence). Core maths.
    private static func playbackPeakDBFS(_ frames: [N60AmbientPlaybackReferenceFrame]) -> Double {
        let left = frames.map(\.left), right = frames.map(\.right)
        let peak = max(
            left.withUnsafeBufferPointer { n60_measure_peak_abs($0.baseAddress, UInt64($0.count)) },
            right.withUnsafeBufferPointer { n60_measure_peak_abs($0.baseAddress, UInt64($0.count)) })
        return n60_measure_gain_to_db(Double(peak))
    }

    func startMonitoring() throws {
        try synchronizeSelectedPlaybackSystem()
        guard playbackAdaptationActive
                || quietZoneObservationDemand
                || baselineCollector != nil else {
            return
        }
        guard microphone.permissionStatus == .authorized else {
            throw AmbientCompensationControllerError
                .microphonePermissionRequired
        }
        guard let input = microphone.selectedInputDevice else {
            throw AmbientCompensationControllerError.microphoneRequired
        }

        if monitor != nil {
            return
        }

        let created = try transportFactory(
            input,
            microphone.selectedInputChannelIndex
        )
        try created.start()
        created.discardBufferedFrames()
        monitor = created
        resetAnalysisHistory()
        engine.discardAmbientPlaybackReferenceFrames()
        engine.discardActiveQuietZoneReferenceFrames()
        engine.setAmbientPlaybackReferenceDemand(
            engine.ambientPlaybackReferenceAvailable
        )
        engine.setActiveQuietZoneReferenceDemand(
            engine.activeQuietZoneReferenceAvailable
        )
        monitorStatus = .observing
        lastErrorDescription = nil

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds:
                        AmbientCompensationController
                            .pollIntervalNanoseconds
                )
                guard !Task.isCancelled else { break }
                await self?.pollOnce()
            }
        }
    }

    /// E12 S22 (G25): called when the chosen microphone goes away, before monitoring stops, so Quiet Zone can disarm.
    var onMicrophoneLost: (() -> Void)?
    private var presenceTask: Task<Void, Never>?

    /// One check of the chosen microphone. Lost: Quiet Zone disarms (it stays off until the user arms it again) and
    /// monitoring stops, which fades Playback Adaptation back to unity. Returned (same UID): monitoring restarts, so
    /// Playback Adaptation resumes by itself. Never arms anything.
    func checkMicrophonePresence() {
        switch microphone.checkInputPresence() {
        case .lost:
            onMicrophoneLost?()
            stopMonitoring()
        case .returned:
            try? startMonitoring()
        case nil:
            break
        }
    }

    /// Starts the once-a-second microphone check. Safe to call again.
    func watchMicrophonePresence(intervalNanoseconds: UInt64 = 1_000_000_000) {
        guard presenceTask == nil else { return }
        presenceTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled else { break }
                self?.checkMicrophonePresence()
            }
        }
    }

    func stopMonitoring() {
        compareHeld = false
        if baselineCollector != nil {
            baselineCollector = nil
            baselineCapture = .refused(.interrupted)
        }
        pollTask?.cancel()
        pollTask = nil
        monitor?.stop()
        monitor = nil
        engine.setAmbientPlaybackReferenceDemand(false)
        engine.setActiveQuietZoneReferenceDemand(false)
        engine.discardAmbientPlaybackReferenceFrames()
        engine.discardActiveQuietZoneReferenceFrames()
        resetAnalysisHistory()
        envelope.reset()
        appliedTarget = .unity
        try? engine.clearAmbientCompensationRuntimeTarget()
        monitorStatus = .stopped
        lastErrorDescription = nil
    }

    func pollNowForTesting() async {
        await pollOnce()
    }

    private func pollOnce() async {
        do {
            try synchronizeSelectedPlaybackSystem()
            guard playbackAdaptationActive
                    || quietZoneObservationDemand
                    || baselineCollector != nil,
                  let monitor else {
                if baselineStopPending, monitor != nil { stopMonitoring() }
                baselineStopPending = false
                microphoneFramesSkipped = true
                return
            }

            let newlyCaptured: [Float]
            var firstFrameHostTime: UInt64?
            if anchoredMicrophoneFramesObserver != nil {
                let read = try monitor.readAvailableFramesWithAnchor(
                    maximumFrames: Self.readLimitFrames(sampleRate: monitor.sampleRate)
                )
                newlyCaptured = read.samples
                if let anchor = read.anchor, monitor.sampleRate > 0 {
                    let offsetSeconds = Double(anchor.frameOffset) / monitor.sampleRate
                    firstFrameHostTime = anchor.hostTime
                        &+ AudioConvertNanosToHostTime(UInt64((offsetSeconds * 1.0e9).rounded()))
                }
            } else {
                newlyCaptured = try monitor.readAvailableFrames(
                    maximumFrames: Self.readLimitFrames(sampleRate: monitor.sampleRate)
                )
            }
            spatialMicrophoneFrameEnd &+= UInt64(newlyCaptured.count)
            if !newlyCaptured.isEmpty {
                microphoneSignalFault = MicrophoneSignalCheck.assess(newlyCaptured)
                microphoneFramesObserver?(
                    newlyCaptured,
                    monitor.sampleRate,
                    spatialMicrophoneEpoch,
                    microphoneFramesSkipped
                )
                anchoredMicrophoneFramesObserver?(
                    newlyCaptured,
                    monitor.sampleRate,
                    spatialMicrophoneEpoch,
                    microphoneFramesSkipped,
                    firstFrameHostTime
                )
                microphoneFramesSkipped = false
            }
            Self.appendCapped(
                newlyCaptured,
                to: &microphoneHistory
            )

            let referenceAvailable =
                engine.ambientPlaybackReferenceAvailable
            // E30 S1: the guided baseline's evidence that playback is paused. Stopped app: silence. Running with no
            // reference frames this poll: unknown (NaN); the collector skips such windows and refuses after a run of them.
            var pollPlaybackPeakDBFS = engine.lifecycleState == .running ? Double.nan : -Double.infinity
            engine.setAmbientPlaybackReferenceDemand(
                referenceAvailable
            )
            if referenceAvailable {
                let frames =
                    engine.readAmbientPlaybackReferenceFrames(
                        maximumFrames:
                            Self.readLimitFrames(sampleRate: monitor.sampleRate)
                    )
                if !frames.isEmpty {
                    pollPlaybackPeakDBFS = Self.playbackPeakDBFS(frames)
                    Self.appendCapped(
                        frames.map(\.left),
                        to: &playbackLeftHistory
                    )
                    Self.appendCapped(
                        frames.map(\.right),
                        to: &playbackRightHistory
                    )
                }

                let quietFrames =
                    engine.readActiveQuietZoneReferenceFrames(
                        maximumFrames:
                            Self.readLimitFrames(sampleRate: monitor.sampleRate)
                    )
                if !quietFrames.isEmpty {
                    Self.appendCapped(
                        quietFrames.map(\.left),
                        to: &quietZoneLeftHistory
                    )
                    Self.appendCapped(
                        quietFrames.map(\.right),
                        to: &quietZoneRightHistory
                    )
                }
            } else {
                playbackLeftHistory.removeAll(
                    keepingCapacity: true
                )
                playbackRightHistory.removeAll(
                    keepingCapacity: true
                )
                quietZoneLeftHistory.removeAll(
                    keepingCapacity: true
                )
                quietZoneRightHistory.removeAll(
                    keepingCapacity: true
                )
            }

            guard microphoneHistory.count
                    >= Self.minimumAnalysisFrames else {
                return
            }

            let running = engine.lifecycleState == .running
            if running,
               referenceAvailable,
               min(
                    playbackLeftHistory.count,
                    playbackRightHistory.count
               ) < Self.minimumAnalysisFrames {
                let held = AmbientCompensationTarget(
                    activity: appliedTarget.activity,
                    levelDB: 0,
                    lowSupportDB: 0,
                    presenceSupportDB: 0,
                    detailSupportDB: 0,
                    confidence: 0,
                    ambientDeltaDB: appliedTarget.ambientDeltaDB,
                    holdReason: .invalidEvidence,
                    mode: playbackAdaptationMode
                )
                var smoothed = try envelope.update(
                    toward: held,
                    configuration: configuration,
                    elapsedSeconds:
                        Double(Self.pollIntervalNanoseconds)
                            / 1_000_000_000
                )
                attachUnmaskingCuts(to: &smoothed, mode: playbackAdaptationMode, freshAnalysis: false)
                try engine
                    .replaceAmbientCompensationRuntimeTarget(
                        smoothed
                    )
                appliedTarget = smoothed
                unmaskingCutsWereSent(smoothed)
                monitorStatus = .held
                lastErrorDescription = nil
                return
            }

            let detailed = try await makeAnalysis(
                monitorSampleRate: monitor.sampleRate,
                playbackRunning: running,
                playbackReferenceAvailable: referenceAvailable
            )
            let analysis = detailed.snapshot
            latestDetailedAnalysis = detailed
            latestAnalysis = analysis
            spatialLatestWindowEndFrame = spatialMicrophoneFrameEnd
            analysisRevision &+= 1
            feedGuidedBaseline(analysis, playbackPeakDBFS: pollPlaybackPeakDBFS)

            let mode = playbackAdaptationMode
            let speechConfidence = updateUnmaskingInputs(
                detailed: detailed, mode: mode, running: running
            )
            let planned: AmbientCompensationTarget
            if mode == .off || compareHeld {
                planned = .unity
                monitorStatus = .observing
            } else if !running {
                planned = AmbientCompensationTarget(
                    activity: .quiet,
                    levelDB: 0,
                    lowSupportDB: 0,
                    presenceSupportDB: 0,
                    detailSupportDB: 0,
                    confidence: analysis.separationConfidence,
                    ambientDeltaDB: 0,
                    holdReason: nil,
                    mode: mode
                )
                monitorStatus = .observing
            } else if !referenceAvailable
                        || analysis.separationMode
                            == .microphoneOnly {
                // Running playback must never use a microphone-only
                // estimate for automatic adaptation. This also covers
                // startup windows where the independent rendered
                // reference ring has not accumulated enough frames yet.
                planned = heldTarget(
                    reason: .playbackModelRequired,
                    analysis: analysis
                )
            } else {
                switch mode {
                case .off:
                    planned = .unity
                case .musicFocus:
                    planned = try planner.plan(
                        snapshot: analysis,
                        configuration: planningConfiguration,
                        availableHeadroomDB:
                            engine
                                .ambientCompensationAvailableHeadroomDB,
                        previousActivity: appliedTarget.activity
                    )
                case .conversationFocus:
                    let broad = try conversationPlanner.plan(
                        snapshot: analysis,
                        configuration: planningConfiguration,
                        previousActivity: appliedTarget.activity,
                        speechModulationConfidence: speechConfidence
                    )
                    // E4 S30c: with a complete per-band plan, Conversation Focus sends the unmasking cuts only
                    // (level and the three bands at 0). Missing inputs keep today's broad cut.
                    if unmaskingInputsEnabled, unmaskingRuntimeAvailable,
                       case .planned(let plan)? = latestUnmasking?.status {
                        planned = AmbientCompensationTarget(
                            activity: broad.activity,
                            levelDB: 0,
                            lowSupportDB: 0,
                            presenceSupportDB: 0,
                            detailSupportDB: 0,
                            confidence: broad.confidence,
                            ambientDeltaDB: broad.ambientDeltaDB,
                            holdReason: nil,
                            mode: .conversationFocus,
                            conversationEvidence: speechConfidence ?? broad.conversationEvidence,
                            estimatedClearanceDB: max(-plan.overallChangeDB, 0)
                        )
                    } else {
                        planned = broad
                    }
                }
            }

            var smoothed = try envelope.update(
                toward: planned,
                configuration: configuration,
                elapsedSeconds:
                    Double(Self.pollIntervalNanoseconds)
                        / 1_000_000_000
            )
            attachUnmaskingCuts(to: &smoothed, mode: compareHeld ? .off : mode, freshAnalysis: true)
            try engine.replaceAmbientCompensationRuntimeTarget(
                smoothed
            )
            appliedTarget = smoothed
            unmaskingCutsWereSent(smoothed)
            if smoothed.holdReason != nil {
                monitorStatus = .held
            } else if smoothed.active {
                monitorStatus = .compensating
            } else {
                monitorStatus = .observing
            }
            lastErrorDescription = nil
        } catch {
            fail(error)
        }
    }

    private func makeAnalysis(
        monitorSampleRate: Double,
        playbackRunning: Bool,
        playbackReferenceAvailable: Bool
    ) async throws -> AmbientAnalysisDetailedResult {
        var analysisConfiguration =
            AmbientAnalysisConfiguration.production
        analysisConfiguration.optionalDBSPLAt0DBFS =
            configuration.optionalDBSPLAt0DBFS
        let windowFrames = Self.analysisFrames(sampleRate: monitorSampleRate)
        analysisConfiguration.maximumAnalysisFrames = max(analysisConfiguration.maximumAnalysisFrames, windowFrames)
        let analyzer = AmbientFieldAnalyzer(
            configuration: analysisConfiguration
        )

        if !playbackRunning {
            let count = min(
                microphoneHistory.count,
                windowFrames
            )
            let microphoneWindow =
                Array(microphoneHistory.suffix(count))
            return try await Task.detached(
                priority: .utility
            ) {
                try analyzer.analyzeDetailed(
                    microphone: microphoneWindow,
                    playbackSources: [],
                    sampleRate: monitorSampleRate
                )
            }.value
        }

        guard playbackReferenceAvailable,
              let playbackRate =
                engine.ambientPlaybackReferenceSampleRate else {
            let count = min(
                microphoneHistory.count,
                windowFrames
            )
            let microphoneWindow =
                Array(microphoneHistory.suffix(count))
            return try await Task.detached(
                priority: .utility
            ) {
                try analyzer.analyzeDetailed(
                    microphone: microphoneWindow,
                    playbackSources: [],
                    sampleRate: monitorSampleRate
                )
            }.value
        }
        guard abs(playbackRate - monitorSampleRate) < 0.5 else {
            throw AmbientCompensationControllerError
                .playbackReferenceSampleRateMismatch(
                    playback: playbackRate,
                    monitor: monitorSampleRate
                )
        }

        let quietReferenceRequired =
            engine.activeQuietZoneRuntimeTarget.active
        let quietCount =
            quietReferenceRequired
                ? min(
                    quietZoneLeftHistory.count,
                    quietZoneRightHistory.count
                )
                : Int.max
        let count = min(
            microphoneHistory.count,
            playbackLeftHistory.count,
            playbackRightHistory.count,
            quietCount,
            windowFrames
        )
        guard count >= Self.minimumAnalysisFrames else {
            throw AmbientAnalysisError.insufficientSamples(
                minimum: Self.minimumAnalysisFrames,
                actual: count
            )
        }

        let mic = Array(microphoneHistory.suffix(count))
        let renderedLeft =
            Array(playbackLeftHistory.suffix(count))
        let renderedRight =
            Array(playbackRightHistory.suffix(count))
        let quietLeft =
            quietZoneLeftHistory.count >= count
                ? Array(quietZoneLeftHistory.suffix(count))
                : [Float](repeating: 0, count: count)
        let quietRight =
            quietZoneRightHistory.count >= count
                ? Array(quietZoneRightHistory.suffix(count))
                : [Float](repeating: 0, count: count)

        // PR90 verification must observe the physical d + anti-noise residual.
        // Model/subtract program playback only; never subtract the anti-noise
        // contribution from the error microphone.
        let left = zip(renderedLeft, quietLeft).map {
            $0.0 - $0.1
        }
        let right = zip(renderedRight, quietRight).map {
            $0.0 - $0.1
        }
        latestQuietZoneRawLeft = quietLeft
        latestQuietZoneRawRight = quietRight

        let sourceModel = try acousticModel(
            monitorSampleRate: monitorSampleRate
        )

        let sources: [AmbientPlaybackSourceReference]
        if let sourceModel {
            sources = [
                AmbientPlaybackSourceReference(
                    id: "left-speaker",
                    samples: left,
                    acousticImpulseResponse:
                        sourceModel.leftImpulse
                ),
                AmbientPlaybackSourceReference(
                    id: "right-speaker",
                    samples: right,
                    acousticImpulseResponse:
                        sourceModel.rightImpulse
                ),
            ]
        } else {
            // Preserve the actual playback references but omit the
            // impulse responses. AmbientFieldAnalyzer will explicitly
            // return playbackModelUnavailable when the playback is
            // audible instead of relabeling it as room noise.
            sources = [
                AmbientPlaybackSourceReference(
                    id: "left-speaker",
                    samples: left
                ),
                AmbientPlaybackSourceReference(
                    id: "right-speaker",
                    samples: right
                ),
            ]
        }

        return try await Task.detached(
            priority: .utility
        ) {
            try analyzer.analyzeDetailed(
                microphone: mic,
                playbackSources: sources,
                sampleRate: monitorSampleRate
            )
        }.value
    }

    private struct AcousticModel: Sendable {
        var leftImpulse: [Float]
        var rightImpulse: [Float]
    }

    private func acousticModel(
        monitorSampleRate: Double
    ) throws -> AcousticModel? {
        guard configuration.playbackModelPositionID != nil else {
            return nil
        }
        guard roomProjectMatchesSelectedMicrophone else {
            throw AmbientCompensationControllerError
                .roomModelMicrophoneMismatch
        }
        guard let position = selectedModelPosition else {
            throw AmbientCompensationControllerError
                .roomModelRequired
        }
        guard abs(position.sampleRate - monitorSampleRate) < 0.5 else {
            throw AmbientCompensationControllerError
                .roomModelSampleRateMismatch(
                    measurement: position.sampleRate,
                    monitor: monitorSampleRate
                )
        }
        let left = Array(
            position.left.impulseResponse.prefix(
                Self.maximumImpulseTaps
            )
        )
        let right = Array(
            position.right.impulseResponse.prefix(
                Self.maximumImpulseTaps
            )
        )
        guard !left.isEmpty,
              !right.isEmpty,
              left.allSatisfy({ $0.isFinite }),
              right.allSatisfy({ $0.isFinite }) else {
            throw AmbientCompensationControllerError
                .roomModelRequired
        }
        return AcousticModel(
            leftImpulse: left,
            rightImpulse: right
        )
    }

    private func persist(
        _ rawConfiguration: AmbientCompensationConfiguration
    ) throws {
        guard profiles.selectedSystemProfileID != nil else {
            throw AmbientCompensationControllerError
                .playbackSystemRequired
        }
        let validated = try rawConfiguration.validated()
        try profiles.replaceSelectedSystemAmbientCompensation(
            validated
        )
        configuration = validated
        activeSystemID = profiles.selectedSystemProfileID
        lastErrorDescription = nil
    }

    private func synchronizeSelectedPlaybackSystem() throws {
        guard let systemID = profiles.selectedSystemProfileID else {
            throw AmbientCompensationControllerError
                .playbackSystemRequired
        }
        guard activeSystemID != systemID else { return }

        monitor?.stop()
        monitor = nil
        pollTask?.cancel()
        pollTask = nil
        engine.setAmbientPlaybackReferenceDemand(false)
        engine.setActiveQuietZoneReferenceDemand(false)
        try? engine.clearAmbientCompensationRuntimeTarget()
        envelope.reset()
        resetAnalysisHistory()
        quietBaselineSpectrum = nil
        appliedTarget = .unity
        configuration =
            profiles.selectedSystemProfile?.state
                .ambientCompensation
            ?? AmbientCompensationConfiguration()
        _ = try configuration.validated()
        activeSystemID = systemID
        monitorStatus = .stopped
        baselineCollector = nil
        baselineCapture = .idle
    }

    /// E4 G23 test seam: installs the control observation a live window would leave (the detailed analysis and the
    /// raw rendered reference) so `ActiveQuietZoneController.evaluate` can be driven without a microphone. It only
    /// stores the values the live path stores; nothing else changes.
    func installQuietZoneObservationForTesting(
        detailed: AmbientAnalysisDetailedResult, rawLeft: [Float], rawRight: [Float]
    ) {
        latestDetailedAnalysis = detailed
        latestQuietZoneRawLeft = rawLeft
        latestQuietZoneRawRight = rawRight
        analysisRevision &+= 1
    }

    func quietZoneReferenceAlignedToLatestAnalysis()
        -> (left: [Float], right: [Float])? {
        guard let detailed = latestDetailedAnalysis else {
            return nil
        }
        let count = detailed.separatedResidualSamples.count
        guard count > 0,
              latestQuietZoneRawLeft.count == count,
              latestQuietZoneRawRight.count == count else {
            return nil
        }
        let lag = detailed.playbackAlignmentLagFrames ?? 0

        func aligned(_ source: [Float]) -> [Float] {
            var result = [Float](repeating: 0, count: count)
            for index in result.indices {
                let sourceIndex = index - lag
                if sourceIndex >= 0,
                   sourceIndex < source.count {
                    result[index] = source[sourceIndex]
                }
            }
            return result
        }

        return (
            aligned(latestQuietZoneRawLeft),
            aligned(latestQuietZoneRawRight)
        )
    }

    /// Feeds the speech-envelope history and refreshes `latestUnmasking`. Returns the speech confidence for the
    /// planners, or nil with the flag off (today's behaviour exactly).
    private func updateUnmaskingInputs(
        detailed: AmbientAnalysisDetailedResult,
        mode: ActiveAcousticsPlaybackAdaptationMode,
        running: Bool
    ) -> Double? {
        guard unmaskingInputsEnabled else {
            speechHistory.reset()
            unmaskingGovernor.reset()
            latestUnmasking = nil
            return nil
        }
        speechHistory.append(
            window: detailed.separatedResidualSamples,
            endFrame: spatialMicrophoneFrameEnd,
            sampleRate: detailed.snapshot.sampleRate,
            epoch: spatialMicrophoneEpoch,
            microphoneID: microphone.selectedInputDevice?.uid
        )
        let confidence = speechHistory.confidence
        latestUnmasking = ConversationUnmaskingEvaluator.evaluate(
            mode: mode,
            running: running,
            detailed: detailed,
            quietBaseline: effectiveQuietBaselineSpectrum,
            envelopeSeconds: speechHistory.seconds,
            speechConfidence: confidence,
            appliedCutsDB: unmaskingAppliedCutsDB,
            minimumSeparationConfidence: configuration.minimumSeparationConfidence,
            seatMusic: seatMusicFeed?.prediction(modeledPlayback: detailed.modeledPlaybackSpectrum)
        )
        return confidence
    }

    /// E4 S30c: puts the governed cuts on the target about to be sent, or none. Cuts go out only with the flag on, in
    /// Conversation Focus, and where the live graph can realise them (not the legacy kernel); otherwise the governor
    /// is cleared at once (flag off, mode change) and the target carries none.
    func attachUnmaskingCuts(
        to target: inout AmbientCompensationTarget,
        mode: ActiveAcousticsPlaybackAdaptationMode,
        freshAnalysis: Bool
    ) {
        let elapsed = Double(Self.pollIntervalNanoseconds) / 1_000_000_000
        guard unmaskingInputsEnabled, mode == .conversationFocus, unmaskingRuntimeAvailable else {
            unmaskingGovernor.reset()
            unmaskingTrailerSent = false
            return
        }
        let cuts = freshAnalysis
            ? unmaskingGovernor.update(evaluation: latestUnmasking, elapsedSeconds: elapsed)
            : unmaskingGovernor.noAnalysis(elapsedSeconds: elapsed)
        var planned = false
        if freshAnalysis, case .planned? = latestUnmasking?.status { planned = true }
        guard unmaskingGovernor.isEngaged || planned || (unmaskingTrailerSent && !freshAnalysis) else {
            unmaskingTrailerSent = false
            return
        }
        target.unmaskingCutsDB = cuts
        // A transient hold resolves to a default target mode; the engine accepts cuts only in Conversation Focus.
        target.mode = .conversationFocus
    }

    /// The engine accepted `target`: the cuts it carried are now in the playback reference (G7).
    func unmaskingCutsWereSent(_ target: AmbientCompensationTarget) {
        unmaskingAppliedCutsDB = target.unmaskingCutsDB
            ?? [Double](repeating: 0, count: SpeechIntelligibilityBands.centersHz.count)
        unmaskingTrailerSent = target.unmaskingCutsDB != nil
        refreshUnmaskingCard()
    }

    private func refreshUnmaskingCard() {
        guard unmaskingInputsEnabled, playbackAdaptationMode == .conversationFocus,
              let evaluation = latestUnmasking, let rate = latestAnalysis?.sampleRate else {
            if unmaskingCard != nil { unmaskingCard = nil }
            return
        }
        unmaskingCard = ConversationUnmaskingCardModel(
            evaluation: evaluation, appliedCutsDB: unmaskingAppliedCutsDB, sampleRate: rate)
    }

    func resetAnalysisHistory() {
        speechHistory.reset()
        unmaskingGovernor.reset()
        unmaskingTrailerSent = false
        unmaskingAppliedCutsDB = [Double](repeating: 0, count: SpeechIntelligibilityBands.centersHz.count)
        unmaskingCard = nil
        latestUnmasking = nil
        spatialMicrophoneEpoch = UUID()
        spatialMicrophoneFrameEnd = 0
        spatialLatestWindowEndFrame = 0
        microphoneHistory.removeAll(keepingCapacity: true)
        playbackLeftHistory.removeAll(keepingCapacity: true)
        playbackRightHistory.removeAll(keepingCapacity: true)
        quietZoneLeftHistory.removeAll(keepingCapacity: true)
        quietZoneRightHistory.removeAll(keepingCapacity: true)
        latestQuietZoneRawLeft.removeAll(keepingCapacity: true)
        latestQuietZoneRawRight.removeAll(keepingCapacity: true)
        latestAnalysis = nil
        latestDetailedAnalysis = nil
    }

    private static func appendCapped(
        _ new: [Float],
        to history: inout [Float]
    ) {
        guard !new.isEmpty else { return }
        history.append(contentsOf: new)
        if history.count > Self.maximumHistoryFrames {
            history.removeFirst(
                history.count - Self.maximumHistoryFrames
            )
        }
    }

    private func heldTarget(
        reason: AmbientCompensationHoldReason,
        analysis: AmbientAnalysisSnapshot
    ) -> AmbientCompensationTarget {
        AmbientCompensationTarget(
            activity: appliedTarget.activity,
            levelDB: 0,
            lowSupportDB: 0,
            presenceSupportDB: 0,
            detailSupportDB: 0,
            confidence: analysis.separationConfidence,
            ambientDeltaDB: max(
                analysis.ambientLevelDBFS
                    - (planningConfiguration
                        .baselineAmbientLevelDBFS
                        ?? analysis.ambientLevelDBFS),
                0
            ),
            holdReason: reason,
            mode: playbackAdaptationMode,
            conversationEvidence:
                appliedTarget.conversationEvidence,
            estimatedClearanceDB:
                appliedTarget.estimatedClearanceDB
        )
    }

    private func fail(_ error: Error) {
        pollTask?.cancel()
        pollTask = nil
        monitor?.stop()
        monitor = nil
        engine.setAmbientPlaybackReferenceDemand(false)
        engine.setActiveQuietZoneReferenceDemand(false)
        engine.discardAmbientPlaybackReferenceFrames()
        engine.discardActiveQuietZoneReferenceFrames()
        resetAnalysisHistory()
        lastErrorDescription = error.localizedDescription
        monitorStatus = .failed
        envelope.reset()
        appliedTarget = .unity
        try? engine.clearAmbientCompensationRuntimeTarget()
    }
}
