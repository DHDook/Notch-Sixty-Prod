import Foundation

// E30 S4: the seat level as a level source of the loudness contour, and the estimate Meters shows. Control plane only: the
// engine fills `LoudnessContourConfiguration.calibratedSeatLevelDB` when it builds a graph and republishes when it changes.
extension AudioIOEngine {
    var seatLevel: SeatLevelState { masterVolume.seatLevel }

    /// The selected output's stored calibration (usable or not); nil with `e30.everyday` off.
    var seatLevelCalibration: SeatLevelCalibration? {
        guard seatLevel.isEnabled, let uid = selectedOutputDevice?.uid else { return nil }
        return seatLevel.calibrations[uid]
    }

    /// The selected output's own volume in dB; nil when it does not report one.
    var seatDeviceVolumeDB: Double? {
        guard let volume = seatLevel.deviceVolume, volume.outputUID == selectedOutputDevice?.uid else { return nil }
        return volume.dB
    }

    /// True when the contour can use Calibrated Level on the selected output now.
    var calibratedLevelSourceAvailable: Bool { seatLevelCalibration?.usableOffsetDB != nil && seatDeviceVolumeDB != nil }

    /// Says why a stored Calibrated Level setting plays as System Volume; nil when it does not, or with the flag off.
    var calibratedLevelFallbackNote: String? {
        guard seatLevel.isEnabled, dynamicsConfiguration.loudnessContour.levelSource == .calibrated,
              !calibratedLevelSourceAvailable else { return nil }
        return "Calibrated Level needs a level stored for this output in the Level step of system setup. System Volume is used until then."
    }

    /// Calibrated Level can lift bass at full digital level, where System Volume cannot; Automatic Headroom reserves for it.
    var calibratedLevelHeadroomNote: String? {
        guard dynamicsConfiguration.loudnessContour.levelSource == .calibrated, calibratedLevelSourceAvailable,
              !dynamicsConfiguration.automaticHeadroom.enabled else { return nil }
        return "Calibrated Level can raise bass at full output level. Turn on Automatic Headroom to keep loud passages from clipping."
    }

    /// What an ordinary programme measures at the seat now, or nil. K is measured at the output, so trims or EQ added between
    /// the LOUDNESS stage and the output shift the real level without moving this value (E30 G14). A stereo graph holds the software volume in the LOUDNESS
    /// stage's own master gain, so only the device's volume counts here. A wide graph applies the software volume after the
    /// graph, so it counts here too (silence: minus infinity, the core's 0 dB). Mute changes nothing: it is silent either way.
    func seatProgrammeLevelDB(wide: Bool) -> Double? {
        guard let offset = seatLevelCalibration?.usableOffsetDB, let deviceDB = seatDeviceVolumeDB else { return nil }
        var volume = deviceDB
        if wide, masterVolumeCapabilities.controlMode == .softwareDSP {
            volume += MasterVolumeConfiguration.softwareTaperDB(forLevel: masterVolumeConfiguration.level) ?? -.infinity
        }
        let level = n60_measure_seat_programme_level_db(offset, volume)
        return level.isFinite ? level : nil
    }

    /// `dynamics` with the seat level the contour uses in a stereo or a wide (N-channel, binaural) graph.
    func resolvingSeatLevel(_ dynamics: DynamicsConfiguration, wide: Bool) -> DynamicsConfiguration {
        var resolved = dynamics
        resolved.loudnessContour.calibratedSeatLevelDB =
            dynamics.loudnessContour.levelSource == .calibrated ? seatProgrammeLevelDB(wide: wide) : nil
        return resolved
    }

    /// The estimated level at the seat for Meters; nil hides it (flag off, no usable calibration, muted, volume or loudness
    /// unknown). `outputLUFS` is the short-term loudness at the output, which already holds the software volume.
    func estimatedSeatLevelDB(outputLUFS: Double?) -> Double? {
        guard let outputLUFS, let offset = seatLevelCalibration?.usableOffsetDB, let deviceDB = seatDeviceVolumeDB,
              !masterVolumeConfiguration.muted else { return nil }
        let level = n60_measure_seat_level_db(offset, outputLUFS, deviceDB)
        return level.isFinite ? level : nil
    }

    // MARK: - Changes

    /// Stores (nil forgets) the selected output's calibration and lets a running contour follow it.
    func setSeatLevelCalibration(_ calibration: SeatLevelCalibration?) {
        guard seatLevel.isEnabled, let uid = selectedOutputDevice?.uid else { return }
        seatLevel.setCalibration(calibration, outputUID: uid)
        refreshSeatLevelContour()
    }

    /// Every volume read of the selected output comes here, before anything is published; the caller refreshes the contour.
    /// A device without a volume of its own counts as 0 dB; a failed read (nil) is an unknown volume.
    func recordDeviceVolume(_ snapshot: MasterVolumeDeviceSnapshot?, outputUID: String) {
        if let store = masterVolumeStore as? SeatLevelPersisting { seatLevel.connect(store) }
        seatLevel.setDeviceVolume(snapshot.flatMap { $0.capabilities.volumeReadable ? $0.levelDB : 0 }, outputUID: outputUID)
    }

    /// Republishes the running graph when the contour's seat level changed. Every other graph build resolves the value
    /// itself, so this only has work after a volume or calibration change. A publish that fails (a full parameter queue
    /// during a fast volume drag) is tried again, and reported when the tries run out.
    func refreshSeatLevelContour() {
        let wide = transportSession == nil
        let contour = dynamicsConfiguration.loudnessContour
        let level = contour.levelSource == .calibrated ? seatProgrammeLevelDB(wide: wide) : nil
        let target = SeatLevelState.Target(levelDB: level, wide: wide)
        guard seatLevel.published != target else { return }
        if seatLevel.retryTarget != target {
            seatLevel.retryTarget = target
            seatLevel.retriesLeft = SeatLevelState.maximumRetries
        }
        do {
            if contour.enabled, contour.levelSource == .calibrated { try publishSeatLevel(level) }
            seatLevel.published = target
            seatLevel.retryTarget = nil
            if seatLevelFailureShown { clearLastErrorUnlessHeld() }
            seatLevel.reportedFailure = nil
        } catch {
            seatLevel.published = nil
            guard seatLevel.retry == nil else { return }
            guard seatLevel.retriesLeft > 0 else {
                let message = "The loudness contour could not follow the volume: \(error.localizedDescription)"
                seatLevel.reportedFailure = message
                setLastError(message)
                return
            }
            seatLevel.retriesLeft -= 1
            seatLevel.retry = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                self?.seatLevel.retry = nil
                self?.refreshSeatLevelContour()
            }
        }
    }

    /// The error on screen is this contour's, not a later one from elsewhere.
    var seatLevelFailureShown: Bool { seatLevel.reportedFailure != nil && lastErrorDescription == seatLevel.reportedFailure }

    private func publishSeatLevel(_ level: Double?) throws {
        if let session = transportSession {
            try publishStereoGraph(to: session, masterGainLinear: currentMasterSoftwareGain)
        } else if let session = nChannelTransportSession {
            // One parameter of the running graph: a post, which never rebuilds it and leaves a live treatment stage alone.
            // With Automatic Headroom the reserved gain moves too, so that takes the full configuration below.
            if let level, !dynamicsConfiguration.automaticHeadroom.enabled, var configuration = session.currentGraphConfiguration, configuration.replaceSeatLevel(level) {
                do {
                    try session.republishGraph(configuration, postOnly: true)
                    return
                } catch {
                    if session.mimoStageAttached { throw error }
                }
            }
            // The source or the reserve changed: the full configuration, posted when a treatment stage is attached so it is
            // never disarmed from here. `holdTopologyForSeatLevel` keeps the stages the same, so the post is accepted.
            if session.mimoStageAttached {
                try session.republishGraph(
                    makeLiveGraphConfiguration(session: session, inputs: currentLiveGraphInputs, routing: nil), postOnly: true)
            } else if liveGraphEditsAvailable {
                try republishLiveGraph(currentLiveGraphInputs)
            }
        } else if binauralHeadphoneTransportSession != nil, liveGraphEditsAvailable {
            try republishLiveGraph(currentLiveGraphInputs)
        }
    }
}

extension UnifiedGraphProgramDSP {
    /// While Calibrated Level is selected, a wide graph has the same stages and word counts with and without a usable
    /// calibration: the LOUDNESS block keeps its [32] and [33] (unused by the System Volume fallback) and, with Automatic
    /// Headroom, the headroom stage stays at unity.
    mutating func holdTopologyForSeatLevel(_ dynamics: DynamicsConfiguration) {
        guard dynamics.loudnessContour.levelSource == .calibrated, let loudness = stages.loudness else { return }
        if loudness.count == 32 { stages.loudness = loudness + [0, 0] }
        keepsHeadroomStage = dynamics.automaticHeadroom.enabled
    }
}

extension UnifiedGraphConfiguration {
    /// Changes the calibrated seat level of a wide graph's LOUDNESS block; false when the block does not play one (the
    /// System Volume fallback has the same size, so the source is checked too).
    mutating func replaceSeatLevel(_ level: Double) -> Bool {
        guard var loudness = programDSP?.stages.loudness, loudness.count == 34, loudness[9] == 2 else { return false }
        loudness[33] = Float(level)
        programDSP?.stages.loudness = loudness
        return true
    }
}
