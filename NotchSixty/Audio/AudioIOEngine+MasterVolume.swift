import Foundation

// E23 S4 part 4: the master-volume and keyboard-volume region, moved out of `AudioIOEngine.swift`. The state it changes
// lives in `MasterVolumeState`.
extension AudioIOEngine {
    var currentMasterSoftwareGain: Float {
        masterVolumeConfiguration.softwareGain(for: masterVolumeCapabilities)
    }

    /// The stereo session's graph from the stored settings at `masterGainLinear`: volume changes and the seat level.
    func publishStereoGraph(to session: CoreAudioTransportSession, masterGainLinear: Float) throws {
        let graph = try renderStereoEQConfiguration.makeGraphSnapshotStorage(
            sampleRate: session.outputFormat.sampleRate,
            gainConfiguration: gainConfiguration,
            bassManagementConfiguration: renderBassManagementConfiguration(),
            dynamicsConfiguration: renderDynamicsConfiguration(),
            playbackConfiguration: playbackControlConfiguration,
            masterGainLinear: masterGainLinear
        )
        try attachActiveEQFIRProgramIfNeeded(to: &graph.value, stereoConfiguration: renderStereoEQConfiguration, playbackConfiguration: playbackControlConfiguration)
        try attachActiveRoomCorrectionProgramIfNeeded(to: &graph.value, playbackConfiguration: playbackControlConfiguration)
        try attachActiveSpeakerIRProgramIfNeeded(to: &graph.value, playbackConfiguration: playbackControlConfiguration)
        try applyAudioUnitRackLatency(to: &graph.value)
        try session.publishDSPGraph(graph)
    }

    /// `fullLevelConfirmed`: E30 S5, the user's own choice to leave a locked volume at 0 dB (`playAtFullLevel` only).
    func applyMasterVolumeConfiguration(
        _ requested: MasterVolumeConfiguration,
        writeDevice: Bool,
        fullLevelConfirmed: Bool = false
    ) throws {
        guard requested.level.isFinite,
              MasterVolumeConfiguration.levelRange.contains(requested.level) else {
            throw MasterVolumeConfigurationError.invalidLevel(requested.level)
        }
        let configuration = try applyingVolumeSafety(to: requested, fullLevelConfirmed: fullLevelConfirmed)

        // E23 S8 (G73, G86): while another app holds a protected device, the protective mute is not overwritten from
        // the app; the change waits in the pending restore and is written on release.
        let deferred = writeDevice && foldMasterVolumeIntoPendingRestore(configuration)
        if writeDevice, !deferred, let output = selectedOutputDevice {
            if masterVolumeCapabilities.controlMode == .device {
                try masterVolumeController.setVolume(configuration.level, deviceID: output.deviceID)
            }
            if masterVolumeCapabilities.usesDeviceMute {
                try masterVolumeController.setMuted(configuration.muted, deviceID: output.deviceID)
            }
        }

        let oldSoftwareGain = currentMasterSoftwareGain
        let newSoftwareGain = configuration.softwareGain(for: masterVolumeCapabilities)
        if let session = transportSession, abs(oldSoftwareGain - newSoftwareGain) > 0.000_001 {
            try publishStereoGraph(to: session, masterGainLinear: newSoftwareGain)
        }
        if let session = nChannelTransportSession, abs(oldSoftwareGain - newSoftwareGain) > 0.000_001 {
            session.setOutputGain(newSoftwareGain)
        }
        if let session = binauralHeadphoneTransportSession, abs(oldSoftwareGain - newSoftwareGain) > 0.000_001 {
            session.setOutputGain(newSoftwareGain)
        }

        masterVolume.setConfiguration(configuration)
        persistSoftwareMasterVolumeIfNeeded()
        refreshSeatLevelContour()
        if !deferred, !seatLevelFailureShown { clearLastErrorUnlessHeld() }
        volumeSafety.switchToUndo = nil
    }

    func persistSoftwareMasterVolumeIfNeeded() {
        guard masterVolumeCapabilities.controlMode == .softwareDSP,
              let uid = selectedOutputDevice?.uid,
              uid == masterVolumeSynchronizedOutputUID else { return }
        masterVolumeStore?.storeSoftwareVolume(masterVolumeConfiguration, forOutputUID: uid)
    }

    func syncMasterVolumeMonitorToSelectedOutput() throws {
        guard let output = selectedOutputDevice else {
            masterVolumeController.stopMonitoring()
            masterVolume.setCapabilities(.softwareOnly)
            volumeSafetyOutputLeft()
            onVolumeKeyRouteChange?(false)
            return
        }
        prepareVolumeSafety()
        do {
            try masterVolumeController.monitor(deviceID: output.deviceID)
        } catch {
            holdStoredVolumeWhileUnreadable(output)
            throw error
        }
        try synchronizeMasterVolumeFromSelectedDevice()
        onVolumeKeyRouteChange?(masterVolumeCapabilities.controlMode == .softwareDSP)
    }

    func synchronizeMasterVolumeFromSelectedDevice() throws {
        guard let output = selectedOutputDevice else { return }
        let previousCapabilities = masterVolumeCapabilities
        // E30 S4: the contour follows even when a step below throws; an unread volume falls back to System Volume.
        defer { refreshSeatLevelContour() }
        var snapshot: MasterVolumeDeviceSnapshot
        do {
            snapshot = try masterVolumeController.inspect(deviceID: output.deviceID)
        } catch {
            recordDeviceVolume(nil, outputUID: output.uid)
            holdStoredVolumeWhileUnreadable(output)
            throw error
        }
        snapshot = enforcingVolumeLimit(snapshot, output: output)
        recordDeviceVolume(snapshot, outputUID: output.uid)
        masterVolume.setCapabilities(snapshot.capabilities)

        var updated = masterVolumeConfiguration
        // E30 S5: a device level says nothing about the software taper, so a lost device volume starts at the stored level.
        let firstSyncForOutput = masterVolumeSynchronizedOutputUID != output.uid
            || (volumeSafety.isEnabled && previousCapabilities.controlMode == .device)
        if snapshot.capabilities.controlMode == .device, let level = snapshot.level {
            updated.level = min(max(level, 0), 1)
        } else if snapshot.capabilities.controlMode == .softwareDSP,
                  firstSyncForOutput,
                  let stored = masterVolumeStore?.restoredSoftwareVolume(forOutputUID: output.uid) {
            let restored = returningVolume(stored, outputUID: output.uid)
            updated.level = min(max(restored.level, 0), 1)
            if !snapshot.capabilities.usesDeviceMute {
                updated.muted = restored.muted
            }
        }
        if snapshot.capabilities.usesDeviceMute, let muted = snapshot.muted {
            updated.muted = muted
        }
        let returned = volumeSafety.awaitedOutputUID == output.uid
        volumeSafety.awaitedOutputUID = nil
        masterVolume.setSynchronizedOutputUID(output.uid)
        // E30 S5: the limit holds for a restored or carried-over software level too, and what it left playing is stored.
        let softwareCap = snapshot.capabilities.controlMode == .softwareDSP
            ? volumeLimitLevel(output: output, controlMode: .softwareDSP) : nil
        let limited = softwareCap.map { updated.level > $0 } ?? false
        if limited, let softwareCap { updated.level = softwareCap }

        let oldGain = masterVolumeConfiguration.softwareGain(for: previousCapabilities)
        let newGain = updated.softwareGain(for: snapshot.capabilities)
        if let session = transportSession, abs(oldGain - newGain) > 0.000_001 {
            try publishStereoGraph(to: session, masterGainLinear: newGain)
        }
        if let session = nChannelTransportSession, abs(oldGain - newGain) > 0.000_001 {
            session.setOutputGain(newGain)
        }
        if let session = binauralHeadphoneTransportSession, abs(oldGain - newGain) > 0.000_001 {
            session.setOutputGain(newGain)
        }
        masterVolume.setConfiguration(updated)
        if limited || returned { persistSoftwareMasterVolumeIfNeeded() }
    }

    func handleMasterVolumeDeviceChange() {
        do {
            try synchronizeMasterVolumeFromSelectedDevice()
            // E23 S8 (G73): a volume event while held keeps the hold message; so does a contour that is still behind (E30 S4).
            if !seatLevelFailureShown, !volumeSafetyMessageShown { clearLastErrorUnlessHeld() }
        } catch {
            setLastError(error.localizedDescription)
        }
    }

    /// E16 S2: a media-key level change. Software volume only; never writes the device.
    func applySoftwareVolumeKey(level: Double) {
        guard masterVolumeCapabilities.controlMode == .softwareDSP else { return }
        var updated = masterVolumeConfiguration
        updated.level = level
        do {
            try applyMasterVolumeConfiguration(updated, writeDevice: false)  // clears the message unless held (G73)
        } catch {
            setLastError(error.localizedDescription)
        }
    }
}
