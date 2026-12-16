import Combine
import Foundation

struct ActiveQuietZoneToneTelemetry:
    Identifiable, Equatable, Sendable
{
    var frequencyHz: Double
    var disturbanceLevelDBFS: Double
    var residualLevelDBFS: Double
    var measuredReductionDB: Double
    var predictedReductionDB: Double
    var leftSourceLevelDBFS: Double
    var rightSourceLevelDBFS: Double

    var id: Double { frequencyHz }
}

enum ActiveQuietZoneControllerError:
    Error, Equatable, LocalizedError
{
    case playbackSystemRequired
    case ambientSensorUnavailable
    case acousticModelRequired
    case acousticModelSampleRateMismatch(
        measurement: Double,
        analysis: Double
    )
    case phaseReferenceUnavailable(Double)
    case frequencySetChanged
    case runtimeTargetLost
    case verificationRegression
    /// E26 S1: a receiver or powered sub is downstream and how it handles bass is not declared.
    case receiverBassUndeclared
    /// E26 S5: a subwoofer is in the anti-noise path and `SubAwareAncReadiness` (or the multi-seat rule) refuses.
    case subAwareRefused(String)
    /// E39 S7: a multi-device output group whose devices do not share one clock.
    case independentGroupClocks(String)

    var errorDescription: String? {
        switch self {
        case .playbackSystemRequired:
            return "Select a Playback System before configuring Active Quiet Zone."
        case .ambientSensorUnavailable:
            return "Active Quiet Zone requires a fresh trusted ambient error-microphone observation."
        case .acousticModelRequired:
            return "Active Quiet Zone requires a matching retained Room Correction speaker-to-microphone model."
        case .acousticModelSampleRateMismatch(
            let measurement,
            let analysis
        ):
            return "The Quiet Zone acoustic model was measured at \(measurement) Hz but the live error microphone is running at \(analysis) Hz."
        case .phaseReferenceUnavailable(let frequency):
            return "The realtime anti-noise phase reference is not measurable at \(frequency) Hz."
        case .frequencySetChanged:
            return "The stable cancellation-frequency set changed and must be re-armed from silence."
        case .runtimeTargetLost:
            return "The realtime Quiet Zone target was removed by a route or headroom safety gate."
        case .verificationRegression:
            return "The physical error microphone measured a cancellation regression, so Active Quiet Zone was fault-faded and latched."
        case .receiverBassUndeclared:
            return TwoChannelAncArming.undeclaredReceiverRefusal
        case .subAwareRefused(let message), .independentGroupClocks(let message):
            return message
        }
    }
}

@MainActor
final class ActiveQuietZoneController: ObservableObject {
    static let pollIntervalNanoseconds: UInt64 = 250_000_000
    static let maximumProbeVerificationWindows = 8
    static let maximumWeakActiveWindows = 4

    let engine: AudioIOEngine
    let profiles: ProductProfileController
    let ambient: AmbientCompensationController
    /// The Quiet Zone ARM switch. Disarmed on every launch; live output runs only while armed.
    let arm = LiveTreatmentArm(feature: .quietZone)
    /// Engine arm token captured at arming and stamped on every active target.
    private var armedGeneration: UInt64?
    private var lastMicrophoneRevision: UInt64 = 0

    private let planner = ActiveQuietZonePlanner()
    private let spatialPlanner = ActiveQuietZoneSpatialPlanner()
    private let spatialSurveyBuilder = ActiveQuietZoneSpatialSurveyBuilder()
    private var surveyCaptures: [ActiveQuietZoneSpatialPhaseCapture] = []
    private var surveyToneHz: Double?
    private var lastSurveyCaptureRevision: UInt64 = 0
    private var task: Task<Void, Never>?
    private var activeSystemID: UUID?
    private var lastAnalysisRevision: UInt64 = 0
    private var persistence: [PersistenceState] = []
    private var stage: Stage = .observing
    private var weakActiveWindows = 0
    private var faultLatched = false

    @Published private(set) var configuration =
        ActiveQuietZoneConfiguration()
    @Published private(set) var status:
        ActiveQuietZoneStatus = .observe
    @Published private(set) var holdReason:
        ActiveQuietZoneHoldReason? = .disabled
    @Published private(set) var controlledFrequenciesHz: [Double] = []
    @Published private(set) var toneTelemetry:
        [ActiveQuietZoneToneTelemetry] = [] {
        didSet {
            if toneTelemetry.isEmpty { adaptiveSeeds = [] }
        }
    }
    /// E4 S6: the offline design per controlled tone, for the adaptive shadow.
    @Published private(set) var adaptiveSeeds: [AdaptiveQuietZoneSeed] = []
    @Published private(set) var availableInjectionPeak: Double = 0
    /// E4 S16: what the seat microphone verifies while armed, for example
    /// "\u{2212}12 dB at 43 Hz, verified". Nil until a reduction is verified.
    @Published private(set) var verifiedReadout: String?
    private var doNoHarm = DoNoHarmVerifier()
    /// E4 S17: the last 60 s of safety events, in plain language. Text only, no audio.
    private(set) var flightRecorder = SafetyFlightRecorder()

    /// E12 S20: arm and disarm in plain words, for the session event history. Control plane only.
    var onSessionEvent: (@MainActor (String) -> Void)?

    /// E12 S20: hold-to-compare. While true the canceller's output is faded out through the same runtime-target
    /// clear the disarm uses, and the arm, the safeguards and the arm token are untouched. Never persisted.
    @Published private(set) var compareHeld = false
    private var comparePaused = false

    /// True when a compare can start: armed, running and not in a fault. The reason is shown when it cannot.
    var compareUnavailableReason: String? {
        if !arm.isArmed { return "Turn Quiet Zone on to compare." }
        if faultLatched { return "Quiet Zone is stopped by a safety check." }
        return nil
    }

    func setCompareHeld(_ held: Bool) {
        if held {
            guard compareUnavailableReason == nil else { return }
            compareHeld = true
            // E12 G102: the live feed-forward output has its own pause; it fades out and observes before returning.
            feedForwardArming?.setComparePaused(true)
        } else {
            compareHeld = false
            feedForwardArming?.setComparePaused(false)
        }
    }
    /// E4 S18b (`e4.adaptive-tonal-live`): the adaptive tonal canceller's control plane. Nil with
    /// the flag off, in which case nothing below runs and the controller behaves as before.
    private(set) var adaptiveLive: AdaptiveTonalLiveCoordinator?

    /// E4 S22: the music's level at the microphone at each adaptive tone, so the do-no-harm check
    /// leaves out tones the music dominates instead of reading them as the canceller's doing.
    private var programmeLevels: [DoNoHarmVerifier.ProgrammeLevel] {
        // Only while the worker is adapting: a stale report must not keep hiding real harm.
        guard let live = adaptiveLive, live.earnedCapFacts.adapting else { return [] }
        return live.latestReport.tones.map {
            .init(frequencyHz: $0.frequencyHz, levelDBFS: $0.programmeDBFS)
        }
    }

    /// E4 S25 arming (`e4.feedforward-live`): the user-initiated feed-forward live output. Nil with the
    /// flag off. It follows this controller's arm switch and never outlives it.
    private(set) var feedForwardArming: FeedForwardLiveArmingController?
    private var lastDoNoHarmVerdict: DoNoHarmVerdict = .baselining

    func attachFeedForwardArming(_ controller: FeedForwardLiveArmingController?) {
        feedForwardArming = controller
    }

    /// What the arming policy needs from this controller.
    func feedForwardLiveFacts() -> FeedForwardLiveQuietZoneFacts {
        FeedForwardLiveQuietZoneFacts(
            armed: arm.isArmed && configuration.enabled,
            hasBaseline: doNoHarm.hasBaseline,
            verdict: lastDoNoHarmVerdict,
            leaseRequired: engine.activeQuietZoneLeaseEnabled,
            leaseHealthy: engine.activeQuietZoneLeaseHealthy,
            outputDeviceUID: engine.routeConfiguration.selectedOutputUID,
            sampleRate: engine.liveTreatmentSampleRate,
            budget: feedForwardBudget,
            // E26 S5: under the flag `SubAwareAncReadiness` replaces the blanket subwoofer refusal.
            subwooferActive: subwooferActiveForAnc && !subAwareAncEnabled,
            receiverBassUndeclared: receiverBassUndeclared,
            arrangementRefusal: arrangementRefusal,
            subAwareRefusal: subAwareReadiness(mode: .feedForward).message,
            outputIsWireless: WirelessOutputPolicy.applies(
                engine.selectedOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)))
    }

    /// E26 flag `e26.sub-aware-anc`, set at construction. Only Swift reads it.
    var subAwareAncEnabled = false

    /// A downstream receiver or sub whose bass handling is not declared (E26 S1, always on).
    var receiverBassUndeclared: Bool {
        guard let arrangement else { return false }
        return arrangement.hasDownstreamSubwoofer && !arrangement.receiverBass.isDeclared
    }

    /// A sub is in the anti-noise path. Under the E26 flag mono bass on the pair (class C) is not one: the anti-noise
    /// is added after the crossover and bypasses it.
    var subwooferActiveForAnc: Bool {
        if arrangement?.hasDownstreamSubwoofer ?? false { return true }
        if subAwareAncEnabled, arrangement?.bass == .dspMonoToMains { return false }
        return engine.subwooferActive
    }

    /// E26 S3b: the rank-one bass rules apply (flag on and a sub in the anti-noise path).
    var bassConditioningActive: Bool { subAwareAncEnabled && subwooferActiveForAnc }

    /// E26 S3b: the measured 2x2 plant (seat and reference point), by frequency. Published by the
    /// feed-forward survey; empty until one is measured.
    private(set) var bassPlantMap = BassPlantMap(bands: [])

    /// Publishes the measured plant with the bass fingerprint it was measured under (E26 S5).
    func setBassPlant(_ plant: BassPlantMap, fingerprint: AncBassPathFingerprint?) {
        bassPlantMap = plant
        bassPlantFingerprint = plant.isEmpty ? nil : fingerprint
        objectWillChange.send()
    }

    private var appBassCrossoverHz: Double? {
        let bass = engine.bassManagementConfiguration
        return bass.enabled ? bass.frequencyHz : nil
    }

    /// E26 S4: the crossover the sub-band watch and the summing law use, hertz.
    private var subSafetyCrossoverHz: Double {
        sub(limits: ExcursionLimits(mainLowerLimitHz: 0, subCrossoverHz: appBassCrossoverHz))
            .subCrossoverHz ?? ReceiverBass.defaultCrossoverHz
    }

    /// E26 S4: the limits refined for a receiver or sub downstream (design 6). Unchanged with the flag off.
    private func sub(limits: ExcursionLimits) -> ExcursionLimits {
        guard subAwareAncEnabled else { return limits }
        return limits.refined(for: ancBassPathState.path, appCrossoverHz: appBassCrossoverHz)
    }

    /// E26 S4: starts the sub-band watch and the summing factor for a new arm.
    private func beginSubSafety() {
        guard bassConditioningActive else {
            bassPathWatch = nil
            subSummingFactor = 1
            return
        }
        let upper = subSafetyCrossoverHz
        bassPathWatch = BassPathWatch(upperHz: upper)
        subSummingFactor = SubSummingLaw.factor(plant: bassPlantMap, subInPath: true, upperHz: upper)
    }

    /// E26 S4: the sub-band path gain and phase against this arm's first value. True when it moved past the window.
    private func bassPathMoved(_ tones: [AdaptiveTonalLiveReport.Tone]) -> Bool {
        guard bassPathWatch != nil else { return false }
        let samples = tones.map {
            BassPathWatch.Sample(frequencyHz: $0.frequencyHz, levelDB: $0.pathLevelDB, phaseDegrees: $0.pathPhaseDegrees)
        }
        if case .changed = bassPathWatch!.observe(samples) { return true }
        return false
    }

    /// E26 S3b: the Quiet Zone card line, nil when the rules are off or no plant is measured.
    var bassConditioningReadout: String? {
        guard bassConditioningActive, !bassPlantMap.isEmpty else { return nil }
        return bassPlantMap.summary.cardReadout
    }

    /// E26 S2b: the bass path the anti-noise plays through now, with its fingerprint.
    var ancBassPathState: AncBassPathState {
        AncBassPathState.resolve(arrangement: arrangement, bassManagement: engine.bassManagementConfiguration)
    }

    /// The stored arrangement of the selected system.
    var arrangement: SystemArrangement? { profiles.selectedSystemProfile?.state.systemArrangement }

    /// Why the arrangement does not qualify for Quiet Zone (nil when it does). Shown on the
    /// readiness card and added as a wait before the lead gate. Never grants anything.
    var arrangementRefusal: String? {
        TwoChannelAncArming.refusal(arrangement: arrangement, budget: feedForwardBudget, subAware: subAwareAncEnabled)
    }

    /// E26 S5: the fingerprint the measured plant was made under (the Room Correction position it came from). Set with
    /// `bassPlantMap` by the feed-forward survey.
    var bassPlantFingerprint: AncBassPathFingerprint?

    /// E26 S5: result of `OpenPreoutCheck` against the measured sweeps; nil until a check has run. Set from the sweep
    /// report by `setSubSweepReport` (E26 S6b).
    var openPreoutRefusal: String?

    /// E26 S6b: the measured-sweep report (open-preout check, per-band eligibility, render verification). Only a report
    /// that still matches today's bass setup counts.
    private(set) var subSweepReport: SubSweepReport?

    func setSubSweepReport(_ report: SubSweepReport?) {
        subSweepReport = report
        openPreoutRefusal = report?.openPreoutRefusal
        objectWillChange.send()
    }

    var freshSubSweepReport: SubSweepReport? {
        guard let report = subSweepReport, case .fresh = ancBassPathState.freshness(of: report.fingerprint) else { return nil }
        return report
    }

    /// E26 S5 (design 8): whether Quiet Zone may be armed with a sub in the path. Ready when no sub is in the path.
    func subAwareReadiness(mode: SubAwareAncReadiness.Mode) -> SubAwareAncReadiness {
        guard bassConditioningActive else { return SubAwareAncReadiness(reason: nil, message: nil) }
        let report = freshSubSweepReport
        return SubAwareAncReadiness.evaluate(.init(
            mode: mode, path: ancBassPathState, plant: bassPlantMap, plantFingerprint: bassPlantFingerprint,
            openPreoutRefusal: report?.openPreoutRefusal, safetyAvailable: excursionLimitsProvider != nil,
            feedForwardBandCount: report?.feedForwardBandCount, sweepsAnalysed: report != nil,
            renderUnverified: report?.renderUnverifiedMessage,
            bassFilterSupported: SubAwareAncReadiness.bassFilterSupportedByGraph(engine.bassManagementConfiguration)))
    }

    /// E26 S5: the receiver declaration from the Quiet Zone setup. Stored on the arrangement; the old measurement goes
    /// stale by fingerprint.
    func declareReceiverBass(_ receiverBass: ReceiverBass) throws {
        guard var updated = arrangement else { return }
        updated.receiverBass = receiverBass
        try profiles.replaceSelectedSystemArrangement(updated)
        objectWillChange.send()
    }

    /// The user's one action: start the slow fade-in once every check passes. False unless armed.
    @discardableResult
    func requestFeedForwardLive() -> Bool {
        feedForwardArming?.request(quietZone: feedForwardLiveFacts()) ?? false
    }

    func cancelFeedForwardLive() { feedForwardArming?.cancel() }

    func attachAdaptiveLive(_ coordinator: AdaptiveTonalLiveCoordinator?) {
        adaptiveLive = coordinator
        coordinator?.onEvent = { [weak self] kind, message in
            self?.flightRecorder.record(kind, message)
        }
    }
    /// E4 S20 (`e4.earned-cap`): the earned anti-noise cap. Nil with the flag off (or without the
    /// adaptive canceller), in which case the cap is the fixed -40 dBFS as before.
    private(set) var earnedCap: EarnedCapPolicy?

    /// E4 S21: where the speaker's limits come from (measured lower limit and role). Nil leaves the
    /// excursion cap off.
    private var excursionLimitsProvider: (@MainActor () -> ExcursionLimits)?
    private var thermal = ExcursionThermalIntegrator()
    /// E26 S4: the sub-band path watch and the measured summing factor for this arm (flag on, sub in the path).
    private var bassPathWatch: BassPathWatch?
    private var subSummingFactor = 1.0

    func attachExcursionCap(_ provider: (@MainActor () -> ExcursionLimits)?) {
        excursionLimitsProvider = provider
    }

    /// E4 S29 (`e4.overnight`): keeps the Mac awake while armed with overnight on. Nil with the flag
    /// off, in which case nothing is held. The caller reads the flag.
    private var overnightPower: OvernightPowerAssertion?

    /// The user's overnight choice. Never persisted; it only matters while armed.
    @Published var overnightMode = false {
        didSet { syncOvernightPower() }
    }

    var isHoldingOvernightPower: Bool { overnightPower?.isHeld ?? false }

    /// E4 S28: the noise survey the Quiet Zone card shows. Measurement only; never read by the arm path.
    private(set) var noiseSurvey: QuietZoneNoiseSurveyController?

    func attachNoiseSurvey(_ survey: QuietZoneNoiseSurveyController?) {
        noiseSurvey = survey
        objectWillChange.send()
    }

    /// E4 S26a: the virtual-microphone survey and design at the ear. Control plane only; never arms anything.
    private(set) var virtualMic: QuietZoneVirtualMicSurveyController?

    func attachVirtualMicrophone(_ survey: QuietZoneVirtualMicSurveyController?) {
        virtualMic = survey
        survey?.paths = { [weak self] frequency, earID in
            guard let self else { throw ActiveQuietZoneControllerError.acousticModelRequired }
            return try self.surveyPaths(frequencyHz: frequency, earPositionID: earID)
        }
        survey?.candidates = { [weak self] in
            guard let self else { return [] }
            let anchor = self.ambient.selectedModelPosition?.id
            return self.ambient.availableModelPositions
                .filter { $0.id != anchor }
                .map { ($0.id, $0.name) }
        }
        survey?.monitorID = { [weak self] in self?.ambient.selectedModelPosition?.id }
        objectWillChange.send()
    }

    /// E4 G19: keeps the surveys, saved seats and camera placement across launches. Control plane only.
    private(set) var surveyPersistence: QuietZoneSurveyPersistence?

    func attachSurveyPersistence(_ persistence: QuietZoneSurveyPersistence?) {
        surveyPersistence = persistence
        persistence?.attach(to: self)
        objectWillChange.send()
    }

    /// Shows stored surveys and seats whose room measurements are now loaded. Cheap when nothing is waiting.
    func restorePersistedSurveys() {
        surveyPersistence?.restore()
    }

    /// Speaker paths to the monitor microphone (the selected playback model) and to the ear position.
    func surveyPaths(frequencyHz: Double, earPositionID: UUID) throws -> QuietZoneSurveyPaths {
        guard let model = ambient.selectedModelPosition,
              let earPosition = ambient.availableModelPositions.first(where: { $0.id == earPositionID }),
              abs(earPosition.sampleRate - model.sampleRate) < 0.5 else {
            throw ActiveQuietZoneControllerError.acousticModelRequired
        }
        func path(_ position: RoomCorrectionMeasurementPosition, _ channel: RoomCorrectionChannelMeasurement) throws
            -> ActiveQuietZoneComplex {
            try planner.secondaryPath(
                impulseResponse: channel.impulseResponse, frequencyHz: frequencyHz, sampleRate: position.sampleRate)
        }
        return QuietZoneSurveyPaths(
            monitorLeft: try path(model, model.left), monitorRight: try path(model, model.right),
            earLeft: try path(earPosition, earPosition.left), earRight: try path(earPosition, earPosition.right))
    }

    /// E4 S26a: the design for one tone at the ear, or nil to keep the fixed-seat design.
    func virtualEarDesign(
        frequencyHz: Double,
        monitorDisturbance: ActiveQuietZoneComplex,
        monitorLeft: ActiveQuietZoneComplex,
        monitorRight: ActiveQuietZoneComplex,
        bassMode: BassPlantConditioningMode,
        injectionPeakOverride: Double? = nil
    ) throws -> QuietZoneVirtualDesignResult? {
        guard let tone = virtualMic?.earTone(near: frequencyHz) else { return nil }
        return try QuietZoneVirtualDesign.solve(
            planner: planner, tone: tone, frequencyHz: frequencyHz,
            monitorDisturbance: monitorDisturbance, monitorLeft: monitorLeft, monitorRight: monitorRight,
            availableInjectionPeak: injectionPeakOverride ?? availableInjectionPeak, configuration: configuration,
            bassConditioning: bassMode,
            otherSeats: zones?.otherSeatPoints(near: frequencyHz) ?? [])
    }

    /// E4 S27: the zone chooser (fixed seat, follow, two zones). Control plane only; never arms anything.
    private(set) var zones: QuietZoneZoneController?

    /// Zone mode for the earned-cap binding; fixed seat when no chooser is attached.
    var zoneMode: QuietZoneZoneMode { zones?.mode ?? .fixedSeat }

    func attachZones(_ chooser: QuietZoneZoneController?) {
        zones = chooser
        guard let chooser else { objectWillChange.send(); return }
        chooser.firstSurvey = { [weak self] in self?.virtualMic }
        chooser.headFollowReady = { [weak self] in
            guard let follow = self?.virtualMic?.headFollow else { return false }
            return follow.isEnabled && follow.positions.count >= 2
        }
        chooser.surveyedPointIDs = { [weak self] in self?.ambient.availableModelPositions.map(\.id) ?? [] }
        chooser.second.paths = { [weak self] frequency, earID in
            guard let self else { throw ActiveQuietZoneControllerError.acousticModelRequired }
            return try self.surveyPaths(frequencyHz: frequency, earPositionID: earID)
        }
        chooser.second.candidates = { [weak self, weak chooser] in
            guard let self else { return [] }
            let anchor = self.ambient.selectedModelPosition?.id
            let first = chooser?.firstSurvey()?.ear?.id
            return self.ambient.availableModelPositions
                .filter { $0.id != anchor && $0.id != first }
                .map { ($0.id, $0.name) }
        }
        chooser.second.monitorID = { [weak self] in self?.ambient.selectedModelPosition?.id }
        // E4 G21: other seats, surveyed the same way, each a predicted other-seat point in every design.
        chooser.makeOtherSeat = { [weak self, weak chooser] in
            let seat = QuietZoneVirtualMicSurveyController()
            seat.autoUse = true
            seat.paths = { [weak self] frequency, earID in
                guard let self else { throw ActiveQuietZoneControllerError.acousticModelRequired }
                return try self.surveyPaths(frequencyHz: frequency, earPositionID: earID)
            }
            seat.monitorID = { [weak self] in self?.ambient.selectedModelPosition?.id }
            seat.candidates = { [weak self, weak chooser, weak seat] in
                guard let self else { return [] }
                let anchor = self.ambient.selectedModelPosition?.id
                var taken: Set<UUID> = []
                if let first = chooser?.firstSurvey()?.ear?.id { taken.insert(first) }
                if let second = chooser?.second.ear?.id { taken.insert(second) }
                for other in chooser?.otherSeats ?? [] where other !== seat { if let id = other.ear?.id { taken.insert(id) } }
                return self.ambient.availableModelPositions
                    .filter { $0.id != anchor && !taken.contains($0.id) }
                    .map { ($0.id, $0.name) }
            }
            seat.onChanged = { [weak chooser] in chooser?.onOtherSeatsChanged?() }
            return seat
        }
        // Head follow picks the ear tone only in follow mode.
        virtualMic?.headFollowGate = { [weak chooser] in chooser?.mode == .follow }
        // The mode is part of the S20 binding: a change while armed disarms, and the next arm starts at -40 dBFS.
        chooser.onModeChanged = { [weak self] in
            guard let self else { return }
            if self.arm.isArmed {
                self.arm.disarm(.zoneChanged)
                if self.configuration.enabled { self.applyDisarm(.zoneChanged) }
            }
            self.objectWillChange.send()
        }
        objectWillChange.send()
    }

    /// E4 G18: the ears a tone was designed for (both zones, or the one surveyed ear) and the other seats it must not
    /// worsen, as the adaptive worker's seed carries them.
    func adaptiveSeedPoints(near frequencyHz: Double, twoZones: Bool)
        -> (ears: [AdaptiveQuietZoneSeedPoint], limits: [AdaptiveQuietZoneSeedPoint]) {
        func point(_ t: QuietZoneEarTone) -> AdaptiveQuietZoneSeedPoint {
            AdaptiveQuietZoneSeedPoint(ratio: t.ratio, left: t.earLeft, right: t.earRight)
        }
        var ears: [AdaptiveQuietZoneSeedPoint] = []
        if twoZones {
            if let a = zones?.firstTone(near: frequencyHz), let b = zones?.secondTone(near: frequencyHz) { ears = [point(a), point(b)] }
        } else if let ear = virtualMic?.earTone(near: frequencyHz) {
            ears = [point(ear)]
        }
        return (ears, adaptiveLimitSeats(near: frequencyHz))
    }

    /// E4 G18: the other surveyed seats at a tone, which the adaptive weight must not worsen.
    func adaptiveLimitSeats(near frequencyHz: Double) -> [AdaptiveQuietZoneSeedPoint] {
        (zones?.otherSeatPoints(near: frequencyHz) ?? []).map {
            AdaptiveQuietZoneSeedPoint(ratio: $0.ratio, left: $0.left, right: $0.right)
        }
    }

    /// E4 S27: two zones, one complex L/R gain per tone from the 2 x 2 core with the monitor microphone as the S16
    /// other-seat point. Nil keeps the fixed-seat design (not in two-zone mode, tone not surveyed in both zones, bass
    /// path conditioned, or the pair cannot be helped).
    func twoZoneDesign(
        frequencyHz: Double,
        monitorDisturbance: ActiveQuietZoneComplex,
        monitorLeft: ActiveQuietZoneComplex,
        monitorRight: ActiveQuietZoneComplex,
        bassMode: BassPlantConditioningMode,
        injectionPeakOverride: Double? = nil
    ) throws -> QuietZoneZoneSolution? {
        guard let zones, zones.mode == .twoZones, case .free = bassMode,
              let a = zones.firstTone(near: frequencyHz), let b = zones.secondTone(near: frequencyHz) else { return nil }
        let cfg = try configuration.validated()
        let peak = min(
            n60_anc_db_to_linear(cfg.maximumPerSourceTonePeakDBFS),
            n60_anc_db_to_linear(cfg.maximumAggregateSourcePeakDBFS),
            injectionPeakOverride ?? availableInjectionPeak)
        guard peak.isFinite, peak > 0 else { return nil }
        let solution = try QuietZoneTwoZoneSolver(maximumOutputMagnitude: peak).solve(
            zones: [
                QuietZoneZoneTone(uncancelled: a.ratio * monitorDisturbance, leftPath: a.earLeft, rightPath: a.earRight),
                QuietZoneZoneTone(uncancelled: b.ratio * monitorDisturbance, leftPath: b.earLeft, rightPath: b.earRight)
            ],
            others: [QuietZoneZoneTone(
                uncancelled: monitorDisturbance, leftPath: monitorLeft, rightPath: monitorRight)]
                + (zones.otherSeatPoints(near: frequencyHz)).map {
                    QuietZoneZoneTone(uncancelled: $0.ratio * monitorDisturbance, leftPath: $0.left, rightPath: $0.right)
                })
        return solution.rejected ? nil : solution
    }

    func attachOvernightPower(_ assertion: OvernightPowerAssertion?) {
        overnightPower?.release()
        overnightPower = assertion
        syncOvernightPower()
    }

    private func syncOvernightPower() {
        overnightPower?.update(wanted: arm.isArmed && configuration.enabled && overnightMode)
    }

    func attachEarnedCap(_ policy: EarnedCapPolicy?) {
        earnedCap = policy
        policy?.onEvent = { [weak self] kind, message in
            self?.flightRecorder.record(kind, message)
        }
    }

    /// "Anti-noise limit -31 dBFS (earned)" while the earned cap is on; nil otherwise.
    var earnedCapStatus: String? { arm.isArmed ? earnedCap?.statusText : nil }

    private func earnedBinding(_ environment: LiveTreatmentEnvironment) -> EarnedCapBinding? {
        guard let output = environment.outputDeviceUID, let rate = environment.sampleRate else { return nil }
        return EarnedCapBinding(
            outputDeviceUID: output,
            inputDeviceUID: environment.inputDeviceUID ?? "",
            sampleRate: rate,
            zoneMode: zoneMode
        )
    }

    @Published private(set) var lastErrorDescription: String?
    @Published private(set) var spatialCalibration:
        ActiveQuietZoneSpatialCalibration?
    @Published private(set) var spatialReadinessMessage:
        String = "Select a measurement project and at least two included positions."
    @Published private(set) var spatialPredictions:
        [ActiveQuietZoneSpatialSeatPrediction] = []
    @Published private(set) var spatialSurveyActive = false
    @Published private(set) var spatialSurveyProgress = 0
    @Published private(set) var spatialSurveyMessage =
        "Speaker-path positions must be prepared before a live noise survey."
    @Published var requestedSpatialSurveyFrequencyHz: Double = 60
    @Published private(set) var feedForwardCalibration:
        QuietZoneFeedForwardCalibration?
    @Published private(set) var feedForwardBudget:
        QuietZoneFeedForwardBudget = .missing
    @Published private(set) var feedForwardMessage =
        "A low-latency feed-forward path must be calibrated and hardware-verified before ANC can operate."

    private var feedForwardStore: QuietZoneFeedForwardStore {
        QuietZoneFeedForwardStore(roomStore: ambient.projects.store)
    }

    private var spatialStore: ActiveQuietZoneSpatialStore {
        ActiveQuietZoneSpatialStore(
            roomStore: ambient.projects.store
        )
    }

    private struct PersistenceState {
        var candidate: ActiveQuietZoneCandidateTone
        var count: Int
    }

    private enum Stage {
        case observing
        case phaseCalibration(
            target: ActiveQuietZoneRuntimeTarget,
            startRevision: UInt64
        )
        case cancellationProbe(
            target: ActiveQuietZoneRuntimeTarget,
            startRevision: UInt64,
            verificationWindows: Int
        )
        case active(
            target: ActiveQuietZoneRuntimeTarget,
            startRevision: UInt64
        )

        var target: ActiveQuietZoneRuntimeTarget? {
            switch self {
            case .observing:
                return nil
            case .phaseCalibration(let target, _),
                 .cancellationProbe(let target, _, _),
                 .active(let target, _):
                return target
            }
        }
    }

    private struct Evaluation {
        var desiredTarget: ActiveQuietZoneRuntimeTarget
        var telemetry: [ActiveQuietZoneToneTelemetry]
        var decisions: [ActiveQuietZoneVerification.Decision]
    }

    private var armChange: AnyCancellable?

    init(
        engine: AudioIOEngine,
        profiles: ProductProfileController,
        ambient: AmbientCompensationController
    ) {
        self.engine = engine
        self.profiles = profiles
        self.ambient = ambient
        arm.onDisarm = { [weak self] reason in self?.applyDisarm(reason) }
        // E12 S22 (G25): a lost microphone disarms; arming again is the user's own action.
        ambient.onMicrophoneLost = { [weak self] in self?.arm.disarm(.inputLost) }
        armChange = arm.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        // Observers hold self weakly, so a released controller leaves only a no-op closure.
        _ = engine.addTransportTeardownObserver { [weak self] cause in
            self?.arm.transportTornDown(cause)
        }
    }

    deinit {
        task?.cancel()
    }

    func prepareForUse() {
        do {
            try synchronizeSelectedPlaybackSystem()
            refreshSpatialCalibration()
            refreshFeedForwardCalibration()
            if configuration.enabled {
                try start()
            } else {
                status = .observe
                holdReason = .disabled
            }
            lastErrorDescription = nil
        } catch {
            fault(error, reason: .ambientEvidenceUnavailable)
        }
    }

    /// Prepares an Advisor-style diagnostics sidecar. This is NOT a feed-forward
    /// runtime arm operation, and it deliberately creates no fake probe data.
    func prepareFeedForwardPlan() throws {
        guard let project = ambient.projects.project,
              let position = ambient.selectedModelPosition,
              project.playbackSystemID == profiles.selectedSystemProfileID,
              ambient.roomProjectMatchesSelectedMicrophone,
              let stableID = project.microphone?.stableID,
              !stableID.isEmpty
        else { throw QuietZoneFeedForwardError.incompatibleProject }
        let draft = QuietZoneFeedForwardCalibration(
            projectID: project.id,
            playbackSystemID: project.playbackSystemID,
            listenerPositionID: position.id,
            upstreamLabel: "Upstream doorway",
            microphoneStableID: stableID
        )
        try feedForwardStore.save(draft, project: project)
        feedForwardCalibration = draft
        feedForwardBudget = .missing
        feedForwardMessage =
            "Plan saved. Real trigger-synchronized listener → upstream → listener arrivals and a measured ADC/DSP/DAC/seat path are still required."
    }

    func refreshFeedForwardCalibration() {
        guard let project = ambient.projects.project,
              project.playbackSystemID == profiles.selectedSystemProfileID,
              ambient.roomProjectMatchesSelectedMicrophone else {
            feedForwardCalibration = nil
            feedForwardBudget = .missing
            feedForwardMessage = "Choose a matching Room Correction project and microphone."
            return
        }
        do {
            feedForwardCalibration = try feedForwardStore.load(for: project)
            if let calibration = feedForwardCalibration {
                feedForwardBudget = try QuietZoneFeedForwardBudgetAnalyzer()
                    .analyze(calibration, project: project)
                feedForwardMessage = feedForwardBudget.explanation
            } else {
                feedForwardBudget = .missing
                feedForwardMessage = "Create an upstream-reference diagnostic plan to begin."
            }
        } catch {
            feedForwardCalibration = nil
            feedForwardBudget = .missing
            feedForwardMessage = error.localizedDescription
        }
    }

    /// Keep timing capture ingestion explicit and provenance-gated.
    /// No ordinary Room Correction sweep can silently create such records.
    func importMeasuredFeedForwardCalibration(
        _ calibration: QuietZoneFeedForwardCalibration
    ) throws {
        guard let project = ambient.projects.project,
              project.playbackSystemID == profiles.selectedSystemProfileID,
              ambient.roomProjectMatchesSelectedMicrophone
        else { throw QuietZoneFeedForwardError.incompatibleProject }
        let budget = try QuietZoneFeedForwardBudgetAnalyzer()
            .analyze(calibration, project: project)
        try feedForwardStore.save(calibration, project: project)
        feedForwardCalibration = calibration
        feedForwardBudget = budget
        feedForwardMessage = budget.explanation
        // No runtime target, no arm and no change to the active profile.
    }

    /// Saves a draft spatial measurement plan. This does not fabricate the
    /// common-phase disturbance survey required for actual spatial ANC.
    func prepareSpatialPositions() throws {
        guard let project = ambient.projects.project,
              let anchor = ambient.selectedModelPosition,
              project.playbackSystemID == profiles.selectedSystemProfileID,
              ambient.roomProjectMatchesSelectedMicrophone,
              let microphone = project.microphone,
              let uid = microphone.stableID, !uid.isEmpty
        else {
            throw ActiveQuietZoneSpatialError.incompatibleMeasurement
        }
        let included = project.measurements.filter {
            $0.included && $0.weight > 0
        }
        guard (2...5).contains(included.count),
              included.contains(where: { $0.id == anchor.id })
        else {
            throw ActiveQuietZoneSpatialError.insufficientPositions
        }
        let plan = ActiveQuietZoneSpatialCalibration(
            projectID: project.id,
            playbackSystemID: project.playbackSystemID,
            anchorPositionID: anchor.id,
            microphoneStableID: uid,
            microphoneInputChannelIndex: microphone.inputChannelIndex,
            sampleRate: anchor.sampleRate,
            positions: included.map {
                ActiveQuietZoneSpatialPosition(
                    id: $0.id,
                    weight: min(1, max(0.05, $0.weight))
                )
            }
        )
        try spatialStore.save(plan, for: project)
        spatialCalibration = plan
        spatialReadinessMessage =
            "Speaker-path survey ready. A common-phase environmental tone survey and physical multi-seat verification are still required."
    }

    func refreshSpatialCalibration() {
        guard let project = ambient.projects.project,
              project.playbackSystemID == profiles.selectedSystemProfileID else {
            spatialCalibration = nil
            spatialReadinessMessage = "A matching Room Correction project is required."
            return
        }
        do {
            spatialCalibration = try spatialStore.load(for: project)
            if spatialCalibration == nil {
                spatialReadinessMessage = "Configure 2–5 included Room Correction positions and choose the live mic anchor."
            } else if spatialCalibration?.surveys.isEmpty == true {
                spatialReadinessMessage = "Spatial positions saved, but no common-phase disturbance survey is available. Spatial ANC cannot arm."
            } else {
                spatialReadinessMessage = "Coherent survey retained. A spatial candidate still requires a physical probe and measured re-verification."
            }
        } catch {
            spatialCalibration = nil
            spatialReadinessMessage = error.localizedDescription
        }
    }

    private var spatialSurveyOrder: [UUID] {
        guard let calibration = spatialCalibration else { return [] }
        let other = calibration.positions.map(\.id).filter {
            $0 != calibration.anchorPositionID
        }
        let perVisit = [calibration.anchorPositionID] + other
            + [calibration.anchorPositionID]
        return perVisit.flatMap { [$0, $0] }
    }

    var nextSpatialSurveyPositionName: String? {
        guard spatialSurveyActive,
              surveyCaptures.count < spatialSurveyOrder.count,
              let project = ambient.projects.project
        else { return nil }
        let id = spatialSurveyOrder[surveyCaptures.count]
        let name = project.measurements.first(where: {
            $0.id == id
        })?.name ?? "Measured seat"
        return "\(name) · sample \(surveyCaptures.count % 2 + 1) of 2"
    }

    /// A quiet, uninterrupted input session is mandatory. The mic can move,
    /// but the Mac must not play music or antinoise during this phase survey.
    func beginSpatialSurvey() throws {
        guard !configuration.enabled,
              engine.lifecycleState != .running,
              let calibration = spatialCalibration,
              let project = ambient.projects.project,
              calibration.anchorPositionID == ambient.selectedModelPosition?.id,
              ambient.roomProjectMatchesSelectedMicrophone
        else { throw ActiveQuietZoneSpatialError.mismatchedAnchor }
        _ = try calibration.validated(against: project)
        guard (20...150).contains(requestedSpatialSurveyFrequencyHz)
        else { throw ActiveQuietZoneSpatialError.invalidSurvey }
        if let reason = engine.outputGroupClockRefusal { throw ActiveQuietZoneControllerError.independentGroupClocks(reason) }
        try ambient.setQuietZoneObservationDemand(true)
        surveyCaptures = []
        spatialSurveyProgress = 0
        surveyToneHz = requestedSpatialSurveyFrequencyHz
        lastSurveyCaptureRevision = 0
        spatialSurveyActive = true
        spatialSurveyMessage =
            "With playback stopped, keep the external LF tone steady. Move the mic to the displayed position, allow the input window to settle, then capture twice."
    }

    func captureSpatialSurveyWindow() throws {
        guard spatialSurveyActive,
              let calibration = spatialCalibration,
              let project = ambient.projects.project,
              let frequency = surveyToneHz,
              surveyCaptures.count < spatialSurveyOrder.count,
              engine.lifecycleState != .running,
              let observation = ambient.phaseReferencedMicWindow(),
              observation.revision != lastSurveyCaptureRevision,
              abs(observation.sampleRate - calibration.sampleRate) < 0.5
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }

        let closestTone = observation.toneCandidates.min(by: {
            abs($0.frequencyHz - frequency)
                < abs($1.frequencyHz - frequency)
        })
        guard let closestTone,
              abs(closestTone.frequencyHz - frequency) <= 2.0 else {
            throw ActiveQuietZoneSpatialError.inadequatePhaseReference
        }
        let measuredFrequency = try spatialSurveyBuilder
            .refinedToneFrequency(
                samples: observation.samples,
                sampleRate: observation.sampleRate,
                near: closestTone.frequencyHz
            )
        // First capture locks the shared frequency estimate. Later captures
        // must agree independently or the survey cannot be finalized.
        let referenceFrequency = surveyCaptures.isEmpty
            ? measuredFrequency : frequency
        guard abs(measuredFrequency - referenceFrequency)
                <= calibration.settings.maximumFrequencyDriftHz
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
        if surveyCaptures.isEmpty {
            surveyToneHz = referenceFrequency
        }
        let positionID = spatialSurveyOrder[surveyCaptures.count]
        let captured = try spatialSurveyBuilder.capture(
            positionID: positionID,
            epoch: observation.epoch,
            firstSampleIndex: observation.firstSampleIndex,
            samples: observation.samples,
            sampleRate: observation.sampleRate,
            frequencyHz: referenceFrequency,
            detectedFrequencyHz: measuredFrequency,
            tonalProminenceDB: closestTone.prominenceDB,
            stationaryScore: observation.stationarity
        )
        if let first = surveyCaptures.first,
           first.epoch != captured.epoch {
            throw ActiveQuietZoneSpatialError.inadequatePhaseReference
        }
        if let last = surveyCaptures.last,
           captured.firstSampleIndex <= last.firstSampleIndex {
            throw ActiveQuietZoneSpatialError.inadequatePhaseReference
        }
        surveyCaptures.append(captured)
        lastSurveyCaptureRevision = observation.revision
        spatialSurveyProgress = surveyCaptures.count
        if surveyCaptures.count == spatialSurveyOrder.count {
            do {
                let result = try spatialSurveyBuilder.finish(
                    calibration: calibration,
                    captures: surveyCaptures
                )
                var updated = calibration
                updated.surveys.removeAll {
                    abs($0.frequencyHz - result.frequencyHz) < 0.1
                }
                updated.surveys.append(result)
                try spatialStore.save(updated, for: project)
                spatialCalibration = updated
                spatialSurveyMessage =
                    "Phase-closure survey accepted. Return the microphone to the anchor to use physical live verification. Sequential spatial reductions are still predictions until remeasured."
                spatialSurveyActive = false
                surveyToneHz = nil
                surveyCaptures.removeAll()
                try? ambient.setQuietZoneObservationDemand(false)
                refreshSpatialCalibration()
            } catch {
                cancelSpatialSurvey()
                throw error
            }
        }
    }

    func cancelSpatialSurvey() {
        spatialSurveyActive = false
        spatialSurveyProgress = 0
        surveyToneHz = nil
        surveyCaptures.removeAll()
        lastSurveyCaptureRevision = 0
        if !configuration.enabled {
            try? ambient.setQuietZoneObservationDemand(false)
        }
        spatialSurveyMessage =
            "Spatial survey canceled or rejected. No phase coefficients were saved."
    }

    func setSpatialEnabled(_ enabled: Bool) throws {
        guard let project = ambient.projects.project,
              var calibration = spatialCalibration else {
            throw ActiveQuietZoneSpatialError.incompatibleMeasurement
        }
        _ = try calibration.validated(against: project)
        if enabled {
            guard !calibration.surveys.isEmpty else {
                throw ActiveQuietZoneSpatialError.inadequatePhaseReference
            }
        }
        if engine.activeQuietZoneRuntimeTarget.active {
            try engine.clearActiveQuietZoneRuntimeTarget(
                fadeMilliseconds: configuration.faultFadeMilliseconds
            )
        }
        resetRuntimeState()
        calibration.settings.enabled = enabled
        try spatialStore.save(calibration, for: project)
        spatialCalibration = calibration
        spatialPredictions = []
        refreshSpatialCalibration()
    }

    /// The ARM switch. `true` arms (one explicit user action) and starts the ramped-in canceller;
    /// `false` disarms with a ramped stop. The armed state is never persisted.
    /// E26 S7b2 (G17): the output gain (dB) the sub path was measured at; nil when unknown (legacy records).
    var measuredOutputGainDB: Double?
    var currentOutputGainDB: Double { engine.liveTreatmentOutputGainDB }

    /// With the device volume in charge, the anti-noise follows the volume, so arming needs it within the
    /// live-treatment tolerance of the measurement (1 dB). Software volume is out of the anti-noise path.
    static func volumeRefusal(mode: MasterVolumeControlMode, measuredDB: Double?, currentDB: Double) -> String? {
        guard mode == .device, let measuredDB,
              abs(currentDB - measuredDB) > LiveTreatmentSafeguards.outputGainToleranceDB else { return nil }
        return "The volume changed since the measurement. Set it back or measure again."
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if receiverBassUndeclared { throw ActiveQuietZoneControllerError.receiverBassUndeclared }
            // E26 S5: readiness is a precondition only; the Turn On itself is this user action.
            if let why = subAwareReadiness(mode: .tonal).message { throw ActiveQuietZoneControllerError.subAwareRefused(why) }
            if let why = Self.volumeRefusal(
                mode: engine.masterVolumeCapabilities.controlMode, measuredDB: measuredOutputGainDB,
                currentDB: engine.liveTreatmentOutputGainDB) {
                throw ActiveQuietZoneControllerError.subAwareRefused(why)
            }
            // E4 S15: a trip latched in an earlier arm must not keep the new one silent.
            engine.rearmHowlGuard()
            engine.endAuditionForArming()  // E12 S28b2: an open blind comparison ends and restores first
            try arm.arm(environment: liveTreatmentEnvironment())
            flightRecorder.recordArm()
            onSessionEvent?("Quiet Zone armed.")
            armedGeneration = engine.liveTreatmentGeneration
            adaptiveLive?.reset()
            beginSubSafety()
            if let earned = earnedCap {
                let environment = liveTreatmentEnvironment()
                if let binding = earnedBinding(environment) {
                    earned.beginArm(binding: binding, outputGainDB: environment.outputGainDB)
                }
                engine.earnedCapInitialLinear = Float(earned.capLinear)
                // E4 S21: the curve is rebuilt at each arm, so a new Room Correction measurement
                // is picked up by the next arm.
                thermal.reset()
                let curve = excursionLimitsProvider.map { ExcursionCapCurve(limits: sub(limits: $0())) }
                engine.excursionCapCurve = curve
                adaptiveLive?.excursionCurve = curve
            }
            do {
                var updated = configuration
                updated.enabled = true
                try persist(updated)
                syncLowLatencyOutputProfile()
                faultLatched = false
                try start()
                syncOvernightPower()
            } catch {
                arm.disarm(.user)
                overnightPower?.release()
                throw error
            }
        } else {
            arm.disarm(.user)
            if configuration.enabled { applyDisarm(.user) }
        }
    }

    /// E4 S18b: runs the adaptive coordinator for this window. False when it disarmed.
    private func pollAdaptiveLive(_ snapshot: AmbientAnalysisSnapshot, verdict: DoNoHarmVerdict) -> Bool {
        guard let adaptive = adaptiveLive else { return true }
        var rampedIn = false
        if case .active = stage { rampedIn = true }
        let requests = adaptive.poll(AdaptiveTonalLivePollInput(
            now: ProcessInfo.processInfo.systemUptime,
            armed: arm.isArmed,
            controllerGeneration: armedGeneration,
            engineGeneration: engine.liveTreatmentGeneration,
            targetRampedIn: rampedIn,
            hasBaseline: doNoHarm.hasBaseline,
            verdict: verdict,
            measurement: doNoHarm.measure(snapshot, programme: programmeLevels),
            seeds: adaptiveSeeds,
            plannedPeakLinear: availableInjectionPeak,
            earnedCapActive: earnedCap != nil,
            leaseRequired: engine.activeQuietZoneLeaseEnabled,
            leaseRenewed: engine.activeQuietZoneLeaseHealthy
        ))
        if let earned = earnedCap {
            let facts = adaptive.earnedCapFacts
            let measurement = doNoHarm.measure(snapshot, programme: programmeLevels)
            let now = ProcessInfo.processInfo.systemUptime
            var holding = false
            if excursionLimitsProvider != nil {
                holding = thermal.update(now: now, playedPeakLinear: facts.playedPeakLinear * subSummingFactor, nominalCapDBFS: earned.capDBFS)
                earned.setThermalHold(thermal.holdReductionDB)
            }
            earned.poll(EarnedCapPollFacts(
                now: ProcessInfo.processInfo.systemUptime,
                adapting: facts.adapting,
                verdict: verdict,
                measurement: measurement,
                guardOrHold: facts.guardTripped,
                playedPeakLinear: facts.playedPeakLinear,
                moveRecovering: adaptive.isCapRecovering,
                thermalHold: holding
            ))
        }
        if bassPathMoved(adaptive.latestReport.tones) {
            arm.disarm(.bassPathChanged)
            return false
        }
        for request in requests {
            switch request {
            case .beginRebaseline:
                doNoHarm.beginRebaseline()
            case .disarm(let reason):
                arm.disarm(reason)
                return false
            }
        }
        return true
    }

    /// Environment the arm switch guards; observed with each controller poll.
    private func liveTreatmentEnvironment() -> LiveTreatmentEnvironment {
        var level: Double?
        let revision = ambient.analysisRevision
        if revision != lastMicrophoneRevision {
            lastMicrophoneRevision = revision
            level = ambient.latestAnalysis?.microphoneLevelDBFS
        }
        return LiveTreatmentEnvironment(
            outputDeviceUID: engine.routeConfiguration.selectedOutputUID,
            sampleRate: engine.liveTreatmentSampleRate,
            engineRunning: engine.lifecycleState == .running,
            inputAvailable: ambient.monitorStatus != .failed,
            microphoneLevelDBFS: level,
            inputDeviceUID: ambient.selectedInputDeviceUID,
            outputGainDB: engine.liveTreatmentOutputGainDB,
            microphoneSignalFault: ambient.microphoneSignalFault,
            howlGuardTripCount: engine.liveTreatmentHowlTripCount,
            bassPathFingerprint: bassConditioningActive ? ancBassPathState.fingerprint.value : nil,
            outputIsWireless: WirelessOutputPolicy.applies(
                engine.selectedOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)),
            outputGroupClockRefusal: engine.outputGroupClockRefusal
        )
    }

    /// Called once per armed-to-disarmed transition: ramps the anti-noise out and returns the
    /// controller to the disabled state. The persisted configuration is already disabled.
    private func applyDisarm(_ reason: LiveTreatmentDisarmReason) {
        overnightPower?.release()
        flightRecorder.recordDisarm(reason)
        onSessionEvent?(reason == .instabilityTrip || reason == .seatRegression || reason == .treatmentFault
            ? "Quiet Zone safety check tripped: \(SafetyFlightRecorder.explanation(for: reason))"
            : "Quiet Zone turned off: \(SafetyFlightRecorder.explanation(for: reason))")
        compareHeld = false
        comparePaused = false
        feedForwardArming?.setComparePaused(false)
        adaptiveLive?.reset()
        earnedCap?.noteDisarm(reason)
        engine.earnedCapInitialLinear = 0
        engine.excursionCapCurve = nil
        adaptiveLive?.excursionCurve = nil
        thermal.reset()
        bassPathWatch = nil
        subSummingFactor = 1
        // Revoke the engine arm token first: nothing built under this arm can play again.
        armedGeneration = nil
        engine.revokeLiveTreatmentArm()
        var updated = configuration
        updated.enabled = false
        configuration = updated
        syncLowLatencyOutputProfile()
        stop(fadeMilliseconds: LiveTreatmentSafeguards.rampMilliseconds(for: reason))
        if let message = reason.message { lastErrorDescription = message }
    }

    /// E4 S7: while armed, Quiet Zone uses the lowest-latency output buffer; disarming
    /// restores it. Always on (the former feature flag is gone).
    private func syncLowLatencyOutputProfile() {
        engine.setLowLatencyOutputProfile(configuration.enabled)
    }

    /// Arm ramp: never shorter than the always-on start ramp.
    private var startRampMilliseconds: Double {
        max(configuration.armRampMilliseconds, LiveTreatmentSafeguards.startRampMilliseconds)
    }

    func replaceConfiguration(
        _ rawConfiguration: ActiveQuietZoneConfiguration
    ) throws {
        var validated = try rawConfiguration.validated()
        // Only the ARM switch can turn live output on.
        validated.enabled = arm.isArmed
        if engine.activeQuietZoneRuntimeTarget.active {
            try engine.clearActiveQuietZoneRuntimeTarget(
                fadeMilliseconds:
                    configuration.faultFadeMilliseconds
            )
        }
        try persist(validated)
        resetRuntimeState()
        if validated.enabled {
            try start()
        } else {
            stop()
        }
    }

    func start() throws {
        try synchronizeSelectedPlaybackSystem()
        guard configuration.enabled else { return }
        if let reason = engine.outputGroupClockRefusal { throw ActiveQuietZoneControllerError.independentGroupClocks(reason) }

        try ambient.setQuietZoneObservationDemand(true)
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds:
                        ActiveQuietZoneController
                            .pollIntervalNanoseconds
                )
                guard !Task.isCancelled else { break }
                await self?.pollOnce()
            }
        }
        if engine.lifecycleState == .running,
           engine.activeQuietZoneRuntimeAvailable {
            status = .observe
            holdReason = nil
        } else {
            status = .hold
            holdReason = .unsupportedRoute
        }
        lastErrorDescription = nil
    }

    func stop(fadeMilliseconds: Double? = nil) {
        compareHeld = false
        comparePaused = false
        feedForwardArming?.setComparePaused(false)
        overnightPower?.release()
        // E4 S25: feed-forward live output never outlives the Quiet Zone session.
        feedForwardArming?.quietZoneStopped()
        if spatialSurveyActive { cancelSpatialSurvey() }
        task?.cancel()
        task = nil
        try? engine.clearActiveQuietZoneRuntimeTarget(
            fadeMilliseconds:
                fadeMilliseconds
                ?? configuration.faultFadeMilliseconds
        )
        try? ambient.setQuietZoneObservationDemand(false)
        resetRuntimeState()
        status = .observe
        holdReason = .disabled
        lastErrorDescription = nil
    }

    func pollNowForTesting() async {
        await pollOnce()
    }

    private func pollOnce() async {
        restorePersistedSurveys()
        do {
            try synchronizeSelectedPlaybackSystem()
            guard configuration.enabled else { return }
            let environment = liveTreatmentEnvironment()
            earnedCap?.observe(binding: earnedBinding(environment), outputGainDB: environment.outputGainDB)
            arm.observe(environment)
            guard arm.isArmed, configuration.enabled else { return }
            feedForwardArming?.poll(quietZone: feedForwardLiveFacts())
            guard !faultLatched else { return }

            // E12 S20: while a compare is held the output is faded out and nothing else runs; on release the
            // canceller restarts its observation, which ramps back in exactly as after a fresh arm.
            if compareHeld {
                if !comparePaused {
                    try? engine.clearActiveQuietZoneRuntimeTarget(fadeMilliseconds: configuration.faultFadeMilliseconds)
                    comparePaused = true
                }
                return
            }
            if comparePaused {
                comparePaused = false
                resetRuntimeState()
            }

            guard engine.lifecycleState == .running,
                  engine.activeQuietZoneRuntimeAvailable else {
                hold(.unsupportedRoute)
                return
            }

            availableInjectionPeak =
                LiveTreatmentSafeguards.limitedInjectionPeak(
                    try planner.availableInjectionPeak(
                        headroomAttenuationDB:
                            engine.gainConfiguration
                                .headroomAttenuationDB,
                        ambientLevelRecoveryDB:
                            ambient.appliedTarget.levelDB,
                        configuration: configuration
                    ),
                    capDBFS: earnedCap?.effectiveCapDBFS ?? LiveTreatmentSafeguards.defaultPeakCapDBFS
                )
            guard availableInjectionPeak > 1.0e-7 else {
                hold(.insufficientOutputHeadroom)
                return
            }

            let revision = ambient.analysisRevision
            guard revision != 0,
                  revision != lastAnalysisRevision,
                  let detailed =
                    ambient.latestDetailedAnalysis else {
                return
            }
            lastAnalysisRevision = revision

            let snapshot = detailed.snapshot
            // E4 S16: the seat microphone is the judge. Runs before the trust checks so an
            // unstable-looking window cannot hide a regression.
            var verdict: DoNoHarmVerdict = .baselining
            var isObserving = false
            if case .observing = stage { isObserving = true }
            let rebaselining = adaptiveLive?.isRebaselining == true
            if (isObserving || rebaselining), !doNoHarm.hasBaseline {
                doNoHarm.captureBaseline(snapshot)
            } else {
                verdict = doNoHarm.evaluate(snapshot, now: Date(), programme: programmeLevels)
                lastDoNoHarmVerdict = verdict
                if case .harm = verdict {
                    verifiedReadout = nil
                    arm.reportSeatRegression()
                    return
                }
            }
            verifiedReadout = doNoHarm.readout
            if let readout = verifiedReadout { flightRecorder.record(.verifier, "Verified: \(readout)") }
            if !pollAdaptiveLive(snapshot, verdict: verdict) { return }
            guard trusted(snapshot) else {
                hold(
                    snapshot.separationMode
                        == .playbackModelUnavailable
                        ? .playbackSeparationUntrusted
                        : .noiseNotStationary
                )
                return
            }

            switch stage {
            case .observing:
                try observeForEligibility(
                    detailed: detailed,
                    revision: revision
                )

            case .phaseCalibration(
                let target,
                let startRevision
            ):
                guard runtimeStillOwns(target) else {
                    throw ActiveQuietZoneControllerError
                        .runtimeTargetLost
                }
                if revision - startRevision
                    >= UInt64(settleWindows) {
                    let evaluation = try evaluate(
                        scheduledTarget: target,
                        detailed: detailed
                    )
                    let probe = try probeTarget(
                        from: evaluation.desiredTarget
                    )
                    try engine
                        .replaceActiveQuietZoneRuntimeTarget(
                            probe
                        )
                    stage = .cancellationProbe(
                        target: probe,
                        startRevision: revision,
                        verificationWindows: 0
                    )
                    toneTelemetry = evaluation.telemetry
                    status = .probing
                    holdReason = .verificationPending
                }

            case .cancellationProbe(
                let target,
                let startRevision,
                let verificationWindows
            ):
                guard runtimeStillOwns(target) else {
                    throw ActiveQuietZoneControllerError
                        .runtimeTargetLost
                }
                guard revision - startRevision
                    >= UInt64(settleWindows) else {
                    return
                }

                let evaluation = try evaluate(
                    scheduledTarget: target,
                    detailed: detailed
                )
                toneTelemetry = evaluation.telemetry

                if evaluation.decisions.contains(
                    .faultRegression
                ) || evaluation.decisions.contains(.invalid) {
                    fault(
                        ActiveQuietZoneControllerError
                            .verificationRegression,
                        reason: .verificationRegression
                    )
                    return
                }

                if evaluation.decisions.allSatisfy({
                    $0 == .accept
                }) {
                    try engine
                        .replaceActiveQuietZoneRuntimeTarget(
                            evaluation.desiredTarget
                        )
                    stage = .active(
                        target: evaluation.desiredTarget,
                        startRevision: revision
                    )
                    weakActiveWindows = 0
                    status = .cancelling
                    holdReason = nil
                    return
                }

                let nextCount = verificationWindows + 1
                if nextCount
                    >= Self.maximumProbeVerificationWindows {
                    hold(.verificationPending)
                    return
                }

                // Rephase the same bounded probe only while physical evidence is
                // non-regressive. It cannot increase beyond probe amplitude.
                let refreshedProbe = try probeTarget(
                    from: evaluation.desiredTarget
                )
                try engine
                    .replaceActiveQuietZoneRuntimeTarget(
                        refreshedProbe
                    )
                stage = .cancellationProbe(
                    target: refreshedProbe,
                    startRevision: revision,
                    verificationWindows: nextCount
                )
                status = .probing
                holdReason = .verificationPending

            case .active(
                let target,
                let startRevision
            ):
                guard runtimeStillOwns(target) else {
                    throw ActiveQuietZoneControllerError
                        .runtimeTargetLost
                }
                guard revision - startRevision
                    >= UInt64(settleWindows) else {
                    return
                }

                let evaluation = try evaluate(
                    scheduledTarget: target,
                    detailed: detailed
                )
                toneTelemetry = evaluation.telemetry

                if evaluation.decisions.contains(
                    .faultRegression
                ) || evaluation.decisions.contains(.invalid) {
                    fault(
                        ActiveQuietZoneControllerError
                            .runtimeTargetLost,
                        reason: .protectionActive
                    )
                    return
                }

                if evaluation.decisions.allSatisfy({
                    $0 == .accept
                }) {
                    // A fresh measured improvement authorizes the next bounded
                    // coefficient update. No successful measurement, no gain-up.
                    try engine
                        .replaceActiveQuietZoneRuntimeTarget(
                            evaluation.desiredTarget
                        )
                    stage = .active(
                        target: evaluation.desiredTarget,
                        startRevision: revision
                    )
                    weakActiveWindows = 0
                    status = .cancelling
                    holdReason = nil
                } else {
                    weakActiveWindows += 1
                    if weakActiveWindows
                        >= Self.maximumWeakActiveWindows {
                        hold(.verificationPending)
                    }
                }
            }
        } catch {
            fault(
                error,
                reason: .ambientEvidenceUnavailable
            )
        }
    }

    private func observeForEligibility(
        detailed: AmbientAnalysisDetailedResult,
        revision: UInt64
    ) throws {
        guard let position = ambient.selectedModelPosition else {
            hold(.acousticModelRequired)
            return
        }
        if spatialCalibration?.settings.enabled == true {
            guard let calibration = spatialCalibration,
                  let project = ambient.projects.project,
                  calibration.projectID == project.id,
                  calibration.playbackSystemID
                    == profiles.selectedSystemProfileID,
                  calibration.anchorPositionID == position.id,
                  ambient.roomProjectMatchesSelectedMicrophone,
                  (try? calibration.validated(against: project)) != nil,
                  calibration.surveys.contains(where: {
                      let age = Date().timeIntervalSince(
                          $0.capturedAt
                      )
                      return age >= 0 && age < 1800
                          && $0.commonPhaseReferenceValidated
                  })
            else {
                hold(.phaseReferenceUnavailable)
                return
            }
        }
        guard abs(
            position.sampleRate
                - detailed.snapshot.sampleRate
        ) < 0.5 else {
            throw ActiveQuietZoneControllerError
                .acousticModelSampleRateMismatch(
                    measurement: position.sampleRate,
                    analysis: detailed.snapshot.sampleRate
                )
        }

        let eligible = try planner.eligibleTones(
            snapshot: detailed.snapshot,
            allowMicrophoneOnly: true,
            configuration: configuration
        )
        guard !eligible.isEmpty else {
            persistence.removeAll()
            status = .observe
            holdReason = .noEligibleTone
            controlledFrequenciesHz = []
            toneTelemetry = []
            return
        }

        let stable = updatePersistence(eligible)
        guard !stable.isEmpty else {
            status = .eligible
            holdReason = .toneNotPersistent
            return
        }

        let target = try phaseCalibrationTarget(
            candidates: stable
        )
        try engine.replaceActiveQuietZoneRuntimeTarget(
            target
        )
        engine.setActiveQuietZoneReferenceDemand(true)
        engine.discardActiveQuietZoneReferenceFrames()

        controlledFrequenciesHz =
            target.tones.map(\.frequencyHz)
        stage = .phaseCalibration(
            target: target,
            startRevision: revision
        )
        status = .probing
        holdReason = .verificationPending
    }

    private func updatePersistence(
        _ candidates: [ActiveQuietZoneCandidateTone]
    ) -> [ActiveQuietZoneCandidateTone] {
        var unused = persistence
        var updated: [PersistenceState] = []

        for candidate in candidates {
            if let index = unused.indices.min(by: {
                abs(
                    unused[$0].candidate.frequencyHz
                        - candidate.frequencyHz
                )
                < abs(
                    unused[$1].candidate.frequencyHz
                        - candidate.frequencyHz
                )
            }),
               abs(
                    unused[index].candidate.frequencyHz
                        - candidate.frequencyHz
               ) <= configuration.stableFrequencyToleranceHz {
                let old = unused.remove(at: index)
                updated.append(
                    PersistenceState(
                        candidate: candidate,
                        count: old.count + 1
                    )
                )
            } else {
                updated.append(
                    PersistenceState(
                        candidate: candidate,
                        count: 1
                    )
                )
            }
        }

        persistence = updated
        return updated
            .filter {
                $0.count >= configuration.requiredStableWindows
            }
            .map(\.candidate)
            .sorted { $0.levelDBFS > $1.levelDBFS }
            .prefix(configuration.maximumToneCount)
            .map { $0 }
            .sorted { $0.frequencyHz < $1.frequencyHz }
    }

    private func phaseCalibrationTarget(
        candidates: [ActiveQuietZoneCandidateTone]
    ) throws -> ActiveQuietZoneRuntimeTarget {
        // The ambient FFT peak is a coarse bin center. A validated PR95
        // survey provides the finer stationary oscillator frequency. Choose
        // only one spatial tone so the per-seat predictions correspond to
        // the eventual PR90 aggregate headroom-limited output.
        let selected: [ActiveQuietZoneCandidateTone]
        if let calibration = spatialCalibration,
           calibration.settings.enabled {
            let matching = candidates.compactMap {
                candidate -> (
                    ActiveQuietZoneCandidateTone,
                    ActiveQuietZoneSpatialToneSurvey
                )? in
                guard let survey = calibration.surveys.first(where: {
                    abs($0.frequencyHz - candidate.frequencyHz) <= 2.0
                        && Date().timeIntervalSince($0.capturedAt) >= 0
                        && Date().timeIntervalSince($0.capturedAt) < 1800
                        && (try? calibration.validatedSurvey(
                            for: $0.frequencyHz
                        )) != nil
                }) else {
                    return nil
                }
                return (candidate, survey)
            }
            guard let match = matching.max(by: {
                $0.0.levelDBFS < $1.0.levelDBFS
            }) else {
                throw ActiveQuietZoneSpatialError.inadequatePhaseReference
            }
            let (candidate, survey) = match
            selected = [
                ActiveQuietZoneCandidateTone(
                    frequencyHz: survey.frequencyHz,
                    levelDBFS: candidate.levelDBFS,
                    prominenceDB: candidate.prominenceDB
                )
            ]
        } else {
            selected = candidates
        }
        let probePeak = n60_anc_db_to_linear(configuration.probePeakDBFS)
        let count = max(selected.count, 1)
        let aggregateShare =
            availableInjectionPeak / Double(count) * 0.75
        let amplitude = min(probePeak, aggregateShare)
        guard amplitude > 1.0e-8 else {
            throw ActiveQuietZoneError
                .insufficientOutputHeadroom
        }

        let target = ActiveQuietZoneRuntimeTarget(
            tones: selected.map {
                ActiveQuietZoneRuntimeTone(
                    frequencyHz: $0.frequencyHz,
                    leftOutput: ActiveQuietZoneComplex(
                        real: amplitude,
                        imaginary: 0
                    ),
                    rightOutput: .zero
                )
            },
            transitionMilliseconds:
                startRampMilliseconds,
            armGeneration: armedGeneration
        )
        return try target.validated(
            configuration: configuration
        )
    }

    private func probeTarget(
        from fullTarget: ActiveQuietZoneRuntimeTarget
    ) throws -> ActiveQuietZoneRuntimeTarget {
        let probeMaximum = n60_anc_db_to_linear(configuration.probePeakDBFS)
        let largestTone = fullTarget.tones.reduce(0.0) {
            max(
                $0,
                max(
                    $1.leftOutput.magnitude,
                    $1.rightOutput.magnitude
                )
            )
        }
        let aggregate = fullTarget.maximumSourceMagnitude
        let scale = min(
            1,
            probeMaximum / max(largestTone, 1.0e-15),
            availableInjectionPeak / max(aggregate, 1.0e-15)
        )

        let target = ActiveQuietZoneRuntimeTarget(
            tones: fullTarget.tones.map {
                ActiveQuietZoneRuntimeTone(
                    frequencyHz: $0.frequencyHz,
                    leftOutput: $0.leftOutput * scale,
                    rightOutput: $0.rightOutput * scale
                )
            },
            transitionMilliseconds:
                startRampMilliseconds,
            armGeneration: armedGeneration
        )
        return try target.validated(
            configuration: configuration
        )
    }

    /// E26 S6c/S7 (G12): the treatment for one tone of the sub-aware multi-seat design. `.free` when the flag or a sub is
    /// off. Otherwise a fresh single-seat bass measurement is required, then the stricter of the seat plant and the
    /// single-seat plant decides. Split out of `evaluate` so the controller branch is testable with fakes.
    func spatialBassMode(
        calibration: ActiveQuietZoneSpatialCalibration, project: RoomCorrectionProject, frequencyHz: Double
    ) throws -> BassPlantConditioningMode {
        guard bassConditioningActive else { return .free }
        guard case .fresh = ancBassPathState.freshness(of: bassPlantFingerprint), !bassPlantMap.isEmpty else {
            throw ActiveQuietZoneControllerError.subAwareRefused(SubAwareAncReadiness.plantMissingMessage)
        }
        let seatPlant = try spatialPlanner.bassConditioning(
            calibration: calibration, project: project, frequencyHz: frequencyHz)
        return BassPlantConditioning.stricter(seatPlant.mode, bassPlantMap.mode(atHz: frequencyHz))
    }

    /// E4 G23 test seam: runs `evaluate` with an injected analysis and injection headroom and returns its telemetry.
    /// `evaluate` publishes `adaptiveSeeds` exactly as the live poll does; nothing else is bypassed.
    func evaluateForTesting(
        scheduledTarget: ActiveQuietZoneRuntimeTarget,
        detailed: AmbientAnalysisDetailedResult,
        availableInjectionPeak peak: Double
    ) throws -> [ActiveQuietZoneToneTelemetry] {
        availableInjectionPeak = peak
        return try evaluate(scheduledTarget: scheduledTarget, detailed: detailed).telemetry
    }

    private func evaluate(
        scheduledTarget: ActiveQuietZoneRuntimeTarget,
        detailed: AmbientAnalysisDetailedResult
    ) throws -> Evaluation {
        guard let model = ambient.selectedModelPosition else {
            throw ActiveQuietZoneControllerError
                .acousticModelRequired
        }
        guard abs(model.sampleRate - detailed.snapshot.sampleRate) < 0.5 else {
            throw ActiveQuietZoneControllerError
                .acousticModelSampleRateMismatch(
                    measurement: model.sampleRate,
                    analysis: detailed.snapshot.sampleRate
                )
        }
        guard let reference =
                ambient
                    .quietZoneReferenceAlignedToLatestAnalysis(),
              reference.left.count
                == detailed.separatedResidualSamples.count,
              reference.right.count
                == detailed.separatedResidualSamples.count else {
            throw ActiveQuietZoneControllerError
                .ambientSensorUnavailable
        }

        let sampleRate = detailed.snapshot.sampleRate
        let spatial = spatialCalibration?.settings.enabled == true
        if spatial {
            guard let calibration = spatialCalibration,
                  let project = ambient.projects.project,
                  calibration.projectID == project.id,
                  calibration.playbackSystemID == profiles.selectedSystemProfileID,
                  calibration.anchorPositionID == model.id,
                  ambient.roomProjectMatchesSelectedMicrophone
            else { throw ActiveQuietZoneSpatialError.mismatchedAnchor }
            _ = try calibration.validated(against: project)
        }
        var desiredTones: [ActiveQuietZoneRuntimeTone] = []
        var latestSpatialPredictions:
            [ActiveQuietZoneSpatialSeatPrediction] = []
        var telemetry: [ActiveQuietZoneToneTelemetry] = []
        var seeds: [AdaptiveQuietZoneSeed] = []
        var surveyWindow: [Double: ActiveQuietZoneComplex] = [:]
        var decisions:
            [ActiveQuietZoneVerification.Decision] = []

        for scheduled in scheduledTarget.tones {
            let frequency = scheduled.frequencyHz
            let leftReference = try planner.tonePhasor(
                samples: reference.left,
                frequencyHz: frequency,
                sampleRate: sampleRate
            )
            let rightReference = try planner.tonePhasor(
                samples: reference.right,
                frequencyHz: frequency,
                sampleRate: sampleRate
            )

            let basis: ActiveQuietZoneComplex
            if scheduled.leftOutput.magnitude
                    >= scheduled.rightOutput.magnitude,
               scheduled.leftOutput.magnitude > 1.0e-8,
               leftReference.magnitude > 1.0e-8 {
                basis = try planner.oscillatorPhaseBasis(
                    observedSourcePhasor: leftReference,
                    scheduledCoefficient:
                        scheduled.leftOutput
                )
            } else if scheduled.rightOutput.magnitude > 1.0e-8,
                      rightReference.magnitude > 1.0e-8 {
                basis = try planner.oscillatorPhaseBasis(
                    observedSourcePhasor: rightReference,
                    scheduledCoefficient:
                        scheduled.rightOutput
                )
            } else {
                throw ActiveQuietZoneControllerError
                    .phaseReferenceUnavailable(frequency)
            }

            let errorPhasor = try planner.tonePhasor(
                samples: detailed.separatedResidualSamples,
                frequencyHz: frequency,
                sampleRate: sampleRate
            )
            let leftPath = try planner.secondaryPath(
                impulseResponse: model.left.impulseResponse,
                frequencyHz: frequency,
                sampleRate: sampleRate
            )
            let rightPath = try planner.secondaryPath(
                impulseResponse: model.right.impulseResponse,
                frequencyHz: frequency,
                sampleRate: sampleRate
            )

            let disturbance =
                errorPhasor
                - leftPath * leftReference
                - rightPath * rightReference
            // E4 S26a: the survey reads the uncancelled monitor noise against the locked oscillator.
            if virtualMic?.isCapturing == true || zones?.second.isCapturing == true {
                surveyWindow[frequency] = try planner.runtimeCoefficient(
                    sourcePhasorInMicrophoneBasis: disturbance, oscillatorPhaseBasis: basis)
            }
            let outputLeft: ActiveQuietZoneComplex
            let outputRight: ActiveQuietZoneComplex
            let predictedDB: Double
            var bassMode = BassPlantConditioningMode.free
            var seedEars: [AdaptiveQuietZoneSeedPoint] = []
            var seedLimits: [AdaptiveQuietZoneSeedPoint] = []
            if spatial {
                guard let calibration = spatialCalibration,
                      let project = ambient.projects.project,
                      let survey = try? calibration.validatedSurvey(
                        for: frequency
                      ),
                      Date().timeIntervalSince(survey.capturedAt) < 1800,
                      Date().timeIntervalSince(survey.capturedAt) >= 0
                else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
                bassMode = try spatialBassMode(calibration: calibration, project: project, frequencyHz: frequency)
                let candidate = try spatialPlanner.solve(
                    calibration: calibration,
                    project: project,
                    frequencyHz: frequency,
                    liveAnchorDisturbance: disturbance,
                    availableInjectionPeak: availableInjectionPeak,
                    quietZoneConfiguration: configuration,
                    bassConditioning: bassMode
                )
                outputLeft = candidate.leftOutput
                outputRight = candidate.rightOutput
                predictedDB = candidate.weightedReductionDB
                latestSpatialPredictions = candidate.predictions
            } else {
                if bassConditioningActive {
                    // E26 S5: a missing plant is a refusal, never the free solve.
                    guard let measured = bassPlantMap.conditioning(atHz: frequency) else {
                        throw ActiveQuietZoneControllerError.subAwareRefused(SubAwareAncReadiness.plantMissingMessage)
                    }
                    bassMode = measured.mode
                }
                // E4 S27: two zones solve both ears at once, with the monitor microphone as the other-seat point.
                if let two = try twoZoneDesign(
                    frequencyHz: frequency, monitorDisturbance: disturbance,
                    monitorLeft: leftPath, monitorRight: rightPath, bassMode: bassMode) {
                    (seedEars, seedLimits) = adaptiveSeedPoints(near: frequency, twoZones: true)
                    outputLeft = two.left
                    outputRight = two.right
                    predictedDB = two.zones.map(\.reductionDB).min() ?? 0
                } else
                // E4 S26a: a surveyed ear position designs at the ear; the monitor microphone stays the judge.
                if let virtual = try virtualEarDesign(
                    frequencyHz: frequency, monitorDisturbance: disturbance,
                    monitorLeft: leftPath, monitorRight: rightPath, bassMode: bassMode) {
                    (seedEars, seedLimits) = adaptiveSeedPoints(near: frequency, twoZones: false)
                    outputLeft = virtual.left
                    outputRight = virtual.right
                    predictedDB = virtual.predictedReductionAtEarDB
                } else {
                let solution = try planner.solveStereo(
                    frequencyHz: frequency,
                    disturbance: disturbance,
                    leftSecondaryPath: leftPath,
                    rightSecondaryPath: rightPath,
                    availableInjectionPeak:
                        availableInjectionPeak,
                    configuration: configuration,
                    bassConditioning: bassMode
                )
                outputLeft = solution.leftOutput
                outputRight = solution.rightOutput
                predictedDB = solution.predictedReductionDB
                }
            }

            let desiredLeft =
                try planner.runtimeCoefficient(
                    sourcePhasorInMicrophoneBasis:
                        outputLeft,
                    oscillatorPhaseBasis: basis
                )
            let desiredRight =
                try planner.runtimeCoefficient(
                    sourcePhasorInMicrophoneBasis:
                        outputRight,
                    oscillatorPhaseBasis: basis
                )
            desiredTones.append(
                ActiveQuietZoneRuntimeTone(
                    frequencyHz: frequency,
                    leftOutput: desiredLeft,
                    rightOutput: desiredRight
                )
            )
            seeds.append(
                AdaptiveQuietZoneSeed(
                    frequencyHz: frequency,
                    leftPath: leftPath,
                    rightPath: rightPath,
                    leftOutput: outputLeft,
                    rightOutput: outputRight,
                    bassMode: bassMode,
                    ears: seedEars,
                    limitSeats: seedLimits
                )
            )

            let verification = try planner.verify(
                beforeLevelDBFS:
                    disturbance.magnitudeDB,
                afterLevelDBFS:
                    errorPhasor.magnitudeDB,
                configuration: configuration
            )
            decisions.append(verification.decision)
            telemetry.append(
                ActiveQuietZoneToneTelemetry(
                    frequencyHz: frequency,
                    disturbanceLevelDBFS:
                        disturbance.magnitudeDB,
                    residualLevelDBFS:
                        errorPhasor.magnitudeDB,
                    measuredReductionDB:
                        verification.measuredReductionDB,
                    predictedReductionDB:
                        predictedDB,
                    leftSourceLevelDBFS:
                        desiredLeft.magnitudeDB,
                    rightSourceLevelDBFS:
                        desiredRight.magnitudeDB
                )
            )
        }

        spatialPredictions = latestSpatialPredictions
        // E4 G18: a tone designed at an ear carries its ears and limit seats, so the worker adapts on the ear error.
        adaptiveSeeds = seeds
        if virtualMic?.isCapturing == true { virtualMic?.ingestWindow(surveyWindow) }
        if zones?.second.isCapturing == true { zones?.second.ingestWindow(surveyWindow) }
        let desired = try aggregateLimitedTarget(
            tones: desiredTones
        )
        return Evaluation(
            desiredTarget: desired,
            telemetry: telemetry,
            decisions: decisions
        )
    }

    private func aggregateLimitedTarget(
        tones: [ActiveQuietZoneRuntimeTone]
    ) throws -> ActiveQuietZoneRuntimeTarget {
        // E21 S15 part 3l: the aggregate sums and 10^(dB / 20) run in the core (maths only; limits unchanged).
        let aggregate = n60_aqz_maximum_source_magnitude(
            tones.map(\.leftOutput.core), tones.map(\.rightOutput.core), UInt32(tones.count))
        let hardAggregate = n60_anc_db_to_linear(configuration.maximumAggregateSourcePeakDBFS)
        let permitted = min(
            hardAggregate,
            availableInjectionPeak
        )
        let scale =
            aggregate > permitted && aggregate > 0
                ? permitted / aggregate
                : 1

        let target = ActiveQuietZoneRuntimeTarget(
            tones: tones.map {
                ActiveQuietZoneRuntimeTone(
                    frequencyHz: $0.frequencyHz,
                    leftOutput: $0.leftOutput * scale,
                    rightOutput: $0.rightOutput * scale
                )
            },
            transitionMilliseconds:
                startRampMilliseconds,
            armGeneration: armedGeneration
        )
        return try target.validated(
            configuration: configuration
        )
    }

    private func trusted(
        _ snapshot: AmbientAnalysisSnapshot
    ) -> Bool {
        guard snapshot.stationarityScore
                >= configuration.minimumStationarity,
              snapshot.character != .nonstationary else {
            return false
        }
        switch snapshot.separationMode {
        case .modeledPlaybackSubtraction:
            return snapshot.separationConfidence
                >= configuration.minimumSeparationConfidence
        case .microphoneOnly:
            return true
        case .playbackModelUnavailable:
            return false
        }
    }

    private var settleWindows: Int {
        max(
            3,
            Int(
                ceil(
                    startRampMilliseconds
                        / 250.0
                )
            ) + 2
        )
    }

    private func runtimeStillOwns(
        _ target: ActiveQuietZoneRuntimeTarget
    ) -> Bool {
        let actual = engine.activeQuietZoneRuntimeTarget
        return actual.active
            && actual.sameFrequencies(as: target)
    }

    private func persist(
        _ rawConfiguration: ActiveQuietZoneConfiguration
    ) throws {
        guard profiles.selectedSystemProfileID != nil else {
            throw ActiveQuietZoneControllerError
                .playbackSystemRequired
        }
        let validated = try rawConfiguration.validated()
        // The armed state is never persisted as on.
        var stored = validated
        stored.enabled = false
        try profiles.replaceSelectedSystemActiveQuietZone(
            stored
        )
        configuration = validated
        activeSystemID = profiles.selectedSystemProfileID
        lastErrorDescription = nil
    }

    private func synchronizeSelectedPlaybackSystem() throws {
        guard let systemID = profiles.selectedSystemProfileID else {
            throw ActiveQuietZoneControllerError
                .playbackSystemRequired
        }
        guard activeSystemID != systemID else { return }

        arm.disarm(.outputDeviceChanged)
        if engine.activeQuietZoneRuntimeTarget.active {
            try? engine.clearActiveQuietZoneRuntimeTarget(
                fadeMilliseconds:
                    configuration.faultFadeMilliseconds
            )
        }
        try? ambient.setQuietZoneObservationDemand(false)
        resetRuntimeState()
        configuration =
            profiles.selectedSystemProfile?.state
                .activeQuietZone
            ?? ActiveQuietZoneConfiguration()
        _ = try configuration.validated()
        // Armed state is never restored: a stored "enabled" from an older build is ignored.
        configuration.enabled = false
        spatialCalibration = nil
        spatialPredictions = []
        feedForwardCalibration = nil
        feedForwardBudget = .missing
        feedForwardMessage = "Playback System changed; review reference timing before any future use."
        if spatialSurveyActive { cancelSpatialSurvey() }
        activeSystemID = systemID
        if configuration.enabled {
            try ambient.setQuietZoneObservationDemand(true)
        } else {
            task?.cancel()
            task = nil
        }
    }

    private func hold(
        _ reason: ActiveQuietZoneHoldReason
    ) {
        if engine.activeQuietZoneRuntimeTarget.active {
            try? engine.clearActiveQuietZoneRuntimeTarget(
                fadeMilliseconds:
                    configuration.faultFadeMilliseconds
            )
        }
        stage = .observing
        controlledFrequenciesHz = []
        toneTelemetry = []
        persistence.removeAll()
        weakActiveWindows = 0
        status = .hold
        holdReason = reason
    }

    private func fault(
        _ error: Error,
        reason: ActiveQuietZoneHoldReason
    ) {
        if engine.activeQuietZoneRuntimeTarget.active {
            try? engine.clearActiveQuietZoneRuntimeTarget(
                fadeMilliseconds:
                    configuration.faultFadeMilliseconds
            )
        }
        stage = .observing
        controlledFrequenciesHz = []
        persistence.removeAll()
        weakActiveWindows = 0
        faultLatched = true
        status = .fault
        holdReason = reason
        lastErrorDescription = error.localizedDescription
    }

    private func resetRuntimeState() {
        stage = .observing
        persistence.removeAll()
        controlledFrequenciesHz = []
        toneTelemetry = []
        spatialPredictions = []
        availableInjectionPeak = 0
        lastAnalysisRevision = 0
        weakActiveWindows = 0
        faultLatched = false
        doNoHarm.reset()
        lastDoNoHarmVerdict = .baselining
        verifiedReadout = nil
    }
}
