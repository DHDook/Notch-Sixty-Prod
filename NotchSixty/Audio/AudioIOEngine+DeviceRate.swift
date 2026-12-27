import CoreAudio
import Foundation

// E30 S6: a sample rate the user chose for the output device. Playing, the session fades to silence first, then the rate is
// written once, and the engine's own nominal-rate listener does the rest: the live rate-change path
// (`scheduleSampleRateReconfiguration`) rebuilds at the new rate, with the volume limit and the refused-start rules of that
// path. Nothing here builds a session, picks a rate on its own or resamples.
//
// Main actor only; the blocking HAL write runs on its own queue. The fade is each session's reversible output hold (two
// atomic stores, `setOutputSilenced`): no allocation or lock on the audio thread, any device rate, every output lane. It
// adds no latency; the pause before the write is `userRateChangeFadeSeconds`.

extension AudioIOEngine {
    /// The hold ramps over 50 ms; the rest lets the last faded buffers leave the device (4,096 frames at 44.1 kHz is 93 ms).
    nonisolated static let userRateChangeFadeSeconds = 0.15
    /// How long after an accepted change to wait for the listener's rebuild before asking for it.
    nonisolated static let userRateChangeRebuildWaitSeconds = 1.0

    /// Also the queue of a group's member rates (E39 G14), so two writers never overlap.
    nonisolated static let userRateChangeQueue = DispatchQueue(label: "notchsixty.user-output-rate", qos: .userInitiated)

    /// What a rate picker calls (`OutputSampleRatePickerModel.route`).
    var userRateRoute: OutputSampleRatePickerModel.Route {
        { [weak self] rate, deviceID, controller in
            guard let self else { throw OutputSampleRateError.busy }
            try await changeOutputDeviceRate(rate, deviceID: deviceID, controller: controller)
        }
    }

    /// Writes `rate` to the output device once. Allowed while idle, running (also while processing is off and held) and
    /// failed, so a device above 384 kHz can be brought down after its refused start. Throws, leaving the device alone, for a
    /// rate above the supported maximum, one another device of the setup lacks, a busy engine, a speaker setup change that is
    /// being applied (G35), or an output a measurement or test signal is using (G30); throws after the write when
    /// the device refused it. The session then fades back in, or is rebuilt if the device moved all the same. Never starts
    /// processing.
    ///
    /// A playing change disarms live treatment (ANC, MIMO) before the fade, as the rebuild would: it must not adapt against
    /// an output that has gone silent. A refused change leaves it disarmed.
    func changeOutputDeviceRate(
        _ rate: Double, deviceID: AudioDeviceID, controller: any OutputSampleRateControlling
    ) async throws {
        guard rate <= RateCapacity.supportedMaximumSampleRate else { throw OutputSampleRateError.aboveSupportedMaximum(rate) }
        guard !recovery.userRateChangeInFlight, [.idle, .running, .failed].contains(lifecycle.state),
              selectedOutputDevice?.deviceID == deviceID else { throw OutputSampleRateError.busy }
        let before = (try? controller.nominalRate(deviceID: deviceID)) ?? 0
        if before == rate {
            // Nothing to write, but the session may play filters for another rate if a change was never reported.
            rebuildIfBuilt(forAnotherRateThan: rate, deviceID: deviceID, fadeOut: true)
            followStoppedDeviceRate(rate)
            return
        }
        if let device = outputRateCompanions.first(where: { !$0.supports(sampleRate: rate) }) {
            throw OutputSampleRateError.companionLacksRate(rate, device: device.name)
        }
        try refuseRateChangeDuringOtherWork()
        // Held to the end, so no measurement starts on these devices meanwhile either.
        let use = try OutputDeviceUse.shared.beginRateChange([deviceID] + outputRateCompanions.map(\.deviceID))
        defer { use.release() }
        recovery.setUserRateChangeInFlight(true)
        defer { endUserRateChange() }

        // Kept while processing is off too: a Start during the write then stays silent until the change is over.
        let silenced = lifecycle.state == .running ? liveSession : nil
        if silenced != nil, !transport.processingOffHold {
            disarmLiveTreatmentForRateChange()
            setSessionsOutputSilenced(true)
            try? await Task.sleep(for: .seconds(Self.userRateChangeFadeSeconds))
            // A Stop, sleep, an unplug or a rebuild (an edit) in the meantime ends the change: the write must only land on
            // the session that was faded.
            guard lifecycle.state == .running, liveSession === silenced, selectedOutputDevice?.deviceID == deviceID else {
                throw OutputSampleRateError.busy
            }
            try refuseRateChangeDuringOtherWork()
        }
        guard !Task.isCancelled else { throw OutputSampleRateError.busy }
        do {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                Self.userRateChangeQueue.async {
                    done.resume(with: Result {
                        // Something else brought the device there during the fade: nothing left to write.
                        if (try? controller.nominalRate(deviceID: deviceID)) == rate { return }
                        try controller.setNominalRate(rate, deviceID: deviceID)
                    })
                }
            }
        } catch {
            // Armed again while the output was silent (a refusal takes up to 3 s): what it learned there is wrong.
            if silenced != nil { disarmLiveTreatmentForRateChange() }
            // An error does not mean the device stayed: it may have moved, to this rate or a third one, without a word.
            let actual = try? controller.nominalRate(deviceID: deviceID)
            rebuildIfBuilt(forAnotherRateThan: actual, deviceID: deviceID)
            followStoppedDeviceRate(actual)
            throw error
        }
        followStoppedDeviceRate(rate)
        // A session started during the write, from a device list read before the change: silent until it is rebuilt.
        if liveSession !== silenced, lifecycle.state == .running, !transport.processingOffHold, isBuilt(for: before, deviceID: deviceID) {
            disarmLiveTreatmentForRateChange()
            setSessionsOutputSilenced(true)
        }
        // The listener's rebuild replaces the session of the old rate. If the change is never reported, ask for the same
        // rebuild: filters for the old rate must not be heard at the new one.
        let deadline = ContinuousClock.now + .seconds(Self.userRateChangeRebuildWaitSeconds)
        while lifecycle.state == .running, isBuilt(for: before, deviceID: deviceID), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard lifecycle.state == .running else { return }
        rebuildIfBuilt(forAnotherRateThan: try? controller.nominalRate(deviceID: deviceID), deviceID: deviceID)
    }

    /// A setup change that has playback stopped must find the rate it planned for (G35), and the engine's own test signals
    /// (noise, sweeps, a moving-mic take) were made for the rate they play at (G30).
    private func refuseRateChangeDuringOtherWork() throws {
        if transport.setupChangeRunning { throw OutputSampleRateError.setupChanging }
        if liveGenerator != nil { throw OutputSampleRateError.outputInUse }
    }

    /// The session playing now was built with `deviceID` at `rate`.
    private func isBuilt(for rate: Double, deviceID: AudioDeviceID) -> Bool {
        recovery.builtRates[deviceID].map { abs($0 - rate) <= 0.5 } ?? false
    }

    /// Asks for the live rate-change rebuild when the session playing now was built for another rate than the device is at.
    /// A rate that cannot be read counts as another one: the rebuild reads the device list again and settles it.
    private func rebuildIfBuilt(forAnotherRateThan rate: Double?, deviceID: AudioDeviceID, fadeOut: Bool = false) {
        guard lifecycle.state == .running, recovery.builtRates[deviceID] != nil, !isBuilt(for: rate ?? 0, deviceID: deviceID) else { return }
        scheduleSampleRateReconfiguration(fadeOut: fadeOut)
    }

    private func disarmLiveTreatmentForRateChange() {
        notifyTransportTeardown(.reconfiguration)
        revokeLiveTreatmentArm()
    }

    /// The device list keeps the rate it was read at. While running the rebuild refreshes it; stopped or failed nothing did,
    /// so the Dashboard kept the old rate. Puts the device's new rate in the list at once and clears a refusal for a rate
    /// above the maximum once the device has left it, then reads the list again off the main thread (G31) for what else
    /// changed with the rate, such as the number of channels. Nothing starts.
    @discardableResult
    func followStoppedDeviceRate(_ rate: Double?) -> Task<Void, Never>? {
        guard lifecycle.state == .idle || lifecycle.state == .failed,
              let rate, rate > 0, let known = selectedOutputDevice, known.nominalSampleRate != rate else { return nil }
        publishOutputDevices(outputDevices.map { $0.uid == known.uid ? $0.runningAt(rate) : $0 })
        let refusal = CoreAudioTransportError.sampleRateAboveSupportedMaximum(
            rate: known.nominalSampleRate, maximum: RateCapacity.supportedMaximumSampleRate).localizedDescription
        if rate <= RateCapacity.supportedMaximumSampleRate, lastErrorDescription == refusal {
            if lifecycle.state == .failed { stop(cause: .stop) }  // what Start does first after a failure
            setLastError(nil)
        }
        guard let read = deviceCatalog.backgroundRead else {
            _ = try? refreshOutputDevices()
            return nil
        }
        let patched = outputDevices
        recovery.stoppedRateRead += 1
        let stamp = recovery.stoppedRateRead
        return Task { [weak self] in
            let result = await withCheckedContinuation { done in
                Self.userRateChangeQueue.async { done.resume(returning: Result { try read() }) }
            }
            // Playing again, or a list published meanwhile: that one is newer than this read may be.
            guard let self, lifecycle.state == .idle || lifecycle.state == .failed,
                  recovery.stoppedRateRead == stamp, outputDevices == patched else { return }
            switch result {
            case .success(let devices): publishOutputDevices(devices)
            case .failure(let error): setLastError(error.localizedDescription)
            }
        }
    }

    /// The session playing now. A rebuild makes another one, which starts unsilenced (or silent while processing is off).
    private var liveSession: AnyObject? {
        transportSession ?? nChannelTransportSession ?? binauralHeadphoneTransportSession
    }

    /// Ends the change's silence for whatever session plays now: another one may have been built, and switched on, during it.
    private func endUserRateChange() {
        recovery.setUserRateChangeInFlight(false)
        if lifecycle.state == .running { setSessionsOutputSilenced(transport.processingOffHold) }
    }

    // MARK: Devices that share the output's rate

    /// Devices besides the output that must run at its rate: the other members of an output group, routed outputs on other
    /// devices, and a fold-down or Virtual Speakers program source.
    var outputRateCompanions: [AudioOutputDevice] {
        var uids = Set(activeOutputGroup?.deviceUIDs ?? [])
        if let plan = programFoldPlan, !plan.foldDown.usesDriverSource { uids.insert(plan.sourceUID) }
        if let headphone = headphoneDeviceProfileConfiguration, headphone.enabled,
           headphone.spatialMode == .virtualSpeakers, let source = headphone.programSourceDeviceUID {
            uids.insert(source)
        }
        if let routing = speakerRoutingConfiguration, routing.enabled {
            uids.formUnion(routing.outputEndpoints.map(\.deviceUID))
        }
        if let routing = multiOutputRoutingConfiguration, routing.enabled { uids.formUnion(routing.requiredDeviceUIDs) }
        return outputDevices.filter { uids.contains($0.uid) && $0.uid != selectedOutputDevice?.uid }
    }
}
