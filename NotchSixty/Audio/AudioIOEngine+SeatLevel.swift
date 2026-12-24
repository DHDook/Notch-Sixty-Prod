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

    /// The stored offset, when it holds for what plays now. It was measured with the selected output's volume alone, so it says
    /// nothing while other outputs with volumes of their own play too (G11).
    var usableSeatOffsetDB: Double? { otherSetupOutputs.isEmpty ? seatLevelCalibration?.usableOffsetDB : nil }

    nonisolated static let severalOutputsSeatLevelNote =
        "This setup plays to several outputs, each with a volume of its own, so the level at your seat cannot be followed."

    /// Why a stored seat level is not shown on the Loudness card; nil when it is, or there is none (G11, G12).
    func seatLevelHiddenNote(outputLUFS: Double?, wide: Bool) -> String? {
        guard seatLevelCalibration?.usableOffsetDB != nil else { return nil }
        if usableSeatOffsetDB == nil { return Self.severalOutputsSeatLevelNote }
        if seatDeviceVolumeDB == nil { return "The level at your seat is not shown: this output does not report its volume in decibels." }
        if masterVolumeConfiguration.muted { return nil }
        guard wide, outputLUFS == nil else { return nil }
        return "The level at your seat needs the output loudness, which is not measured for this routing."
    }

    /// The selected output's own volume in dB; nil when it does not report one.
    var seatDeviceVolumeDB: Double? {
        guard let volume = seatLevel.deviceVolume, volume.outputUID == selectedOutputDevice?.uid else { return nil }
        return volume.dB
    }

    /// True when the contour can use Calibrated Level on the selected output now.
    var calibratedLevelSourceAvailable: Bool { usableSeatOffsetDB != nil && seatDeviceVolumeDB != nil }

    /// Says why a stored Calibrated Level setting plays as System Volume; nil when it does not, or with the flag off.
    var calibratedLevelFallbackNote: String? {
        guard seatLevel.isEnabled, dynamicsConfiguration.loudnessContour.levelSource == .calibrated,
              !calibratedLevelSourceAvailable else { return nil }
        if seatLevelCalibration?.usableOffsetDB != nil, usableSeatOffsetDB == nil {
            return Self.severalOutputsSeatLevelNote + " System Volume is used instead of Calibrated Level."
        }
        return "Calibrated Level needs a level stored for this output in the Level step of system setup. System Volume is used until then."
    }

    /// Calibrated Level can lift bass at full digital level, where System Volume cannot; Automatic Headroom reserves for it.
    var calibratedLevelHeadroomNote: String? {
        guard dynamicsConfiguration.loudnessContour.levelSource == .calibrated, calibratedLevelSourceAvailable,
              !dynamicsConfiguration.automaticHeadroom.enabled else { return nil }
        return "Calibrated Level can raise bass at full output level. Turn on Automatic Headroom to keep loud passages from clipping."
    }

    /// E30 S5 (G7, G8): what the Dynamics picker says about the other two sources. System Volume can follow only a volume it
    /// can read; Integrated Loudness, and System Volume with the volume after the graph, can lift bass at full digital level.
    var contourSourceNote: String? {
        guard seatLevel.isEnabled else { return nil }
        let contour = dynamicsConfiguration.loudnessContour
        switch contour.levelSource {
        case .integrated:
            guard !dynamicsConfiguration.automaticHeadroom.enabled else { return nil }
            return "Integrated Loudness can raise bass at full output level. Turn on Automatic Headroom to keep loud passages from clipping."
        case .calibrated where calibratedLevelSourceAvailable:
            return nil
        case .systemVolume, .calibrated:
            guard selectedOutputDevice != nil else { return nil }
            if seatDeviceVolumeDB == nil {
                return "This output does not report its volume in decibels, so System Volume follows only the volume Notch Sixty applies itself."
            }
            let wide = nChannelTransportSession != nil || binauralHeadphoneTransportSession != nil
            guard let later = contourLaterVolumeDB(wide: wide), later < 0,
                  !dynamicsConfiguration.automaticHeadroom.enabled else { return nil }
            return "At low volume the contour can raise bass at full output level. Turn on Automatic Headroom to keep loud passages from clipping."
        }
    }

    /// The volume applied after the graph, for the System Volume source: the device's own, plus the software volume in a wide
    /// graph (which applies it as the session's output gain). Minus infinity at silence; nil when none is known. Mute is left
    /// out: it is silent either way.
    func contourLaterVolumeDB(wide: Bool) -> Double? {
        guard seatLevel.isEnabled else { return nil }
        var volume = seatDeviceVolumeDB
        if wide, masterVolumeCapabilities.controlMode == .softwareDSP {
            volume = (volume ?? 0)
                + (MasterVolumeConfiguration.softwareTaperDB(forLevel: masterVolumeConfiguration.level) ?? -.infinity)
        }
        return volume
    }

    /// What an ordinary programme measures at the seat now, or nil. A stereo graph holds the software volume in the LOUDNESS
    /// stage's own master gain, so only the device's volume counts here. A wide graph applies the software volume after the
    /// graph, so it counts here too (silence: minus infinity, the core's 0 dB). Mute changes nothing: it is silent either way.
    /// K is measured at the output, so the static gain on the way there counts as well (E30 G14): the speaker trims here,
    /// with a wide graph's gains; the gain and the Automatic Headroom reserve of a stereo graph where it is compiled
    /// (`LoudnessContourConfiguration.countGraphGain`). EQ and room correction shape the tone and are left out.
    /// `dynamics`, `inputs` and `routePlan` are those of a graph being built; without them the running ones count.
    func seatProgrammeLevelDB(
        wide: Bool, dynamics: DynamicsConfiguration? = nil, inputs: LiveGraphInputs? = nil,
        routePlan: LiveNChannelOutputRoutePlan? = nil, virtualSpeakers: Bool = false
    ) -> Double? {
        guard let offset = usableSeatOffsetDB, let deviceDB = seatDeviceVolumeDB else { return nil }
        var volume = deviceDB
        if wide, masterVolumeCapabilities.controlMode == .softwareDSP {
            volume += MasterVolumeConfiguration.softwareTaperDB(forLevel: masterVolumeConfiguration.level) ?? -.infinity
        }
        volume += seatStaticGainDB(
            wide: wide, gain: inputs?.gain ?? gainConfiguration, protection: (dynamics ?? dynamicsConfiguration).outputProtection,
            routePlan: virtualSpeakers ? nil : routePlan ?? nChannelTransportSession?.routePlan)
        let level = n60_measure_seat_programme_level_db(offset, volume)
        return level.isFinite ? level : nil
    }

    /// The static gain of the speakers' trims (their mean power; the LFE and subwoofers carry no loudness) and, in a wide
    /// graph, of the gain controls. The way trims of an active crossover level its drivers and are left out.
    private func seatStaticGainDB(
        wide: Bool, gain: DSPGainConfiguration, protection: OutputProtectionSettings?, routePlan: LiveNChannelOutputRoutePlan?
    ) -> Double {
        // Every program lane's OUTPUT_GAIN stage applies its trim, routed or not; none with the outputs' protection off.
        let policy = UnifiedGraphOutputProtection.current().flatMap { _ in protection }
        func outputTrim(_ lane: Int) -> Double { min(0, policy?.lane(lane).trimDB ?? 0) }
        var trims: [Double]
        var fixed = 0.0
        if wide {
            fixed = gain.inputPreampDB + gain.headroomAttenuationDB + gain.outputGainDB
            guard let routePlan else { return fixed }  // Virtual Speakers: no speaker trims
            fixed -= Double(routePlan.speakerOptimizerFIR?.requiredHeadroomDB ?? 0)
            trims = routePlan.programLayout.roles.enumerated().filter { $0.element != .lowFrequencyEffects }.map {
                Double(routePlan.speakerCalibrations[$0.element]?.trimDB ?? 0)
                    + outputTrim($0.offset)
            }
        } else {
            trims = [stereoAlignment?.left.trimDB ?? 0, stereoAlignment?.right.trimDB ?? 0].enumerated().map {
                $0.element + outputTrim($0.offset)
            }
        }
        return trims.isEmpty ? fixed : fixed + n60_measure_power_mean_db(trims, UInt64(trims.count))
    }

    /// `dynamics` with the seat level the contour uses in a stereo or a wide (N-channel, binaural) graph.
    func resolvingSeatLevel(
        _ dynamics: DynamicsConfiguration, wide: Bool, inputs: LiveGraphInputs? = nil,
        routePlan: LiveNChannelOutputRoutePlan? = nil, virtualSpeakers: Bool = false
    ) -> DynamicsConfiguration {
        var resolved = dynamics
        resolved.loudnessContour.calibratedSeatLevelDB =
            dynamics.loudnessContour.levelSource == .calibrated
            ? seatProgrammeLevelDB(
                wide: wide, dynamics: dynamics, inputs: inputs, routePlan: routePlan, virtualSpeakers: virtualSpeakers)
            : nil
        resolved.loudnessContour.laterVolumeDB =
            resolved.loudnessContour.renderedLevelSource == .systemVolume ? contourLaterVolumeDB(wide: wide) : nil
        resolved.loudnessContour.reservesIntegratedBoost = seatLevel.isEnabled
        return resolved
    }

    /// The estimated level at the seat for Meters; nil hides it (flag off, no usable calibration, muted, volume or loudness
    /// unknown). `outputLUFS` is the short-term loudness at the output, which already holds the software volume.
    func estimatedSeatLevelDB(outputLUFS: Double?) -> Double? {
        guard let outputLUFS, let offset = usableSeatOffsetDB, let deviceDB = seatDeviceVolumeDB,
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
        let resolved = resolvingSeatLevel(dynamicsConfiguration, wide: wide).loudnessContour
        let target = SeatLevelState.Target(
            levelDB: resolved.calibratedSeatLevelDB, laterVolumeDB: resolved.laterVolumeDB, wide: wide)
        guard seatLevel.published != target else { return }
        if seatLevel.retryTarget != target {
            seatLevel.retryTarget = target
            seatLevel.retriesLeft = SeatLevelState.maximumRetries
        }
        do {
            let follows = contour.levelSource == .calibrated || (seatLevel.isEnabled && contour.levelSource == .systemVolume)
            if contour.enabled, follows { try publishSeatLevel(target) }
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

    private func publishSeatLevel(_ target: SeatLevelState.Target) throws {
        if let session = transportSession {
            try publishStereoGraph(to: session, masterGainLinear: currentMasterSoftwareGain)
        } else if let session = nChannelTransportSession {
            // A live treatment or Quiet Zone stage: only posts, so a volume step can never rebuild the graph under it.
            let treated = session.mimoStageAttached || session.hostsQuietZone
            // One parameter of the running graph: a post, which never rebuilds it and leaves a live treatment stage alone.
            // With Automatic Headroom the reserved gain moves too, so that takes the full configuration below.
            if !dynamicsConfiguration.automaticHeadroom.enabled, var configuration = session.currentGraphConfiguration,
               configuration.replaceContourLevel(target) {
                do {
                    try session.republishGraph(configuration, postOnly: true)
                    return
                } catch {
                    if treated { throw error }
                }
            }
            // The source or the reserve changed: the full configuration, posted when a treatment stage is attached so it is
            // never disarmed from here. `holdTopologyForSeatLevel` keeps the stages the same, so the post is accepted.
            if treated {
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
    /// E30 S5: System Volume follows a volume after the graph, so with Automatic Headroom its reserve moves with that volume.
    mutating func holdTopologyForSystemVolume(_ dynamics: DynamicsConfiguration, followsLaterVolume: Bool) {
        guard followsLaterVolume, dynamics.loudnessContour.levelSource == .systemVolume, stages.loudness != nil else { return }
        keepsHeadroomStage = dynamics.automaticHeadroom.enabled
    }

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
    /// Changes the level a wide graph's LOUDNESS block plays at: [33] with Calibrated Level, [13] with System Volume (the
    /// graph's own master gain is 1 there). False when the block plays another source: then the full configuration is due.
    mutating func replaceContourLevel(_ target: SeatLevelState.Target) -> Bool {
        guard var loudness = programDSP?.stages.loudness, loudness.count >= 32 else { return false }
        if let level = target.levelDB {
            guard loudness.count == 34, loudness[9] == 2 else { return false }
            loudness[33] = Float(level)
        } else if let later = target.laterVolumeDB {
            guard loudness[9] == 0 else { return false }
            loudness[13] = Float(n60_measure_volume_contour_gain(1, later))
        } else {
            return false
        }
        programDSP?.stages.loudness = loudness
        return true
    }
}
