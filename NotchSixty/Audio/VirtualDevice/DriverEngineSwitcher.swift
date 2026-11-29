import Foundation

// E36 S3b: the engine half of the input switch (design note 7, gap G10). The coordinator's `InputSwitchHooks` land here:
// fade out is the engine's own stop (it fades to zero and waits for the callback to report silence), the source change is the
// selection that the next session reads, and the fade in is the new session's output gate. Main actor, control plane.

/// The slice of the engine the switch needs, so tests drive it without Core Audio.
@MainActor
protocol InputSwitchEngine: AnyObject {
    var isRunningForInputSwitch: Bool { get }
    /// True when the last start failed and left the engine in its failed state (it must be stopped before it can start).
    var isFailedForInputSwitch: Bool { get }
    func stopForInputSwitch()
    func startForInputSwitch() throws
}

@MainActor
extension AudioIOEngine: InputSwitchEngine {
    var isRunningForInputSwitch: Bool { lifecycleState != .idle }
    func stopForInputSwitch() { stop() }
    var isFailedForInputSwitch: Bool { lifecycleState == .failed }
    func startForInputSwitch() throws {
        // `start` does nothing from the failed state, so a retry after a failed start clears it first.
        if lifecycleState == .failed { stop() }
        try start()
    }
}

@MainActor
final class DriverEngineSwitcher {
    private weak var engine: (any InputSwitchEngine)?
    private let selection: DriverCaptureSelection
    private let request: () -> DriverCaptureSelection.Request?
    private var wasRunning = false
    /// Why the engine is stopped and the poll may start it again (G21).
    private enum Retry { case none, afterFade, afterFailedStart }
    private var retry = Retry.none
    private(set) var failure: String?

    init(selection: DriverCaptureSelection = .shared, request: @escaping () -> DriverCaptureSelection.Request?) {
        self.selection = selection
        self.request = request
    }

    func attach(_ engine: any InputSwitchEngine) { self.engine = engine }

    /// The same engine as the rate-following port (E36 S6b), when it offers one.
    var rateFollowingEngine: (any RateFollowingEngine)? { engine as? any RateFollowingEngine }

    var hooks: InputSwitchHooks {
        InputSwitchHooks(
            fadeOut: { [weak self] in self?.fadeOut() },
            applySource: { [weak self] path in self?.apply(path) },
            fadeIn: {},
            applyFailure: { [weak self] in self?.failure })
    }

    private func fadeOut() {
        guard let engine else { return }
        wasRunning = engine.isRunningForInputSwitch
        retry = .none
        if wasRunning { engine.stopForInputSwitch() }
    }

    private func apply(_ path: AudioInputPath) {
        failure = nil
        switch path {
        case .processTap: selection.set(nil)
        case .virtualDriver:
            guard let built = request() else {
                selection.set(nil)
                failure = "The virtual audio driver is not ready (no app group or driver object)."
                if wasRunning { retry = .afterFade }
                return
            }
            selection.set(built)
        }
        guard let engine else { return }
        // A retry from the poll starts the engine only if nobody else has since: a user Stop during the wait (the engine
        // left its failed state) or a user Start (it is running) ends the retry (G21).
        switch retry {
        case .none: guard wasRunning else { return }
        case .afterFade: guard !engine.isRunningForInputSwitch else { retry = .none; return }
        case .afterFailedStart:
            guard engine.isFailedForInputSwitch else { retry = .none; return }
        }
        retry = .none
        do { try engine.startForInputSwitch() } catch {
            // No silent fallback: the engine stays stopped and the coordinator waits and retries.
            failure = error.localizedDescription
            // Failed state: only that state means "still wanted" (a user Stop leaves it). Refused before any state change
            // (no output device yet): the engine is idle and the poll may start it.
            retry = engine.isFailedForInputSwitch ? .afterFailedStart : .afterFade
        }
    }
}
