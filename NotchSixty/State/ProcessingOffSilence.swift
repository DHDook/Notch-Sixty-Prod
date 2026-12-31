import Foundation
import Observation

// E38 I6 (`e38.silence-when-off`, graduated in S9 part 2; design note I6): "Silence the Mac when processing is off".
//
// While the app runs and processing is off, the session keeps running and renders silence (the engine's processing-off
// hold, `AudioIOEngine+ProcessingOffHold.swift`), so its own `.mutedWhenTapped` process tap keeps other apps' audio off
// the selected output and a DAC left at full level plays nothing instead of unprocessed audio at full level. The
// device's macOS volume and mute are never touched. The engine reads no flag and no setting: this coordinator tells it
// whether the hold is allowed and starts the silent session at launch and when the switch is turned on.
//
// (E38 S8 used a second, separate muted tap. macOS does not apply a tap's mute without a reader, so it played audio
// at full level and interfered with the session's own tap; the owner's bench of 7 Dec 2026 found it. Removed.)

extension FeatureFlag {
    /// E38 I6: the processing-off silent session, its Settings switch and the processing-off status and volume lock. Swift
    /// only; the engine never reads it. Graduated in S9 part 2 (14 Dec 2026): on by default, also in release builds; off
    /// (`-NotchSixtyFeatures -e38.silence-when-off`): no silent session, no switch, no status, and the volume controls
    /// behave as before. Removed in the flag-cleanup phase after E22.
    static let silenceWhenOff = FeatureFlag(
        id: "e38.silence-when-off",
        title: "Silence the Mac when processing is off",
        epic: "E38",
        graduated: true
    )
}

extension PreferenceKeys.Application {
    /// E38 I6: the Settings switch (owner, 6 Dec 2026: on by default). Absent means on.
    static let silenceWhenProcessingOff = "application.silenceWhenProcessingOff"
}

/// What an input path does with other apps' audio. One decision for every input path (owner, 6 Dec 2026): the process
/// tap, and the E36 virtual driver once it forwards audio itself, ask `ProcessingOffPolicy` and nothing else.
enum ProcessingOffOutputAction: Equatable, Sendable {
    /// Flag off or processing running: the path behaves as before I6.
    case asBefore
    /// Processing is off and the switch is on: other apps' audio must not reach the output.
    case silence
    /// Processing is off and the switch is off: other apps' audio is forwarded unprocessed, at the app's volume
    /// (`gain`, linear, 0 when muted), never at full level. The process tap cannot scale what macOS plays directly, so
    /// it releases and macOS plays at the device's own level, as before I6. A path that forwards audio itself (the
    /// virtual driver) must apply `gain`.
    case forward(gain: Double)
}

enum ProcessingOffPolicy {
    /// The action for a lifecycle state, or nil while starting or recovering (keep what is in place, so there is no
    /// gap at full level). `stopping` counts as off, so silence is in place before the session's input is torn down.
    static func decide(
        flagEnabled: Bool, lifecycle: AudioLifecycleState, settingOn: Bool, appVolumeGain: Double
    ) -> ProcessingOffOutputAction? {
        guard flagEnabled else { return .asBefore }
        switch lifecycle {
        case .running, .outputHeldByAnotherApp:
            return .asBefore
        case .idle, .failed, .stopping:
            return settingOn ? .silence : .forward(gain: max(0, min(1, appVolumeGain)))
        case .requestingPermission, .creatingTap, .creatingAggregate, .openingOutput, .starting, .reconfiguring,
             .recoveringOutput, .switchingInput, .waitingForInputDevice:
            return nil
        }
    }
}

/// An input path other than the process tap that honours the processing-off policy (E36 driver path; tests use a fake).
/// Called synchronously inside the engine's `setLifecycle`: an implementation must never call back into the engine's
/// lifecycle. `forward(gain:)` is sent on lifecycle, output and setting changes only; a path that forwards audio must
/// also follow later app-volume changes itself (E36 S8).
@MainActor
protocol ProcessingOffHonouring: AnyObject {
    func applyProcessingOff(_ action: ProcessingOffOutputAction)
}

/// The E36 virtual driver input path's side of the processing-off policy (E36 S8). `silence` and `asBefore` end any
/// forward (the session's own hold renders zeros, or the graph plays); `forward(gain:)` makes the DAC callback pass the
/// driver's ring to the output unprocessed at the app's volume, never at full level. The coordinator resends the action
/// on every lifecycle, output, volume and setting change, so a rebuilt session picks the gain up again. The gain
/// reaches the callback as a relaxed atomic store; nothing here runs on an audio thread.
@MainActor
final class DriverProcessingOffPath: ProcessingOffHonouring {
    private let setForward: (Double?) -> Void
    private(set) var forwardGain: Double?

    init(setForward: @escaping (Double?) -> Void) { self.setForward = setForward }

    func applyProcessingOff(_ action: ProcessingOffOutputAction) {
        let next: Double?
        switch action {
        case .forward(let gain): next = max(0, min(1, gain))
        case .silence, .asBefore: next = nil
        }
        // Resent even when unchanged: a session rebuilt since the last call has a fresh pump (cheap relaxed store).
        forwardGain = next
        setForward(next)
    }
}

/// What the processing-off path is doing right now.
enum ProcessingOffSilenceStatus: Equatable, Sendable {
    /// Flag off, processing on, or quitting.
    case inactive
    /// The session runs silent on the output, so other apps are muted there.
    case silenced(outputName: String)
    /// The silent session is starting on the output; until it runs other apps may still play.
    case starting(outputName: String)
    /// The switch is off: macOS plays other apps' audio directly, as before I6.
    case passThrough
    /// The virtual driver path with the switch off (E36 S8): the session passes the driver's audio to the output
    /// unprocessed at the app's volume. macOS cannot play it directly, because the virtual device is the default output.
    case forwarded(outputName: String)
    /// E36 S12 (G76): `forwarded` with a group of DACs. The forward is written on the main DAC's callback after the bridge,
    /// so only that DAC plays; the others stay silent.
    case forwardedToGroupMain(outputName: String)
    /// Processing has never run on this Mac, so system-audio permission is not known; no silent session is started
    /// (it would ask for permission before the user pressed Start).
    case notYetRun
    /// No output is selected.
    case noOutput
    /// No silent session runs (refused, stopped for a measurement, or reconnecting); audio passes through. Plain text.
    case unavailable(String)
    /// Another app holds the output exclusively (hog mode); it is never silenced. The holder's name.
    case heldByAnotherApp(String)
}

/// The words and the volume lock the UI shows. Pure, so tests drive it without an engine.
enum ProcessingOffPresentation {
    /// Processing is off for the user: stopped, or failed and not running.
    static func isProcessingOff(_ lifecycle: AudioLifecycleState) -> Bool {
        lifecycle == .idle || lifecycle == .failed
    }

    /// False greys the app's volume and mute controls (owner, 6 Dec 2026: whether or not the switch is on).
    static func volumeControlsLive(flagEnabled: Bool, lifecycle: AudioLifecycleState) -> Bool {
        !(flagEnabled && isProcessingOff(lifecycle))
    }

    /// The one-line status; nil when there is nothing to say.
    static func headline(_ status: ProcessingOffSilenceStatus) -> String? {
        switch status {
        case .inactive: return nil
        case .silenced: return "Processing off: output silenced"
        case .starting: return "Processing off: silencing the output"
        case .passThrough, .forwarded, .forwardedToGroupMain, .notYetRun, .noOutput, .unavailable, .heldByAnotherApp:
            return "Processing off: audio plays unprocessed"
        }
    }

    /// The second line, saying why and what the volume control does.
    static func detail(_ status: ProcessingOffSilenceStatus) -> String? {
        switch status {
        case .inactive: return nil
        case .silenced(let name):
            return "Other apps are muted on \(name) until you turn processing on. The volume control works only while processing is on."
        case .starting(let name):
            return "Notch Sixty is starting a silent session on \(name). Until it runs, other apps may play directly to the output."
        case .passThrough:
            return "Other apps play directly to the output at the device's own level. The volume control works only while processing is on."
        case .forwarded(let name):
            return "Notch Sixty passes other apps' audio to \(name) unprocessed, at the volume it holds. The volume control works only while processing is on."
        case .forwardedToGroupMain(let name):
            return "Other apps' audio plays only on full-range speaker outputs of \(name), unprocessed and at the volume it holds; with none there, nothing plays. The other DACs of the group stay silent, as do crossover and subwoofer outputs. The volume control works only while processing is on."
        case .notYetRun:
            return "Silencing starts after processing has run once on this Mac. Until then other apps play directly to the output."
        case .noOutput:
            return "Choose an output to silence it while processing is off."
        case .unavailable(let reason):
            return "The output is not silenced: \(reason) Other apps play directly to the output."
        case .heldByAnotherApp(let holder):
            return "\(holder) is using the output on its own, so Notch Sixty leaves it alone."
        }
    }
}

/// The menu bar (tray) icon (owner, 6 Dec 2026): while processing is off it shows a "disconnected" glyph in place of
/// the volume readout. Driven by the policy's action, so it is the same on every input path.
enum MenuBarProcessingIcon: Equatable, Sendable {
    case normal
    case processingOff

    /// An unplugged-cable glyph, distinct from the mute glyph (`speaker.slash.fill`) the readout already uses.
    static let offSymbol = "cable.connector.slash"
    static let offAccessibilityLabel = "Processing off"

    /// nil (no coordinator: flag off) and `asBefore` are the normal icon; `silence` and `forward` are off.
    static func state(for action: ProcessingOffOutputAction?) -> MenuBarProcessingIcon {
        switch action {
        case .silence?, .forward?: return .processingOff
        case .asBefore?, nil: return .normal
        }
    }
}

/// The Settings help text (also the user guide line for the switch).
enum ProcessingOffSilenceHelp {
    static let text = "While processing is off, other apps play no sound on the selected output, so a DAC or Mac left at full level stays quiet instead of playing unprocessed audio at full level. The device's own volume is not changed. Notch Sixty keeps its audio session running silently, so turning processing on again is instant, with the normal fade-in. Turn this off to let macOS play audio directly while processing is off. With an active crossover (each driver on its own output channel), Notch Sixty asks before you turn this off, because macOS would play unprocessed, full-range audio to whichever drivers sit on its stereo pair. On the default capture path macOS keeps showing the purple recording indicator while the output is silenced; that is expected. A measurement or test signal ends the silent session; turn processing on and off again to silence the output afterwards. After a normal Quit, audio plays directly again. After a crash or force-quit Notch Sixty cannot tidy up; macOS normally plays audio directly again once the app has gone. With separate drivers on the virtual audio driver, macOS picks an output itself, up to 2 seconds after a crash or force-quit, and it can pick the DAC that feeds your drivers, so fit a capacitor in series with each tweeter."
}

/// E38 G123 (owner, 13 Dec 2026): with an active-crossover output map, turning the switch off on the process-tap path
/// lets macOS play other apps' audio directly, unprocessed and full range, to the device's own stereo pair, which may be
/// a tweeter or woofer way. The app does not force silence; it warns and asks the user to confirm. (The virtual driver
/// path never needs this: its forward sends nothing to crossover ways, E36 S8b.) Pure, so tests drive it directly.
enum ProcessingOffCrossoverWarning {
    static let title = "Turn off silencing with an active crossover?"
    static let message = "Your speakers use an active crossover: each driver (woofer, mid, tweeter) plays from its own output channel. With silencing off, macOS plays other apps' audio directly to the device while processing is off, unprocessed and full range, on its own stereo pair. If that pair is a tweeter or woofer channel, the driver gets full-range audio with no crossover, which can damage a tweeter. Keep silencing on unless you know the device's stereo pair is a full-range speaker."
    static let confirmTitle = "Turn Off Silencing"
    static let cancelTitle = "Keep Silencing"
    /// The line under the switch while it is off and the warning applies.
    static let offNote = "Silencing is off with an active crossover: while processing is off, macOS plays unprocessed, full-range audio to the device's stereo pair."

    /// True when the output macOS would play to feeds crossover ways on separate channels: a stereo bus routing in Bi-Amp
    /// or Tri-Amp mode, or speaker routing that puts a way of a multi-way speaker (or a high-passed way) on `outputUID`,
    /// by the same rule as the active-speaker failsafe (`ActiveSpeakerFailsafe.crossoverDeviceUIDs`). Mains plus a sub
    /// on the stereo buses is not a crossover map: each main is a full-range speaker.
    static func isActiveCrossoverMap(
        outputUID: String?, stereoBusRoutingActive: Bool, stereoMode: SpeakerCrossoverMode?,
        speakerRouting: SpeakerRoutingConfiguration?
    ) -> Bool {
        guard let outputUID else { return false }
        if stereoBusRoutingActive, stereoMode == .biAmp || stereoMode == .triAmp { return true }
        guard let speakerRouting else { return false }
        return ActiveSpeakerFailsafe.crossoverDeviceUIDs(speakerRouting).contains(outputUID)
    }
}

/// Decides whether processing off keeps a silent session, starts that session when needed, and reports what is
/// happening. Main actor only; nothing here runs on an audio callback.
@MainActor
@Observable
final class ProcessingOffSilenceCoordinator {
    struct Output: Equatable {
        var uid: String
        var name: String
    }

    let flagEnabled: Bool
    /// The Settings switch.
    private(set) var settingOn: Bool
    private(set) var status = ProcessingOffSilenceStatus.inactive
    /// The last (raw) lifecycle state the engine reported.
    private(set) var lifecycle = AudioLifecycleState.idle
    /// The last action the policy chose, sent to every path.
    private(set) var action = ProcessingOffOutputAction.asBefore

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private weak var engine: AudioIOEngine?
    @ObservationIgnored private var output: Output?
    /// The app holding a device exclusively, by UID; nil when free. Set by `attach`; tests may set it.
    @ObservationIgnored var exclusiveHolder: (String) -> String? = { _ in nil }
    /// The app's volume as a linear gain (0 when muted), for a path that forwards audio itself. Set by `attach`.
    @ObservationIgnored var appVolumeGain: () -> Double = { 1 }
    /// Starts the session silent: `ProductController.startProcessing(silentWhileOff: true)`, which stages the plug-in
    /// rack first so a later Start resumes with no rebuild. Nil: no silent start (processing off tears down as before).
    @ObservationIgnored var startSilent: (@MainActor () async throws -> Void)?
    /// The silent start in flight, if any (tests await it).
    @ObservationIgnored private(set) var silentStartTask: Task<Void, Never>?
    /// E39 G61: the gap between two sessions that the silent start answers for.
    @ObservationIgnored private var silentStartGap: UInt64 = 0
    /// Why the last silent start failed; cleared by the next attempt.
    @ObservationIgnored private var silentStartRefusal: String?
    /// True while the virtual driver is the input path (E36 S8). Set by `attach`. The driver's audio cannot be played
    /// directly by macOS (the virtual device is the default output), so with the driver path the session is kept even with
    /// the switch off, and forwards the ring unprocessed. No system-audio permission is involved on this path.
    @ObservationIgnored var driverPathActive: () -> Bool = { false }
    /// G123: true while the output map is an active crossover (`ProcessingOffCrossoverWarning.isActiveCrossoverMap`).
    /// Set by `attach`; tests may set it.
    @ObservationIgnored var activeCrossoverMap: () -> Bool = { false }
    /// G123: the user asked to turn the switch off with an active crossover on the tap path; the Settings alert is up and
    /// the switch stays on until the user confirms.
    private(set) var crossoverWarningPending = false
    /// Input paths other than the process tap that honour the same policy (the E36 driver path; tests).
    @ObservationIgnored private var otherPaths: [any ProcessingOffHonouring] = []
    @ObservationIgnored private var terminating = false
    /// G32: a task took the device from the silent session and its own session has not ended yet.
    @ObservationIgnored private var deviceTaken = false
    @ObservationIgnored private var takeTearingDown = false
    @ObservationIgnored private var takeSawActivity = false
    @ObservationIgnored private var takeTimeout: Task<Void, Never>?
    /// How long a take may pass with no session starting before the output is silenced again (a task that never started).
    @ObservationIgnored var takeGrace: Duration = .seconds(30)
    /// A task that stops and starts its session again keeps the claim through this pause between sessions.
    @ObservationIgnored var takeSettle: Duration = .seconds(1)
    @ObservationIgnored private var takeSettleTask: Task<Void, Never>?
    /// G18: how often the output's exclusive owner is re-read while the status shows silenced or held.
    @ObservationIgnored var holderPollInterval: Duration = .seconds(2)
    @ObservationIgnored private var holderWatch: Task<Void, Never>?
    @ObservationIgnored private var deviceListSubscription: ObservationSubscription?
    @ObservationIgnored private var outputSubscription: ObservationSubscription?
    @ObservationIgnored private var volumeSubscription: ObservationSubscription?
    /// `nonisolated(unsafe)`: written once on the main actor and read by `deinit`, when nobody else holds the object.
    @ObservationIgnored nonisolated(unsafe) private var defaultsObserver: NSObjectProtocol?

    init(flagEnabled: Bool, defaults: UserDefaults = ProductProcessEnvironment.preferences) {
        self.flagEnabled = flagEnabled
        self.defaults = defaults
        self.settingOn = Self.storedSetting(defaults)
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    nonisolated static func storedSetting(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: PreferenceKeys.Application.silenceWhenProcessingOff) as? Bool ?? true
    }

    /// True while the session runs silent on the output.
    var isSilencing: Bool { engine?.isRunningSilentWhileOff ?? false }

    /// Processing off keeps a silent session: flag on, switch on, permission known (processing has run), not quitting.
    var holdAllowed: Bool {
        guard flagEnabled, !terminating else { return false }
        // The driver path keeps its session for both policies: silent, or forwarding at the app's volume (E36 S8).
        if driverPathActive() { return true }
        return settingOn && defaults.bool(forKey: PreferenceKeys.Application.systemAudioHasRun)
    }

    /// Hooks the engine's lifecycle and output selection. With the flag off nothing is hooked, so the engine and the
    /// app behave exactly as before I6 (Stop tears the session down).
    func attach(to engine: AudioIOEngine) {
        guard flagEnabled else { return }
        self.engine = engine
        lifecycle = engine.lifecycleState
        output = engine.processingOffSilenceTarget
        exclusiveHolder = { [weak engine] uid in engine?.processingOffSilenceHolder(ofUID: uid) }
        // E36 S8 (E38 G19): the software gain the engine applies, so a device-controlled output (the hardware level carries
        // the volume) forwards at 1 and mute forwards silence; never full level on a software-volume output.
        appVolumeGain = { [weak engine] in Double(engine?.currentMasterSoftwareGain ?? 1) }
        driverPathActive = { [weak engine] in engine?.isOnDriverInputPath ?? false }
        activeCrossoverMap = { [weak engine] in engine?.processingOffActiveCrossoverMap ?? false }
        engine.transport.lifecycleObserver = { [weak self] state in self?.lifecycleDidChange(state) }
        engine.transport.processingOffRestart = { [weak self] in self?.requestSilentStart() }
        engine.transport.processingOffDeviceTaken = { [weak self] begin in self?.deviceTakeChanged(begin: begin) }
        // G15: a refused silent start (or no output yet) is tried again when the device list changes.
        deviceListSubscription = ObservationSubscription(
            value: { [weak engine] in engine?.outputDevices.map(\.uid) ?? [] },
            onChange: { [weak self] _ in self?.deviceListDidChange() })
        // G19: a forwarding path follows the app's volume (a hardware key in device mode, a restored level).
        volumeSubscription = ObservationSubscription(
            value: { [weak engine] in engine?.currentMasterSoftwareGain ?? 1 },
            onChange: { [weak self] _ in self?.reconcile() })
        startHolderWatch()
        // The device the session taps: the selected output, or a fold or Virtual Speakers program source.
        outputSubscription = ObservationSubscription(
            value: { [weak engine] in engine?.processingOffSilenceTarget },
            onChange: { [weak self] output in self?.outputDidChange(output) })
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.storedSettingMayHaveChanged() }
        }
        syncHoldAllowed()
        reconcile()
    }

    /// Adds an input path that must honour the same processing-off decision; it receives the current action at once.
    func addPath(_ path: any ProcessingOffHonouring) {
        otherPaths.append(path)
        path.applyProcessingOff(action)
    }

    /// E36 S8: the input path changed (or the driver came back). Re-reads whether the session is kept, ends a hold the new
    /// path does not allow (the tap path with the switch off), and starts the silent session on the driver path so a
    /// forward or a silence is in place at once. Cheap; the input path model calls it on every poll.
    func inputPathDidChange() {
        guard flagEnabled, !terminating, let engine else { return }
        syncHoldAllowed()
        if !holdAllowed {
            if engine.transport.processingOffHold { engine.endProcessingOffHold() }
        } else if driverPathActive(), silentStartRefusal == nil, !engine.transportActive {
            startSilentIfOff()
        }
        reconcile()
    }

    /// Launch, once Resume Processing has decided: processing is off, so start the silent session.
    func startSilentIfOff() {
        guard let engine, holdAllowed, !engine.transportActive else { return }
        requestSilentStart()
    }

    /// The Settings switch. Off ends the silent session at once (macOS plays other apps directly, as before I6); on
    /// starts it if processing is off.
    func setSettingOn(_ on: Bool) {
        // `defaults.set` posts `didChangeNotification` (queued to main), which runs `storedSettingMayHaveChanged`;
        // harmless, since nothing changes a second time.
        defaults.set(on, forKey: PreferenceKeys.Application.silenceWhenProcessingOff)
        settingChanged(to: on)
    }

    /// G123 (owner, 13 Dec 2026): turning the switch off on the process-tap path with an active-crossover output map lets
    /// macOS play unprocessed, full-range audio to whichever ways sit on the device's stereo pair. The driver path is
    /// exempt (its forward never reaches a crossover way).
    var crossoverWarningApplies: Bool { flagEnabled && !driverPathActive() && activeCrossoverMap() }

    /// The Settings switch as the user flips it. Turning it off where the crossover warning applies does not change the
    /// setting: it raises `crossoverWarningPending`, and the Settings alert answers with `resolveCrossoverWarning`.
    func requestSettingOn(_ on: Bool) {
        if !on, settingOn, crossoverWarningApplies {
            crossoverWarningPending = true
            return
        }
        crossoverWarningPending = false
        setSettingOn(on)
    }

    /// The answer to the crossover warning: `turnOff` confirms (the switch goes off, as `setSettingOn(false)`), otherwise
    /// the switch stays on. A no-op when no warning is pending.
    func resolveCrossoverWarning(turnOff: Bool) {
        guard crossoverWarningPending else { return }
        crossoverWarningPending = false
        if turnOff { setSettingOn(false) }
    }

    /// Called synchronously by the engine for every lifecycle state it enters, and when the hold starts or ends.
    func lifecycleDidChange(_ state: AudioLifecycleState) {
        lifecycle = state
        trackDeviceTake(state)
        // Reaching `running` proves system-audio permission (the same sign `ResumeProcessing` records at Quit).
        if state == .running, flagEnabled {
            defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
        }
        syncHoldAllowed()
        reconcile()
    }

    /// A different output (or the same one renamed, or gone) while the app runs. Selecting an output while the silent
    /// session runs rebuilds it in the engine (`rebuildingProcessingOffHold`); this only updates the status.
    func outputDidChange(_ output: Output?) {
        self.output = output
        reconcile()
    }

    /// Normal Quit: forget the hold before the engine stops, so its teardown removes the session's tap and macOS plays
    /// other apps directly once the app is gone, as before I6.
    func shutdownForTermination() {
        terminating = true
        silentStartTask?.cancel()
        takeTimeout?.cancel()
        holderWatch?.cancel()
        engine?.clearProcessingOffHoldForTermination()
        reconcile()
    }

    /// Starts the silent session through `startSilent` unless one is already starting. Also the engine's restart after
    /// a rebuild while held.
    func requestSilentStart() {
        silentStartGap = engine?.recovery.crossoverGap.generation ?? 0
        guard holdAllowed, !deviceTaken, silentStartTask == nil, let startSilent else {
            if silentStartTask == nil { engine?.endCrossoverGap() }  // E39 G61: no silent session follows
            return
        }
        silentStartRefusal = nil
        engine?.transport.processingOffStartInFlight = true
        let generation = engine?.transport.processingOffTakeGeneration
        silentStartTask = Task { @MainActor [weak self] in
            var failed = false
            do { try await startSilent() } catch { failed = true; self?.silentStartRefusal = error.localizedDescription }
            self?.silentStartTask = nil
            self?.engine?.transport.processingOffStartInFlight = false
            // A take overtook this start and its claim was released while the start was parked (so the release could not
            // start a new one): the start installed nothing, so silence the output again now.
            if !failed, let self, let engine = self.engine, generation != engine.transport.processingOffTakeGeneration,
               !self.deviceTaken, engine.lifecycleState == .idle, !engine.transportActive {
                self.startSilentIfOff()
            }
            // E39 G61: refused or given up. A gap that another change began since is that change's.
            if let self, self.silentStartTask == nil { self.engine?.endCrossoverGap(ifStill: self.silentStartGap) }
            self?.reconcile()
        }
        reconcile()
    }

    /// G15: the output list changed. If no silent session runs and none is starting, try again.
    func deviceListDidChange() {
        guard holdAllowed, !deviceTaken, silentStartTask == nil, let engine, engine.lifecycleState == .idle,
              !engine.transportActive else { return }
        switch status {
        case .unavailable, .noOutput: requestSilentStart()
        default: break
        }
    }

    /// G32: a task takes the device (`begin`), and its teardown of the silent session finishes (`!begin`).
    private func deviceTakeChanged(begin: Bool) {
        if begin {
            deviceTaken = true
            takeTearingDown = true
            takeSawActivity = false
            takeTimeout?.cancel()
            silentStartTask?.cancel()
        } else {
            takeTearingDown = false
            // A task that never starts a session (refused, cancelled) must not leave the output unsilenced.
            takeTimeout = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: self.takeGrace)
                guard !Task.isCancelled, self.deviceTaken, !self.takeSawActivity else { return }
                self.releaseDeviceClaim()
            }
        }
    }

    /// While a task holds the device its session's states are the task's; when that session ends (back to `idle`) the
    /// output is silenced again. Starting the silent hold again (the user's Stop) also ends the claim.
    private func trackDeviceTake(_ state: AudioLifecycleState) {
        guard deviceTaken, !takeTearingDown else { return }
        if engine?.transport.processingOffHold == true { return releaseDeviceClaim(restart: false) }
        if state != .idle {
            takeSawActivity = true
            takeSettleTask?.cancel()
        } else if takeSawActivity {
            takeSettleTask?.cancel()
            takeSettleTask = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: self.takeSettle)
                guard !Task.isCancelled, self.deviceTaken else { return }
                self.releaseDeviceClaim()
            }
        }
    }

    private func releaseDeviceClaim(restart: Bool = true) {
        deviceTaken = false
        takeSawActivity = false
        takeTimeout?.cancel()
        takeSettleTask?.cancel()
        if restart { startSilentIfOff() }
    }

    /// G18: re-reads the exclusive owner while the status says silenced or held, so it never goes stale.
    private func startHolderWatch() {
        holderWatch?.cancel()
        holderWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.holderPollInterval else { return }
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                switch self.status {
                case .silenced, .heldByAnotherApp: self.reconcile()
                default: break
                }
            }
        }
    }

    private func storedSettingMayHaveChanged() {
        let stored = Self.storedSetting(defaults)
        if stored != settingOn { return settingChanged(to: stored) }
        if status == .notYetRun { syncHoldAllowed(); reconcile() }
    }

    private func settingChanged(to on: Bool) {
        settingOn = on
        syncHoldAllowed()
        // The driver path keeps its session with the switch off: it forwards instead of silencing (E36 S8).
        if on || driverPathActive() { startSilentIfOff() } else {
            engine?.endProcessingOffHold()
            engine?.transport.macOutputHold?.silencingTurnedOff()  // E36 G64
        }
        reconcile()
    }

    private func syncHoldAllowed() {
        engine?.transport.processingOffHoldAllowed = holdAllowed
    }

    private func reconcile() {
        guard flagEnabled, !terminating, let engine else {
            publish(.asBefore)
            return set(.inactive)
        }
        // The driver path keeps its bridge running (and its stop fade) until the session is down: forward only from idle.
        if driverPathActive(), engine.lifecycleState == .stopping { return }
        // The published state reads `idle` while the silent session runs. Starting or recovering for the user: keep
        // the last status until `running`.
        guard let decided = ProcessingOffPolicy.decide(
            flagEnabled: flagEnabled, lifecycle: engine.lifecycleState, settingOn: settingOn, appVolumeGain: appVolumeGain())
        else { return }
        publish(decided)
        if lifecycle == .outputHeldByAnotherApp {
            // The E23 S8 hold waits for another app that owns the output; muting it would be wrong.
            return set(.heldByAnotherApp(output.flatMap { exclusiveHolder($0.uid) } ?? "Another app"))
        }
        let forwarding: Bool
        switch decided {
        case .asBefore: return set(.inactive)
        case .forward:
            // The tap path releases and macOS plays directly; the driver path forwards from its own session (E36 S8).
            guard driverPathActive() else { return set(.passThrough) }
            forwarding = true
        case .silence: forwarding = false
        }
        // The driver path reads a ring: no system-audio permission is involved.
        guard driverPathActive() || defaults.bool(forKey: PreferenceKeys.Application.systemAudioHasRun) else {
            return set(.notYetRun)
        }
        guard let output else { return set(.noOutput) }
        if let holder = exclusiveHolder(output.uid) { return set(.heldByAnotherApp(holder)) }
        if engine.isRunningSilentWhileOff {
            guard forwarding else { return set(.silenced(outputName: output.name)) }
            let group = engine.nChannelTransportSession?.routePlan.usesMultiplePhysicalDevices == true
            return set(group ? .forwardedToGroupMain(outputName: output.name) : .forwarded(outputName: output.name))
        }
        if engine.processingOffHoldBuilt { return set(.unavailable("Notch Sixty is reconnecting to the output.")) }
        if silentStartTask != nil { return set(.starting(outputName: output.name)) }
        if let silentStartRefusal { return set(.unavailable(silentStartRefusal)) }
        if engine.lifecycleState == .failed { return set(.unavailable("processing stopped with an error.")) }
        set(.unavailable("no silent session is running. Turn processing on and off again to silence the output."))
    }

    private func publish(_ next: ProcessingOffOutputAction) {
        if action != next { action = next }
        for path in otherPaths { path.applyProcessingOff(next) }
    }

    private func set(_ next: ProcessingOffSilenceStatus) {
        if status != next { status = next }
    }
}
