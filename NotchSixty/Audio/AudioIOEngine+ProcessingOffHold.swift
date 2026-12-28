import Foundation

// E38 I6 fix (behind `e38.silence-when-off`; design note I6): processing off keeps the session running and silent.
//
// With the hold allowed (flag on, Settings switch on, permission known, not quitting), the user's Stop does not tear the
// session down: the session's own `.mutedWhenTapped` process tap keeps other apps off the output while the session
// renders zeros (each session's reversible output hold, ramped in the sample domain). Start resumes the same session
// with a fade and no rebuild. The engine reads no flag: the coordinator sets `processingOffHoldAllowed`.
//
// Lifecycle fit (AGENTS.md section 5): no new state. The internal state stays `running` (or recovers to it after sleep,
// output loss or another app's exclusive hold, with every rebuilt session silent); the published `lifecycleState` reads
// `idle` while held, so every page, the menu bar and Resume Processing see processing off. `failed` always shows.
// Main actor only; nothing here runs on an audio callback.

extension AudioIOEngine {
    /// The published state for an internal state: `idle` while held, except `failed`, which always shows.
    nonisolated static func publishedLifecycle(_ state: AudioLifecycleState, processingOffHold: Bool) -> AudioLifecycleState {
        processingOffHold && state != .failed ? .idle : state
    }

    /// True while processing is off for the user and the session is running silent.
    var isRunningSilentWhileOff: Bool { transport.processingOffHold && lifecycle.state == .running }

    /// True while processing is off and the hold keeps (or is rebuilding) a session: the internal state is not idle.
    var processingOffHoldBuilt: Bool { transport.processingOffHold && lifecycle.state != .idle }

    /// True while a transport exists or is being built, whatever the published state says. Engine users that need the
    /// device to themselves (measurement) end the hold first with `endProcessingOffHold`.
    var transportActive: Bool { lifecycle.state != .idle }

    /// True while the internal transport runs (the published state reads `idle` while held).
    var transportRunning: Bool { lifecycle.state == .running }

    /// The user's Stop (main window, menu, menu bar, remote, Shortcuts). With the hold allowed and processing running,
    /// processing goes off and the session stays up, silent; otherwise the engine stops as before I6.
    func switchProcessingOff() {
        transport.noteUserStop()
        transport.macOutputHold?.userStopped()  // E36 S10: also from `failed`, and where Stop only silences the session
        if transport.processingOffHold { return }
        guard transport.processingOffHoldAllowed, lifecycle.state == .running else { return stop() }
        // Live treatment (ANC, MIMO) and the features that follow a Stop see one: the session plays nothing now.
        notifyTransportTeardown(.stop)
        revokeLiveTreatmentArm()
        transport.setProcessingOffHold(true)
        setSessionsOutputSilenced(true)
        mirrorLifecycleState()
        transport.lifecycleObserver?(lifecycle.state)
    }

    /// Start while held: the running session fades back in, no rebuild. Clears the hold whatever the state; returns
    /// true only when a running session resumed (otherwise the caller starts as usual, or recovery continues unheld).
    /// E39 S6d: throws, still silent, while the stored crossover is missing.
    func resumeFromProcessingOffHold() throws -> Bool {
        guard transport.processingOffHold else { return false }
        try requireStoredCrossoverForStart()
        transport.setProcessingOffHold(false)
        let resumed = lifecycle.state == .running
        // E30 S6: a rate change on its way to the device ends the silence itself.
        if resumed { setSessionsOutputSilenced(recovery.userRateChangeInFlight) }
        mirrorLifecycleState()
        transport.lifecycleObserver?(lifecycle.state)
        return resumed
    }

    /// Starts the session silent while processing is off (launch, the switch turned on, after a rebuild). The caller
    /// (`ProductController`) has staged the plug-in rack. A refused start settles back in `idle` and rethrows, so a
    /// silent start never leaves the published state `failed`. Returns true only when a session started.
    @discardableResult
    func startSilentWhileOff(ifTakeGeneration expected: Int? = nil) throws -> Bool {
        // A task took the device while this start awaited its rack: install nothing (E38 G32).
        if let expected, expected != transport.processingOffTakeGeneration { return false }
        guard transport.processingOffHoldAllowed else {
            endProcessingOffHold()
            return false
        }
        guard lifecycle.state == .idle else { return false }
        transport.setProcessingOffHold(true)
        mirrorLifecycleState()
        do {
            try start(resetProcessingSessionCounters: true)
        } catch {
            if lifecycle.state == .failed { stop(cause: .stop) }  // not the user's Stop
            transport.setProcessingOffHold(false)
            mirrorLifecycleState()
            transport.lifecycleObserver?(lifecycle.state)
            throw error
        }
        return true
    }

    /// Ends the hold and tears the session down (the switch turned off, a measurement that needs the device). macOS
    /// then plays other apps directly, as before I6. Nothing restarts by itself.
    func endProcessingOffHold() {
        guard transport.processingOffHold else { return }
        if lifecycle.state != .idle { stop() }  // published state stays `idle` through the teardown
        transport.setProcessingOffHold(false)
        mirrorLifecycleState()
        transport.lifecycleObserver?(lifecycle.state)
    }

    /// A task that needs the device to itself (measurement, generator, level session, Speaker Optimizer, Blind
    /// Listening, the format menu) takes it from the silent session. Like `endProcessingOffHold`, and the coordinator
    /// silences the output again when the task's session ends (E38 G32).
    func takeDeviceFromProcessingOffHold() {
        // Bumped even with no hold yet: a silent start in flight sees it and installs nothing.
        transport.processingOffTakeGeneration &+= 1
        guard transport.processingOffHold || transport.processingOffStartInFlight else { return }
        transport.processingOffDeviceTaken?(true)
        endProcessingOffHold()
        transport.processingOffDeviceTaken?(false)
    }

    /// Quit: forget the hold without a state change; `shutdownForTermination` then tears down as usual, so the session's
    /// tap goes and macOS plays other apps directly once the app has gone.
    func clearProcessingOffHoldForTermination() {
        // No mirror here: the teardown that follows publishes `idle` itself.
        transport.processingOffHoldAllowed = false
        transport.setProcessingOffHold(false)
    }

    /// A change that needs an idle engine (output, routing, speaker or MIMO staging), made while held: tear down, apply,
    /// then ask the coordinator to start silent again with the plug-in rack. The hold stays set, so the published state
    /// stays `idle`. Between teardown and the new session macOS plays other apps directly (E38 G31, bench S9); a device that
    /// feeds drivers through a crossover is muted meanwhile (E39 G61).
    func rebuildingProcessingOffHold<T>(_ body: () throws -> T) rethrows -> T {
        stopForSetupChange(cause: .reconfiguration)
        defer {
            if let restart = transport.processingOffRestart { extendCrossoverGap(); restart() } else { endCrossoverGap() }  // G94
        }
        return try body()
    }

    /// Also used around a rate change the user makes while playing (`AudioIOEngine+DeviceRate.swift`).
    func setSessionsOutputSilenced(_ silenced: Bool) {
        transportSession?.setOutputSilenced(silenced)
        nChannelTransportSession?.setOutputSilenced(silenced)
        binauralHeadphoneTransportSession?.setOutputSilenced(silenced)
    }

    #if DEBUG
    /// Tests: installs a stereo session (made with the testing initialiser, IO not started) as the running transport,
    /// as `installTestingNChannelSession` does, so the hold can be driven through the production engine paths.
    func installTestingStereoSession(_ session: CoreAudioTransportSession) throws {
        precondition(lifecycle.state == .idle && transportSession == nil, "test seam needs an idle engine")
        if transport.processingOffHold { session.setOutputSilenced(true) }
        transport.setSession(session)
        for state: AudioLifecycleState in [.creatingTap, .creatingAggregate, .openingOutput, .starting, .running] {
            try setLifecycle(state)
        }
    }
    #endif
}
