import Foundation
import Observation

// E38 I6 (behind `e38.silence-when-off`; design note I6): "Silence the Mac when processing is off".
//
// While the app runs and processing is off (engine `idle` or `failed`), a muted, device-scoped process tap on the
// selected output keeps other apps' audio from reaching it, so a DAC left at full level plays silence instead of
// unprocessed audio at full level. The device's macOS volume and mute are never touched. The engine reads no flag and
// no setting: it only reports lifecycle states through `TransportSessionState.lifecycleObserver`.
//
// Lifecycle fit (AGENTS.md section 5): no new engine state and no new failure mode. Silence is a property of `idle`
// and `failed`. It is engaged on entering `stopping` (before the session's own tap is torn down, so there is no gap),
// held through the start states, and released on entering `running` (after the session's tap is reading and its
// normal fade-in has begun). A refused silence tap only sets `status`; the lifecycle never changes because of it.

extension FeatureFlag {
    /// E38 I6: the processing-off silence tap, its Settings switch and the processing-off status and volume lock. Swift
    /// only; the engine never reads it. Off: no tap, no switch, no status, and the volume controls behave as before.
    static let silenceWhenOff = FeatureFlag(
        id: "e38.silence-when-off",
        title: "Silence the Mac when processing is off",
        epic: "E38"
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

/// What the processing-off path is doing right now.
enum ProcessingOffSilenceStatus: Equatable, Sendable {
    /// Flag off, processing on, or quitting.
    case inactive
    /// The silence tap holds the selected output.
    case silenced(outputName: String)
    /// The switch is off: macOS plays other apps' audio directly, as before I6.
    case passThrough
    /// Processing has never run on this Mac, so system-audio permission is not known; no tap is made (it would ask
    /// for permission before the user pressed Start).
    case notYetRun
    /// No output is selected.
    case noOutput
    /// macOS refused the tap; audio passes through. The reason is plain text.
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
        case .passThrough, .notYetRun, .noOutput, .unavailable, .heldByAnotherApp:
            return "Processing off: audio plays unprocessed"
        }
    }

    /// The second line, saying why and what the volume control does.
    static func detail(_ status: ProcessingOffSilenceStatus) -> String? {
        switch status {
        case .inactive: return nil
        case .silenced(let name):
            return "Other apps are muted on \(name) until you turn processing on. The volume control works only while processing is on."
        case .passThrough:
            return "Other apps play directly to the output at the device's own level. The volume control works only while processing is on."
        case .notYetRun:
            return "Silencing starts after processing has run once on this Mac. Until then other apps play directly to the output."
        case .noOutput:
            return "Choose an output to silence it while processing is off."
        case .unavailable(let reason):
            return "The output could not be silenced: \(reason) Other apps play directly to the output."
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
    static let text = "While processing is off, other apps play no sound on the selected output, so a DAC or Mac left at full level stays quiet instead of playing unprocessed audio at full level. The device's own volume is not changed. Turn processing on to hear audio again, with the normal fade-in. Turn this off to let macOS play audio directly while processing is off. macOS keeps showing the purple recording indicator while the output is silenced; that is expected. After a normal Quit, audio plays directly again. After a crash or force-quit Notch Sixty cannot tidy up; macOS normally plays audio directly again once the app has gone."
}

/// Owns the processing-off silence tap and its status. Main actor only; nothing here runs on an audio callback.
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
    /// The last lifecycle state the engine reported.
    private(set) var lifecycle = AudioLifecycleState.idle

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let tap: ProcessingOffSilenceTap
    @ObservationIgnored private var output: Output?
    /// The app holding a device exclusively, by UID; nil when free. Set by `attach`; tests may set it.
    @ObservationIgnored var exclusiveHolder: (String) -> String? = { _ in nil }
    /// The app's volume as a linear gain (0 when muted), for a path that forwards audio itself. Set by `attach`.
    @ObservationIgnored var appVolumeGain: () -> Double = { 1 }
    /// Input paths other than the tap that honour the same policy (the E36 driver path when it lands; tests).
    @ObservationIgnored private var otherPaths: [any ProcessingOffHonouring] = []
    /// The last action the policy chose, sent to every path.
    private(set) var action = ProcessingOffOutputAction.asBefore
    @ObservationIgnored private var terminating = false
    @ObservationIgnored private var outputSubscription: ObservationSubscription?
    @ObservationIgnored nonisolated(unsafe) private var defaultsObserver: NSObjectProtocol?

    init(flagEnabled: Bool, defaults: UserDefaults = .standard, tap: ProcessingOffSilenceTap) {
        self.flagEnabled = flagEnabled
        self.defaults = defaults
        self.tap = tap
        self.settingOn = Self.storedSetting(defaults)
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    nonisolated static func storedSetting(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: PreferenceKeys.Application.silenceWhenProcessingOff) as? Bool ?? true
    }

    /// True while the tap holds an output.
    var isSilencing: Bool { tap.isHeld }

    /// Hooks the engine's lifecycle and output selection. With the flag off nothing is hooked, so the engine and the
    /// app behave exactly as before I6.
    func attach(to engine: AudioIOEngine) {
        guard flagEnabled else { return }
        lifecycle = engine.lifecycleState
        output = engine.processingOffSilenceTarget
        exclusiveHolder = { [weak engine] uid in engine?.processingOffSilenceHolder(ofUID: uid) }
        appVolumeGain = { [weak engine] in
            guard let configuration = engine?.masterVolumeConfiguration, !configuration.muted else { return 0 }
            return Double(MasterVolumeConfiguration.softwareTaperGain(forLevel: configuration.level))
        }
        engine.transport.lifecycleObserver = { [weak self] state in self?.lifecycleDidChange(state) }
        // The device the session taps: the selected output, or a fold or Virtual Speakers program source.
        outputSubscription = ObservationSubscription(
            value: { [weak engine] in engine?.processingOffSilenceTarget },
            onChange: { [weak self] output in self?.outputDidChange(output) })
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.storedSettingMayHaveChanged() }
        }
        reconcile()
    }

    /// Adds an input path that must honour the same processing-off decision; it receives the current action at once.
    func addPath(_ path: any ProcessingOffHonouring) {
        otherPaths.append(path)
        path.applyProcessingOff(action)
    }

    /// The Settings switch. Off releases the tap at once (pass-through, as before I6); on silences again if processing
    /// is off.
    func setSettingOn(_ on: Bool) {
        // `defaults.set` posts `didChangeNotification` (queued to main), which runs `storedSettingMayHaveChanged`;
        // harmless, since `reconcile` is idempotent and never touches the engine.
        defaults.set(on, forKey: PreferenceKeys.Application.silenceWhenProcessingOff)
        settingOn = on
        reconcile()
    }

    /// Called synchronously by the engine for every lifecycle state it enters.
    func lifecycleDidChange(_ state: AudioLifecycleState) {
        lifecycle = state
        // Reaching `running` proves system-audio permission (the same sign `ResumeProcessing` records at Quit).
        if state == .running, flagEnabled {
            defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
        }
        reconcile()
    }

    /// A different output (or the same one renamed, or gone) while the app runs.
    func outputDidChange(_ output: Output?) {
        self.output = output
        reconcile()
    }

    /// Normal Quit: release the tap before the engine stops, so the engine's `stopping` does not engage it again and
    /// macOS plays other apps' audio directly once the app is gone, as before I6.
    func shutdownForTermination() {
        terminating = true
        reconcile()
    }

    private func storedSettingMayHaveChanged() {
        let stored = Self.storedSetting(defaults)
        guard stored != settingOn || status == .notYetRun else { return }
        settingOn = stored
        reconcile()
    }

    private func reconcile() {
        guard flagEnabled, !terminating else {
            publish(.asBefore)
            return release(.inactive)
        }
        // Starting or recovering: keep whatever is in place until `running`, so there is no gap at full level.
        guard let decided = ProcessingOffPolicy.decide(
            flagEnabled: flagEnabled, lifecycle: lifecycle, settingOn: settingOn, appVolumeGain: appVolumeGain())
        else { return }
        publish(decided)
        if lifecycle == .outputHeldByAnotherApp {
            // The E23 S8 hold waits for another app that owns the output; muting it would be wrong.
            return release(.heldByAnotherApp(output.flatMap { exclusiveHolder($0.uid) } ?? "Another app"))
        }
        switch decided {
        case .asBefore: return release(.inactive)
        case .forward: return release(.passThrough)
        case .silence: break
        }
        guard defaults.bool(forKey: PreferenceKeys.Application.systemAudioHasRun) else { return release(.notYetRun) }
        guard let output else { return release(.noOutput) }
        if let holder = exclusiveHolder(output.uid) { return release(.heldByAnotherApp(holder)) }
        if let error = tap.engage(deviceUID: output.uid) {
            tap.release()
            status = .unavailable(error.localizedDescription)
        } else {
            status = .silenced(outputName: output.name)
        }
    }

    private func publish(_ next: ProcessingOffOutputAction) {
        if action != next { action = next }
        for path in otherPaths { path.applyProcessingOff(next) }
    }

    private func release(_ next: ProcessingOffSilenceStatus) {
        tap.release()
        if status != next { status = next }
    }
}
