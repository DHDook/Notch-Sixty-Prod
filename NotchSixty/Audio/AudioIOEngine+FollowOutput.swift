import Foundation

// E15 S2: the engine entry for Follow macOS output (design note 5, steps b, c and e). Control plane only: the stop
// fades out and tears the transport down exactly as Stop does (cause `.followOutput`), the new output is selected, and
// `start()` rebuilds every graph at the new device's nominal rate off the realtime thread. Lifecycle moves only through
// the existing state machine. Nothing here runs in a render callback.

extension AudioIOEngine {
    /// Plain Stop; the teardown cause is `.stop`. The engine's `stop(cause:)` takes the cause explicitly.
    /// E39 S6f (G70): counted, so a restart after a setup change that is still preparing gives way to it.
    func stop() {
        transport.noteUserStop()
        // E36 S10: Stop releases a Mac kept silent after a failed output change. Not from `failed`: the UI calls this to
        // clear a failure just before starting again, and apps must not be heard in between.
        if lifecycleState != .failed { transport.macOutputHold?.userStopped() }
        recovery.groupRateRefusals = [:]  // E39 G14: also when idle, so the next start tries the device again
        stop(cause: .stop)
    }

    /// Moves processing to the output with `uid`.
    ///
    /// - Parameter resume: false leaves the engine stopped on the new output ("paused", design note 6), so macOS plays it
    ///   unprocessed while the UI still shows the truthful selection.
    /// If the engine was idle the selection simply updates and nothing starts. A failed start surfaces through the
    /// normal lifecycle (`failed`) and is rethrown.
    /// - Parameter prepare: runs on the control plane after the new output is selected and before `start()` (the S3
    ///   coordinator applies the bound Playback System here, design note 5 step d). A throw leaves the engine stopped
    ///   on the new output and is rethrown.
    func switchFollowedOutput(to uid: String, resume: Bool = true) throws {
        try switchFollowedOutput(to: uid, resume: resume, prepare: {})
    }

    func switchFollowedOutput(to uid: String, resume: Bool, prepare: () throws -> Void) throws {
        let wasActive = lifecycleState != .idle
        // E39 S6h (G95): when playback starts again, an output that feeds drivers through a crossover is muted until it does.
        // A paused Follow is a Stop: macOS plays the new output, and the earlier one is as a Stop leaves it.
        if wasActive, resume { stopForSetupChange(cause: .followOutput) } else if wasActive { stop(cause: .followOutput) }
        defer { if wasActive, resume { endCrossoverGap() } }
        try refreshOutputDevices()
        try selectOutput(uid: uid)
        // E30 G58: the app made this switch itself, so nothing `prepare` applies raises a software volume.
        do {
            volumeSafety.isFollowingOutput = true
            defer { volumeSafety.isFollowingOutput = false }
            try prepare()
        }
        if wasActive && resume {
            extendCrossoverGap()  // E39 G94: the followed output, when it feeds drivers
            try start()
        }
    }
}
