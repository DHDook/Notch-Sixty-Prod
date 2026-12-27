import CoreAudio
import Foundation

// E23 S4 part 2: output-device recovery, low-latency profile, sample-rate reconfiguration and
// sleep/wake handling, moved verbatim from AudioIOEngine.swift (no behaviour change).
extension AudioIOEngine {
    /// E4 S7: switches the lowest-latency output buffer on or off. The buffer
    /// size is read when a transport is built, so a running transport is
    /// rebuilt through the reconfigure path (one short dropout). Off restores
    /// the size each device had before.
    func setLowLatencyOutputProfile(_ enabled: Bool) {
        guard enabled != lowLatencyOutputProfileActive else { return }
        recovery.setLowLatencyOutputProfileActive(enabled)
        if enabled {
            recovery.setLowLatencyRestorePending(false)
            lowLatencyBufferProfile.activate()
        } else {
            recovery.setLowLatencyOutputBufferFrames(nil)
            if lifecycle.state == .running {
                recovery.setLowLatencyRestorePending(true)
            } else {
                restoreLowLatencyBuffers()
            }
        }
        scheduleSampleRateReconfiguration(
            countsAsSampleRateChange: false,
            cause: .plannedProfileChange
        )
    }

    /// Puts back the buffer sizes the profile replaced. Only while no
    /// transport is open.
    func restoreLowLatencyBuffers() {
        recovery.setLowLatencyRestorePending(false)
        let devices = outputDevices
        let result = lowLatencyBufferProfile.deactivate { uid in
            devices.first { $0.uid == uid }?.deviceID
        }
        if let failure = result.failures.first {
            setLastError(failure.localizedDescription)
        }
    }

    func applyLowLatencyOutputProfile(to output: AudioOutputDevice) {
        guard lowLatencyOutputProfileActive else { return }
        do {
            recovery.setLowLatencyOutputBufferFrames(try lowLatencyBufferProfile.apply(
                to: output.deviceID,
                uid: output.uid,
                sampleRate: output.nominalSampleRate
            ))
        } catch {
            // Best effort: the transport opens at the device's current size.
            recovery.setLowLatencyOutputBufferFrames(nil)
            setLastError(error.localizedDescription)
        }
    }

    /// How long a device gets to settle after a rate change before a session is built on it.
    static let rateSettleDelay: TimeInterval = 0.15

    /// `fadeOut` ramps the live session to silence before teardown (about 20 ms, bridge-owned) so a
    /// user-initiated session rebuild never steps the output; device-driven rebuilds cannot fade
    /// because the device is already changing. `settleDelay` is the wait before the rebuild.
    func scheduleSampleRateReconfiguration(
        countsAsSampleRateChange: Bool = true,
        fadeOut: Bool = false,
        settleDelay: TimeInterval = AudioIOEngine.rateSettleDelay,
        cause: TransportTeardownCause = .reconfiguration
    ) {
        guard lifecycle.state == .running else { return }

        recovery.cancelReconfiguration()
        do {
            try setLifecycle(.reconfiguring)
            eventMonitor.removeSelectedOutputSampleRateMonitor()
            tearDownTransport(fadeOut: fadeOut, cause: cause)
        } catch {
            tearDownTransport(fadeOut: false)
            forceFailedState(error)
            return
        }

        scheduleReconfigurationAttempt(countsAsSampleRateChange: countsAsSampleRateChange, isRetry: false, after: settleDelay)
    }

    private func scheduleReconfigurationAttempt(countsAsSampleRateChange: Bool, isRetry: Bool, after delay: TimeInterval) {
        let workItem = DispatchWorkItem { [weak self] in
            self?.performSampleRateReconfigurationAfterEQDesign(
                countsAsSampleRateChange: countsAsSampleRateChange, isRetry: isRetry)
        }
        recovery.scheduleReconfiguration(workItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// E40 S4 (G8): a build that fails because a device's rate moved after the device list was read is tried once more, at
    /// the new rate (`isRetry`). Any other failure, and a second one, ends in `.failed` as before.
    func performSampleRateReconfiguration(countsAsSampleRateChange: Bool, isRetry: Bool = false) {
        guard lifecycle.state == .reconfiguring else { return }
        recovery.noteBuiltRates([:])  // a failure before this build notes its own rates has nothing to compare
        do {
            try refreshOutputDevices()
            guard let output = selectedOutputDevice, absentGroupMemberUIDs().isEmpty else {
                beginOutputRecovery()
                return
            }
            // E23 S8: an exclusive-mode player usually changes the rate as it takes the device; wait, never fight it.
            if holdIfOutputHeldByAnotherApp(output) { return }
            detachAudioUnitRackIfIncompatible(with: output)
            if lowLatencyRestorePending { restoreLowLatencyBuffers() }
            do {
                try buildTransport(output: output)
            } catch {
                if holdIfExclusiveAccessRefused(error, output: output) { return }
                throw error
            }
            try monitorSelectedOutput(output)
            try syncMasterVolumeMonitorToSelectedOutput()
            if countsAsSampleRateChange { recovery.recordSampleRateChange() }
            recovery.finishReconfiguration()
            try setLifecycle(.running)
            setLastError(exclusiveRestoreMessageAfterRebuild())
            requestAudioUnitRackRebuildIfPending()
        } catch {
            if !isRetry, lifecycle.state == .reconfiguring, builtRateHasMoved() {
                eventMonitor.removeSelectedOutputSampleRateMonitor()
                // This cause keeps the mute a device behind a crossover carries between sessions.
                tearDownTransport(fadeOut: false, cause: .reconfiguration)
                scheduleReconfigurationAttempt(
                    countsAsSampleRateChange: countsAsSampleRateChange, isRetry: true, after: Self.rateSettleDelay)
                return
            }
            tearDownTransport(fadeOut: false)
            forceFailedState(error)
        }
    }

    func beginOutputRecovery() {
        guard lifecycle.state == .running || lifecycle.state == .reconfiguring
            || lifecycle.state == .outputHeldByAnotherApp else { return }
        let generation = recovery.beginRecoveryGeneration()
        try? setLifecycle(.recoveringOutput)
        eventMonitor.removeSelectedOutputSampleRateMonitor()
        beginGroupWait()  // E39 S6i (G112)
        tearDownTransport(fadeOut: groupLossCanFade, cause: .outputLost)  // E39 S5: a group stops with the fade while its leader lives
        holdGroupWaitMutes()  // with no session to stop, or one that could not mute them
        scheduleRecoveryAttempt(
            generation: generation,
            delay: OutputRecoveryRetryPolicy.absentOutputPollInterval
        )
    }

    func scheduleRecoveryAttempt(generation: UInt64, delay: TimeInterval) {
        guard generation == recoveryGeneration, lifecycle.state == .recoveringOutput else { return }
        let workItem = DispatchWorkItem { [weak self] in self?.performRecoveryAttemptAfterEQDesign(generation: generation) }
        recovery.scheduleRecovery(workItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func performRecoveryAttempt(generation: UInt64) {
        guard generation == recoveryGeneration, lifecycle.state == .recoveringOutput else { return }
        recovery.recordRecoveryAttempt()

        do {
            try refreshOutputDevices()
            guard let output = selectedOutputDevice, absentGroupMemberUIDs().isEmpty else {
                holdGroupWaitMutes()
                setLastError(groupWaitStatus() ?? "Waiting for selected output to return.")
                scheduleRecoveryAttempt(
                    generation: generation,
                    delay: OutputRecoveryRetryPolicy.absentOutputPollInterval
                )
                return
            }

            if case .waitForSource(let uid) = programFoldBuildDecision(for: output) {
                // The wider source is absent: wait for the same UID, never tap the DAC or another 6-channel device.
                // Not a build failure, so it never counts toward the retry limit.
                holdGroupWaitMutes()  // E39 S8 (G118): the outputs are all here, so other apps could play to them
                setLastError(withGroupMuteText(ProgramFoldDownError.sourceUnavailable(uid: uid).localizedDescription))
                scheduleRecoveryAttempt(
                    generation: generation,
                    delay: OutputRecoveryRetryPolicy.absentOutputPollInterval
                )
                return
            }
            // E23 S8: held by another app; wait in the named state (not a build failure).
            if holdIfOutputHeldByAnotherApp(output) { return }
            do {
                detachAudioUnitRackIfIncompatible(with: output)
                try buildTransport(output: output)
                try monitorSelectedOutput(output)
                try syncMasterVolumeMonitorToSelectedOutput()
                recovery.recordRecoverySuccess()
                try setLifecycle(.running)
                setLastError(exclusiveRestoreMessageAfterRebuild())
                recovery.finishRecovery()
                requestAudioUnitRackRebuildIfPending()
                return
            } catch {
                tearDownTransport(fadeOut: false)
                if error is any CrossoverStartRefusal {  // E39 S6d: retrying cannot help; the user has to act
                    recovery.finishRecovery()
                    forceFailedState(error)
                    return
                }
                if holdIfExclusiveAccessRefused(error, output: output) { return }
                let consecutiveFailures = recovery.recordRecoveryBuildFailure()
                if OutputRecoveryRetryPolicy.shouldFail(
                    afterConsecutiveFailures: consecutiveFailures
                ) {
                    recovery.finishRecovery()
                    forceFailedState(error)
                    if let named = exclusiveSourceRefusalMessage(error, output: output) { setFailureError(named) }  // G74
                    return
                }
                setFailureError(exclusiveSourceRefusalMessage(error, output: output)
                    ?? "Selected output is present but not ready yet: \(error.localizedDescription)")
                scheduleRecoveryAttempt(
                    generation: generation,
                    delay: OutputRecoveryRetryPolicy.buildRetryDelay(
                        afterConsecutiveFailures: consecutiveFailures
                    )
                )
                return
            }
        } catch {
            setFailureError(error.localizedDescription)
        }

        scheduleRecoveryAttempt(
            generation: generation,
            delay: OutputRecoveryRetryPolicy.absentOutputPollInterval
        )
    }

    func handleWillSleep() {
        guard lifecycle.state == .running else {
            recovery.setResumeAfterWake(false)
            return
        }
        recovery.setResumeAfterWake(true)
        eventMonitor.removeSelectedOutputSampleRateMonitor()
        masterVolumeController.stopMonitoring()
        try? setLifecycle(.stopping)
        tearDownTransport(fadeOut: true, cause: .sleep)
        try? setLifecycle(.idle)
    }

    func handleDidWake() {
        guard resumeAfterWake else { return }
        recovery.setResumeAfterWake(false)
        guard lifecycle.state == .idle else { return }
        // USB and Thunderbolt outputs often re-enumerate after didWake. Wait for
        // the same output UID through the recovery loop instead of making one
        // start attempt that leaves processing stopped if the device is late.
        let generation = recovery.beginRecoveryGeneration()
        do {
            try setLifecycle(.recoveringOutput)
        } catch {
            setLastError(error.localizedDescription)
            return
        }
        scheduleRecoveryAttempt(generation: generation, delay: 0)
    }
}
