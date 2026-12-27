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
        var configuration = try applyingVolumeSafety(to: requested, fullLevelConfirmed: fullLevelConfirmed)
        let levelChosen = requested.level != masterVolumeConfiguration.level
        var keepsRefusal = false

        // E23 S8 (G73, G86): while another app holds a protected device, the protective mute is not overwritten from
        // the app; the change waits in the pending restore and is written on release.
        // E39 S8 (G148): a level chosen for the device itself replaces the one waiting to go back.
        if writeDevice, masterVolumeCapabilities.controlMode == .device, configuration.level != masterVolumeConfiguration.level,
           let uid = selectedOutputDevice?.uid {
            masterVolume.setTurnedDown(nil, for: uid)
        }
        let deferred = writeDevice && foldMasterVolumeIntoPendingRestore(configuration)
        if writeDevice, !deferred, let output = selectedOutputDevice {
            // E30 S5: a mute change writes no level: one level on every channel would raise a quieter one.
            let muteOnly = volumeSafety.isEnabled && configuration.level == masterVolumeConfiguration.level
                && configuration.muted != masterVolumeConfiguration.muted
            if masterVolumeCapabilities.controlMode == .device, !muteOnly {
                if let played = try writingOverReturn(configuration.level, chosen: levelChosen, output: output) {
                    configuration.level = played  // E30 G24: what a device that still has to come down made of it
                } else {
                    try masterVolumeController.setVolume(configuration.level, deviceID: output.deviceID)
                }
            }
            keepsRefusal = muteOnly && volumeSafetyMessageShown && volumeRefusalMessage != nil
            if masterVolumeCapabilities.usesDeviceMute {
                try masterVolumeController.setMuted(configuration.muted, deviceID: output.deviceID)
            }
        }

        let unmuting = masterVolumeConfiguration.muted && !configuration.muted
        let oldSoftwareGain = currentMasterSoftwareGain
        let newSoftwareGain = configuration.softwareGain(for: masterVolumeCapabilities)
        if let session = transportSession, abs(oldSoftwareGain - newSoftwareGain) > 0.000_001 {
            try publishStereoGraph(to: session, masterGainLinear: newSoftwareGain)
        }
        if levelChosen, configuration.level != masterVolumeConfiguration.level, let uid = selectedOutputDevice?.uid {
            volumeSafety.undoneSystems[uid] = nil
        }
        let rises = newSoftwareGain > oldSoftwareGain
        if !rises { setWideOutputGain(newSoftwareGain, from: oldSoftwareGain) }

        masterVolume.setConfiguration(configuration)
        if let uid = selectedOutputDevice?.uid, masterVolume.owedGroupVolume[uid] != nil {
            masterVolume.setOwedGroupVolume(configuration, for: uid)
        }
        if unmuting { releaseGroupHardwareMutes() } else if configuration.muted { masterVolume.setGroupUnmutePending([]) }
        persistSoftwareMasterVolumeIfNeeded()
        refreshSeatLevelContour()
        if rises { setWideOutputGain(newSoftwareGain, from: oldSoftwareGain) }
        if !deferred, !seatLevelFailureShown, !keepsRefusal { clearLastErrorUnlessHeld() }
        volumeSafety.switchToUndo = nil
    }

    /// The gain after an N-channel or binaural graph; the bridge glides to it. A rising gain is set after the contour's boost
    /// was reduced for it and a falling one before the boost grows, so the bass does not overshoot between the two (E30 S5).
    private func setWideOutputGain(_ gain: Float, from old: Float) {
        guard abs(old - gain) > 0.000_001 else { return }
        nChannelTransportSession?.setOutputGain(gain)
        binauralHeadphoneTransportSession?.setOutputGain(gain)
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
        if masterVolumeSynchronizedOutputUID != output.uid { askReturnAgain(of: output.uid) }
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
        if let store = masterVolumeStore as? GroupVolumePersisting { masterVolume.connect(store) }  // E39 S8 (G149)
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
        snapshot = takingBackReturnedVolume(withoutCrossoverGapMute(snapshot, outputUID: output.uid), output: output)
        // E39 S8 (G145): a group plays at app volume; a device just out of one takes the level over first.
        let device = snapshot
        let members = groupVolumeMembers
        let entering = members != nil && !usesAppVolumeForGroup
        if members == nil, usesAppVolumeForGroup { masterVolume.endGroupVolume(owing: masterVolumeConfiguration) }
        if members == nil { forgetTurnedDownIfChanged(device, outputUID: output.uid) }  // G148
        // A device the app volume is already playing on owes what plays now, another one what the group left.
        let owed = members == nil ? masterVolume.owedGroupVolume[output.uid] : nil
        let carried = owed.map { masterVolumeSynchronizedOutputUID == output.uid ? masterVolumeConfiguration : $0 }
        let joining = owedByJoiningMembers(members)  // G150, read before the group takes the members over
        var keepsAppVolume = false
        if carried != nil, let carried, device.capabilities.controlMode == .device || device.capabilities.usesDeviceMute {
            if let taken = handingVolumeToDevice(carried, device: device, output: output) {
                snapshot = taken
            } else {
                keepsAppVolume = true
            }
        }
        // The contour follows what the device itself attenuates.
        recordDeviceVolume(snapshot, outputUID: output.uid)
        if let members {
            masterVolume.setGroupVolumeUIDs(members)
            noteHardwareMutes(previous: previousCapabilities, device: device, output: output)
        }
        if members != nil || keepsAppVolume {
            snapshot = MasterVolumeDeviceSnapshot(capabilities: .softwareOnly, level: nil, muted: nil)
        } else {
            snapshot = enforcingVolumeLimit(snapshot, output: output)
            recordDeviceVolume(snapshot, outputUID: output.uid)
        }
        var handover: MasterVolumeConfiguration?
        if keepsAppVolume {
            handover = carried
            masterVolume.setOwedGroupVolume(carried, for: output.uid)
        } else {
            if members != nil {
                handover = groupEntryVolume(entering: entering, previous: previousCapabilities, device: device, output: output)
            } else if let carried {
                masterVolume.setOwedGroupVolume(nil, for: output.uid)
                clearVolumeSafetyMessage()
                // A device without a volume of its own: never louder than the group was.
                if device.capabilities.controlMode != .device { handover = softwareMemberVolume(carried, output: output) }
            }
        }
        masterVolume.setCapabilities(snapshot.capabilities)

        var updated = masterVolumeConfiguration
        // E30 S5: a device level says nothing about the software taper, so a lost device volume starts at the stored level.
        let firstSyncForOutput = masterVolumeSynchronizedOutputUID != output.uid
            || (volumeSafety.isEnabled && previousCapabilities.controlMode == .device)
        if let handover {
            updated = handover
        } else if snapshot.capabilities.controlMode == .device, let level = snapshot.level {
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
        if entering, device.muted == true { updated.muted = true }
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
        // E39 S8 (G148): a group formed again starts no louder than what a member's own volume was turned down by.
        var lowered = false
        if entering, let members, let ceiling = turnedDownAppLevelCeiling(for: members), updated.level > ceiling {
            updated.level = ceiling
            lowered = true  // stored too: the volume goes back under it, so a relaunch must not start higher
        }
        if let joining, updated.level > joining.level || (joining.muted && !updated.muted) {
            updated.level = min(updated.level, joining.level)
            updated.muted = updated.muted || joining.muted
            lowered = true
        }

        let oldGain = masterVolumeConfiguration.softwareGain(for: previousCapabilities)
        let newGain = updated.softwareGain(for: snapshot.capabilities)
        let rises = newGain > oldGain
        if let session = transportSession, abs(oldGain - newGain) > 0.000_001 {
            do { try publishStereoGraph(to: session, masterGainLinear: newGain) } catch {
                // A lower level is kept for the next build: what the joining members were owed is already taken over.
                if !rises { masterVolume.setConfiguration(updated) }
                throw error
            }
        }
        if !rises { setWideOutputGain(newGain, from: oldGain) }
        masterVolume.setConfiguration(updated)
        if rises, transportSession == nil {
            refreshSeatLevelContour()
            setWideOutputGain(newGain, from: oldGain)
        }
        if limited || lowered || returned || handover != nil { persistSoftwareMasterVolumeIfNeeded() }
        masterVolume.keepGroupMutes(on: (masterVolume.groupVolumeUIDs ?? []).union([output.uid]))
        releasePendingGroupMutes()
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
