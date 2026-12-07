import Combine
import CoreAudio
import Foundation

/// The live graph as the overload step-down sees it. `UnifiedGraphHost` is the production target; tests may wrap one to
/// inject late-block counts (the core's render-cost hook is compiled out of app builds).
protocol OverloadShedTarget: AnyObject {
    /// E23 S9 (G82): the host's never-reused identity (a new host, even at a freed host's address, gets a new one).
    var instanceID: GraphHostInstanceID { get }
    func renderLoad() -> UnifiedGraphRenderLoad?
    func setShedKinds(_ kinds: Set<UInt32>) throws
    /// Reposts the shed switch for stages whose read-back state disagrees with the shed set in this poll and the previous
    /// one (`previous`); returns this poll's disagreeing stage IDs.
    func repairShed(confirming previous: Set<UInt32>) -> Set<UInt32>
    var currentShedKinds: Set<UInt32> { get }
    var stageKinds: Set<UInt32> { get }
}

extension UnifiedGraphHost: OverloadShedTarget {}

/// What the step-down reads from the app each poll.
@MainActor
protocol OverloadStepDownEnvironment: AnyObject {
    /// The running graph; nil while stopped.
    var overloadTarget: OverloadShedTarget? { get }
    var overloadContext: OverloadContextKey? { get }
    /// A room, multichannel, way or hardware-acceptance measurement is capturing.
    var measurementActive: Bool { get }
    /// The selected output's Core Audio object, for the processor-overload diagnostic.
    var overloadOutputDevice: AudioObjectID? { get }
}

/// Disarms live treatments for overload. It only ever disarms; arming stays the user's action (AGENTS.md section 11).
@MainActor
protocol OverloadTreatmentDisarming: AnyObject {
    var anyTreatmentArmed: Bool { get }
    /// Disarms every armed treatment with `.processingOverload`; returns the names of the ones it disarmed.
    func disarmAllForOverload() -> [String]
}

/// What the user is told (S7c draws it: the Dashboard attention item and the Transport card).
struct OverloadStepDownStatus: Equatable, Sendable {
    var level = 0
    var takenSteps: [OverloadStep] = []
    /// Names of the shed stages present in the live graph, in step order.
    var pausedNames: [String] = []
    var exhausted = false
    var recurredAfterRestore = false
    /// Treatments the step-down disarmed since the last Restore all (Restore all does not re-arm them).
    var disarmedTreatments: [String] = []
    /// Late blocks counted by the step-down this session (control-plane sum across graphs).
    var lateBlocks: UInt64 = 0
    var lateBlocksInRebuild: UInt64 = 0
    var coreAudioOverloads: UInt64 = 0
    var meanLoad: Float = 0
    var peakLoad: Float = 0
    var held = false

    var isSteppedDown: Bool { level > 0 }

    /// The attention text, or nil when nothing is paused or disarmed.
    var notice: String? {
        guard isSteppedDown || exhausted || !disarmedTreatments.isEmpty else { return nil }
        var parts: [String] = []
        if !pausedNames.isEmpty { parts.append("Paused to stop dropouts: \(pausedNames.joined(separator: ", ")).") }
        if !disarmedTreatments.isEmpty { parts.append("Stopped: \(disarmedTreatments.joined(separator: ", ")).") }
        if recurredAfterRestore { parts.append("The overload came back after Restore.") }
        if exhausted {
            parts.append("Everything optional is paused and the Mac is still overloaded; try a lower sample rate or shorter filters.")
        }
        return parts.joined(separator: " ")
    }
}

/// E23 S7b: runs the overload step-down (design note 2 to 4). Once a second it reads the live graph's late-block count,
/// feeds `OverloadStepDownController`, disarms an armed treatment through its `LiveTreatmentArm` path and sheds stages on the
/// live host through the core's shed switch (no rebuild, no latency change). Control plane only (main actor).
///
/// - Flag `e23.overload-step-down` off: `enabled` is false, so nothing is shed or disarmed and no notice appears.
/// - The shed set follows the step-down onto every new host of the same device, rate and layout (rebuild, Stop/Start,
///   sleep/wake) and is cleared on a device, rate or layout change; never persisted.
/// - Held (no step, still counted) while a measurement captures or the graph holds the generator or a probe feed.
@MainActor
final class OverloadStepDownCoordinator: ObservableObject {
    @Published private(set) var status = OverloadStepDownStatus()
    private(set) var controller: OverloadStepDownController

    private let environment: OverloadStepDownEnvironment
    private let treatments: OverloadTreatmentDisarming?
    private let listener: ProcessorOverloadListener?
    private let clock: () -> TimeInterval
    private var timer: Timer?
    private var disarmed: [String] = []
    private var rebuildBaseline: (host: GraphHostInstanceID, value: UInt64)?
    private var lateInRebuild: UInt64 = 0
    private var shedMismatch: (host: GraphHostInstanceID, stages: Set<UInt32>)?
    private var announcedSteps = 0
    private var analysisPaused = false

    /// S7c: one plain sentence per step and per restore, for the History log (`SessionEventKind.stepDown`).
    var onEvent: ((String) -> Void)?
    /// S7c: true while the step-down has been taken at all, so the Meters pages stop their analysis consumers (RTA,
    /// spectrogram, spectrum and stereo analysis); false again after Restore all or a context change.
    var onAnalysisPause: ((Bool) -> Void)?

    init(
        enabled: Bool,
        environment: OverloadStepDownEnvironment,
        treatments: OverloadTreatmentDisarming?,
        listener: ProcessorOverloadListener? = nil,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        controller = OverloadStepDownController(enabled: enabled)
        self.environment = environment
        self.treatments = treatments
        self.listener = listener
        self.clock = clock
    }

    var enabled: Bool { controller.enabled }

    /// Starts the one-second poll on the main run loop (production). Tests call `poll()` directly.
    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: OverloadStepDownPolicy.pollSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        listener?.stop()
    }

    /// One poll: read, decide, act.
    func poll() {
        let target = environment.overloadTarget
        // G94: the listener follows the running session; no session (teardown) detaches it, and a restarted session on
        // the same device re-registers.
        listener?.attach(target == nil ? nil : environment.overloadOutputDevice, session: target?.instanceID)
        let load = target?.renderLoad()
        let kinds = target?.stageKinds ?? []
        let held = environment.measurementActive || !kinds.isDisjoint(with: OverloadStepDownPolicy.holdKinds)
        let identity = target?.instanceID
        if let identity, let load {
            if let base = rebuildBaseline, base.host == identity {
                lateInRebuild &+= load.lateBlocksInRebuild >= base.value ? load.lateBlocksInRebuild - base.value : load.lateBlocksInRebuild
            }
            rebuildBaseline = (identity, load.lateBlocksInRebuild)
        }
        let input = OverloadPollInput(
            now: clock(), hostIdentity: load == nil ? nil : identity, context: environment.overloadContext,
            lateBlocks: load?.lateBlocks ?? 0, lateBlocksInRebuild: load?.lateBlocksInRebuild ?? 0, held: held,
            treatmentArmed: treatments?.anyTreatmentArmed ?? false,
            activeSteps: OverloadStepDownPolicy.activeSteps(in: kinds))
        let clearsBefore = controller.contextClears
        for action in controller.poll(input) where action == .disarmTreatments {
            for name in treatments?.disarmAllForOverload() ?? [] where !disarmed.contains(name) { disarmed.append(name) }
        }
        if controller.contextClears != clearsBefore { disarmed.removeAll() }
        reconcile(target)
        announceNewSteps()
        publish(load: load, kinds: kinds, held: held)
    }

    /// The user's Restore all: every shed stage returns at once (a disarmed treatment stays disarmed).
    func restoreAll() {
        let hadLevel = controller.level > 0
        let hadDisarmed = !disarmed.isEmpty
        _ = controller.restoreAll(now: clock())
        disarmed.removeAll()
        if hadLevel {
            onEvent?("Restored everything paused to stop dropouts.")
        } else if hadDisarmed {
            // G95: only the disarmed-treatment notice was showing.
            onEvent?("Cleared the dropout notice. Treatments switched off to stop dropouts stay off until you arm them again.")
        }
        announcedSteps = 0
        let target = environment.overloadTarget
        reconcile(target)
        publish(load: target?.renderLoad(), kinds: target?.stageKinds ?? [], held: status.held)
    }

    /// Lines for the diagnostics export.
    func diagnosticsLines() -> [String] {
        let s = status
        var lines = ["Overload step-down: \(enabled ? "on" : "off (flag)")"]
        lines.append(String(
            format: "  late blocks %llu (in rebuild %llu), Core Audio overloads %llu, load mean %.1f%% peak %.1f%%",
            s.lateBlocks, s.lateBlocksInRebuild, s.coreAudioOverloads, Double(s.meanLoad) * 100, Double(s.peakLoad) * 100))
        lines.append("  level \(s.level)\(s.exhausted ? " (every step taken)" : "")\(s.held ? ", held" : "")")
        if let notice = s.notice { lines.append("  \(notice)") }
        return lines
    }

    /// Puts the controller's shed set on the live host; a refused post is tried again at the next poll.
    /// A record the core dropped (its snapshot was refused or cancelled) is reposted once the read-back state has disagreed
    /// for two polls in a row, so a record still in flight is never doubled.
    private func reconcile(_ target: OverloadShedTarget?) {
        guard let target else { shedMismatch = nil; return }
        let wanted = controller.shedKinds
        if target.currentShedKinds != wanted.filter({ n60_graph_stage_sheddable($0) != 0 }) {
            try? target.setShedKinds(wanted)
            shedMismatch = nil
            return
        }
        let identity = target.instanceID
        let previous = shedMismatch?.host == identity ? shedMismatch?.stages ?? [] : []
        shedMismatch = (identity, target.repairShed(confirming: previous))
    }

    /// One event per step taken; a context change that cleared the step-down starts the count again without an event.
    private func announceNewSteps() {
        let taken = controller.takenSteps
        if taken.count < announcedSteps { announcedSteps = 0 }
        while announcedSteps < taken.count {
            let step = taken[announcedSteps]
            onEvent?("Paused to stop dropouts: \(step.title).")
            announcedSteps += 1
        }
    }

    private func publish(load: UnifiedGraphRenderLoad?, kinds: Set<UInt32>, held: Bool) {
        var next = OverloadStepDownStatus()
        next.level = controller.level
        next.takenSteps = controller.takenSteps
        next.pausedNames = OverloadStepDownPolicy.pausedNames(shed: controller.shedKinds, present: kinds)
        next.exhausted = controller.exhausted
        next.recurredAfterRestore = controller.recurredAfterRestore
        next.disarmedTreatments = disarmed
        next.lateBlocks = controller.totalLateBlocks
        next.lateBlocksInRebuild = lateInRebuild
        next.coreAudioOverloads = listener?.count ?? 0
        next.meanLoad = load?.meanLoad ?? 0
        next.peakLoad = load?.peakLoad ?? 0
        next.held = held
        if next != status { status = next }
        let paused = next.level > 0
        if paused != analysisPaused {
            analysisPaused = paused
            onAnalysisPause?(paused)
        }
    }
}

/// The production disarmer over the real arm switches (Quiet Zone, feed-forward, MIMO room treatment).
@MainActor
final class ProductOverloadTreatmentDisarmer: OverloadTreatmentDisarming {
    private let quietZone: ActiveQuietZoneController
    private let feedForward: FeedForwardLiveArmingController?
    private let mimo: MIMOTreatmentController

    init(quietZone: ActiveQuietZoneController, feedForward: FeedForwardLiveArmingController?, mimo: MIMOTreatmentController) {
        self.quietZone = quietZone
        self.feedForward = feedForward
        self.mimo = mimo
    }

    var anyTreatmentArmed: Bool {
        quietZone.arm.isArmed || feedForward?.isRequested == true || mimo.isTreatmentArmedNow
    }

    func disarmAllForOverload() -> [String] {
        var names: [String] = []
        if quietZone.arm.isArmed {
            names.append("Quiet Zone")
            quietZone.arm.disarm(.processingOverload)
        }
        if feedForward?.isRequested == true {
            names.append("Feed-forward")
            feedForward?.quietZoneStopped()
        }
        if mimo.isTreatmentArmedNow {
            names.append("Room Treatment")
            mimo.disarmForOverload()
        }
        return names
    }
}

/// The production environment over the engine and the measurement controllers.
@MainActor
final class ProductOverloadEnvironment: OverloadStepDownEnvironment {
    private weak var engine: AudioIOEngine?
    private let measurementBlocks: () -> Set<OutputFollowBlock>
    private weak var mimo: MIMOTreatmentController?

    init(engine: AudioIOEngine, measurementBlocks: @escaping () -> Set<OutputFollowBlock>, mimo: MIMOTreatmentController?) {
        self.engine = engine
        self.measurementBlocks = measurementBlocks
        self.mimo = mimo
    }

    var overloadTarget: OverloadShedTarget? { engine?.overloadLiveGraphHost }
    var overloadContext: OverloadContextKey? { engine?.overloadContextKey }
    var overloadOutputDevice: AudioObjectID? { engine?.overloadOutputDeviceID }
    var measurementActive: Bool {
        if mimo?.isMeasuringWays == true { return true }
        return !measurementBlocks().isDisjoint(with: [.measurementCapture, .hardwareAcceptance])
    }
}

/// Builds the production step-down (`ProductController`). Flag off builds a disabled coordinator that only counts, so
/// the diagnostics still show late blocks and Core Audio overloads.
@MainActor
enum OverloadStepDownWiring {
    static func make(
        engine: AudioIOEngine, flags: FeatureFlags,
        recovery: ProductRecoveryController, calibration: RoomCorrectionCalibrationController,
        multichannel: MultichannelCalibrationController, hardwareAcceptance: HardwareAcceptanceController?,
        quietZone: ActiveQuietZoneController, feedForward: FeedForwardLiveArmingController?, mimo: MIMOTreatmentController,
        programAnalyser: EQProgramAnalyserController? = nil
    ) -> OverloadStepDownCoordinator {
        let environment = ProductOverloadEnvironment(
            engine: engine,
            measurementBlocks: OutputFollowWiring.externalBlocks(
                recovery: recovery, calibration: calibration, multichannel: multichannel, hardwareAcceptance: hardwareAcceptance),
            mimo: mimo)
        let coordinator = OverloadStepDownCoordinator(
            enabled: flags.isEnabled(.overloadStepDown), environment: environment,
            treatments: ProductOverloadTreatmentDisarmer(quietZone: quietZone, feedForward: feedForward, mimo: mimo),
            listener: ProductProcessEnvironment.isHostingTests ? nil : ProcessorOverloadListener())
        // S7c: one History event per step and per restore; the analysis worker's demand pauses while anything is paused.
        // G93 (S9 part 2): the EQ program analyser pauses too, and the meter read-back (which also feeds the event
        // history) drops to `ProductionMeterHub.stepDownHertz` rather than stopping, so no dropout or clip count is lost.
        coordinator.onEvent = { ProductionMeterHub.eventHistory.noteStepDown($0) }
        coordinator.onAnalysisPause = { [weak engine, weak programAnalyser] paused in
            pauseOtherAnalysis(paused, programAnalyser: programAnalyser)
            guard let engine else { return }
            ProductionMetersView.analysisDemandLedger(for: engine).paused = paused
        }
        if !ProductProcessEnvironment.isHostingTests { coordinator.start() }
        return coordinator
    }

    /// G93: the consumers outside the Meters pages' ledger. The EQ program analyser stops capturing; the shared meter
    /// read-back slows to `ProductionMeterHub.stepDownHertz`.
    static func pauseOtherAnalysis(_ paused: Bool, programAnalyser: EQProgramAnalyserController?) {
        programAnalyser?.paused = paused
        ProductionMeterHub.stepDownThrottled = paused
    }
}
