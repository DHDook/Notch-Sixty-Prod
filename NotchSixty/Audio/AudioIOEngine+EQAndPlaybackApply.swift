import CoreAudio
import Foundation

// E23 S4 part 3: stereo EQ and playback-control application, moved verbatim from AudioIOEngine.swift (no behaviour change).
extension AudioIOEngine {
    func legacyEQConfiguration(from configuration: StereoEQConfiguration) -> EQConfiguration {
        EQConfiguration(
            phaseMode: configuration.phaseMode,
            bypassed: configuration.bypassed,
            bands: configuration.sessionEditableBands
        )
    }

    func processingIsBypassed(_ configuration: PlaybackControlConfiguration) -> Bool {
        FIRUpdatePolicy.isRawBypassed(configuration)
    }

    func validateStereoEQStorage(_ configuration: StereoEQConfiguration) throws {
        try configuration.validateStorage(sampleRate: transportSession?.outputFormat.sampleRate)
    }

    func applyStereoEQConfiguration(
        _ configuration: StereoEQConfiguration, forceRepublish: Bool = false
    ) throws {
        try validateStereoEQStorage(configuration)
        transportSession?.linearFadeForEQRepublish = true
        nChannelTransportSession?.linearFadeForEQRepublish = true
        binauralHeadphoneTransportSession?.linearFadeForEQRepublish = true
        binauralHeadphoneTransportSession?.linearFadeOnlyAtEqualDelay = true
        defer {
            transportSession?.linearFadeForEQRepublish = false
            nChannelTransportSession?.linearFadeForEQRepublish = false
            binauralHeadphoneTransportSession?.linearFadeForEQRepublish = false
            binauralHeadphoneTransportSession?.linearFadeOnlyAtEqualDelay = false
        }
        // E27 S3b: an active audition replaces what is rendered, never what is stored.
        let rendered = eqAudition.map { configuration.auditioned($0) } ?? configuration
        let receipt = try publishing {
            if immutableSemanticTransportActive, forceRepublish || rendered != renderStereoEQConfiguration {
                try requireLiveGraphEdits()
                var inputs = currentLiveGraphInputs
                inputs.stereoEQ = rendered
                try republishLiveGraph(inputs)
            }

            if let session = transportSession {
                let graph = try rendered.makeGraphSnapshotStorage(
                    sampleRate: session.outputFormat.sampleRate,
                    gainConfiguration: gainConfiguration,
                    bassManagementConfiguration: renderBassManagementConfiguration(),
                    dynamicsConfiguration: renderDynamicsConfiguration(),
                    playbackConfiguration: playbackControlConfiguration,
                    masterGainLinear: currentMasterSoftwareGain
                )

                if processingIsBypassed(playbackControlConfiguration) {
                    // The raw path is already active. Update state without rotating FIR
                    // programs or fading an audibly identical raw graph.
                    try applyAudioUnitRackLatency(to: &graph.value)
                try session.publishDSPGraph(graph)
                    programs.setActiveEQFIRProgram(nil)
                    programs.setLinearPhaseDesignInfo(nil)
                } else {
                    var preparedEQFIRProgram: PreparedEQFIRProgram?
                    if rendered.requiresEQFIRProgram && !rendered.bypassed {
                        let prepared = try prepareEQFIRProgram(rendered, for: session)
                        preparedEQFIRProgram = prepared
                        programs.setLinearPhaseDesignInfo(prepared.designInfo)
                        try attachEQFIRProgram(prepared, to: &graph.value)
                    } else {
                        programs.setLinearPhaseDesignInfo(nil)
                    }

                    try attachActiveRoomCorrectionProgramIfNeeded(
                        to: &graph.value,
                        playbackConfiguration: playbackControlConfiguration
                    )

                    let leavingEQFIR = activeEQFIRProgram != nil
                        && (!rendered.requiresEQFIRProgram || rendered.bypassed)
                    let enteringOrReplacingEQFIR = preparedEQFIRProgram != nil
                    if leavingEQFIR || enteringOrReplacingEQFIR {
                        try applyAudioUnitRackLatency(to: &graph.value)
                    try session.transitionDSPGraph(graph)
                    } else {
                        try applyAudioUnitRackLatency(to: &graph.value)
                try session.publishDSPGraph(graph)
                    }
                    programs.setActiveEQFIRProgram(preparedEQFIRProgram)
                }
            } else {
                programs.setActiveEQFIRProgram(nil)
                programs.setLinearPhaseDesignInfo(nil)
            }
        }

        commitStereoEQConfiguration(configuration, after: receipt)
        commitEQConfiguration(legacyEQConfiguration(from: configuration), after: receipt)
        clearLastErrorUnlessHeld()
    }

    func applyPlaybackControlConfiguration(_ configuration: PlaybackControlConfiguration) throws {
        guard configuration.balance.isFinite,
              PlaybackControlConfiguration.balanceRange.contains(configuration.balance) else {
            throw PlaybackControlConfigurationError.invalidBalance(configuration.balance)
        }
        guard configuration.interChannelDelayMs.isFinite,
              PlaybackControlConfiguration.interChannelDelayRange.contains(configuration.interChannelDelayMs) else {
            throw PlaybackControlConfigurationError.invalidInterChannelDelay(configuration.interChannelDelayMs)
        }
        guard configuration.upmixStrength.isFinite,
              PlaybackControlConfiguration.upmixStrengthRange.contains(configuration.upmixStrength) else {
            throw PlaybackControlConfigurationError.invalidUpmixStrength(configuration.upmixStrength)
        }
        // E38 S27 part 3 (G162): Mono puts the IMAGE stage in or takes it out under the same programme, so it fades linearly.
        let previousStereoFade = transportSession?.linearFadeForEQRepublish ?? false
        let previousNChannelFade = nChannelTransportSession?.linearFadeForEQRepublish ?? false
        let previousBinauralFade = binauralHeadphoneTransportSession?.linearFadeForEQRepublish ?? false
        if configuration.differsOnlyInMono(from: playbackControlConfiguration) {
            transportSession?.linearFadeForEQRepublish = true
            nChannelTransportSession?.linearFadeForEQRepublish = true
            binauralHeadphoneTransportSession?.linearFadeForEQRepublish = true
        }
        defer {
            transportSession?.linearFadeForEQRepublish = previousStereoFade
            nChannelTransportSession?.linearFadeForEQRepublish = previousNChannelFade
            binauralHeadphoneTransportSession?.linearFadeForEQRepublish = previousBinauralFade
        }
        let receipt = try publishing {
            if immutableSemanticTransportActive, configuration != playbackControlConfiguration {
                try requireLiveGraphEdits()
                var inputs = currentLiveGraphInputs
                inputs.playback = configuration
                try republishLiveGraph(inputs)
            }

            if let session = transportSession {
                let graph = try renderStereoEQConfiguration.makeGraphSnapshotStorage(
                    sampleRate: session.outputFormat.sampleRate,
                    gainConfiguration: gainConfiguration,
                    bassManagementConfiguration: renderBassManagementConfiguration(),
                    dynamicsConfiguration: renderDynamicsConfiguration(),
                    playbackConfiguration: configuration,
                    masterGainLinear: currentMasterSoftwareGain
                )

                let wasBypassed = processingIsBypassed(playbackControlConfiguration)
                let willBeBypassed = processingIsBypassed(configuration)

                if !willBeBypassed {
                    if FIRUpdatePolicy.shouldPrepareEQFIR(
                        stereoEQ: renderStereoEQConfiguration,
                        playback: configuration
                    ) {
                        if activeEQFIRProgram == nil {
                            let prepared = try prepareEQFIRProgram(renderStereoEQConfiguration, for: session)
                            programs.setActiveEQFIRProgram(prepared)
                            programs.setLinearPhaseDesignInfo(prepared.designInfo)
                        }
                        try attachActiveEQFIRProgramIfNeeded(
                            to: &graph.value,
                            stereoConfiguration: renderStereoEQConfiguration,
                            playbackConfiguration: configuration
                        )
                    }

                    if roomCorrectionConfiguration.isActiveOnStereoKernel {
                        guard let filter = roomCorrectionConfiguration.filter else {
                            throw RoomCorrectionConfigurationError.filterRequired
                        }
                        if activeRoomCorrectionProgram == nil {
                            programs.setActiveRoomCorrectionProgram(try prepareRoomCorrectionProgram(filter, for: session))
                        }
                        try attachActiveRoomCorrectionProgramIfNeeded(
                            to: &graph.value,
                            playbackConfiguration: configuration
                        )
                    }

                    if speakerIRConfiguration.enabled {
                        guard let filter = speakerIRConfiguration.filter else {
                            throw SpeakerIRConfigurationError.filterRequired
                        }
                        if activeSpeakerIRProgram == nil {
                            programs.setActiveSpeakerIRProgram(try prepareSpeakerIRProgram(filter, for: session))
                        }
                        try attachActiveSpeakerIRProgramIfNeeded(
                            to: &graph.value,
                            playbackConfiguration: configuration
                        )
                    }
                }

                let auditionModeChanged = playbackControlConfiguration.auditionMode != configuration.auditionMode
                if wasBypassed != willBeBypassed || auditionModeChanged {
                    try applyAudioUnitRackLatency(to: &graph.value)
                    try session.transitionDSPGraph(graph)
                } else {
                    try applyAudioUnitRackLatency(to: &graph.value)
                try session.publishDSPGraph(graph)
                }
            }
        }

        commitPlaybackControlConfiguration(configuration, after: receipt)
        clearLastErrorUnlessHeld()
        scheduleMonoStageRelease(for: configuration)
    }

    /// E38 S27 part 2 (G98): how long the parked IMAGE stage stays after Mono goes off. The glide is 5 ms and the park
    /// window is reached in about 60 ms; the core parks (and snaps a stalled float smoother, G96) within about 55 ms at every rate; this leaves a wide margin before the stage is dropped from the graph.
    static var monoStageReleaseDelay: Duration = .milliseconds(500)

    /// Drops the held IMAGE stage once Mono has been off long enough for the glide to finish. The stage is parked and bit
    /// exact by then, so the graph swap (a linear fade between two equal signals, see `differsOnlyInMono`) is silent. Mono
    /// coming back on, or a newer edit, cancels the pending drop.
    func scheduleMonoStageRelease(for configuration: PlaybackControlConfiguration) {
        eqOffMain.monoRelease?.cancel()
        eqOffMain.monoRelease = nil
        guard configuration.monoStageHeld, !configuration.monoOutput else { return }
        eqOffMain.monoRelease = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.monoStageReleaseDelay)
            guard !Task.isCancelled, let self else { return }
            var released = self.playbackControlConfiguration
            guard released.monoStageHeld, !released.monoOutput else { return }
            released.monoStageHeld = false
            try? self.applyPlaybackControlConfiguration(released)
        }
    }
}
