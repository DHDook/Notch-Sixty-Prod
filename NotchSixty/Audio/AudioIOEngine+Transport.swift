import CoreAudio
import Foundation

// E23 S4 part 2: transport start, build (stereo, routed, N-channel, binaural) and teardown,
// moved verbatim from AudioIOEngine.swift (no behaviour change).
extension AudioIOEngine {
    func start(resetProcessingSessionCounters: Bool) throws {
        guard lifecycle.state == .idle else { return }
        try refreshOutputDevices()
        guard let output = selectedOutputDevice else {
            let error = AudioRouteSelectionError.outputDeviceUnavailable(uid: routeConfiguration.selectedOutputUID ?? "No output selected")
            setLastError(error.localizedDescription)
            throw error
        }
        try requireOutputGroupPresent()  // E39 S5
        if !transport.processingOffHold { try requireStoredCrossoverForStart() }  // E39 S6d: refused from idle, nothing opened

        if resetProcessingSessionCounters {
            transport.resetProcessingSessionCounters()
        }
        // E23 S8: another app holds the output exclusively; wait for it instead of failing.
        if holdIfOutputHeldByAnotherApp(output) { return }

        do {
            try setLifecycle(.requestingPermission)
            try setLifecycle(.creatingTap)
            try buildTransport(output: output)
            try setLifecycle(.creatingAggregate)
            try setLifecycle(.openingOutput)
            try setLifecycle(.starting)
            try setLifecycle(.running)
            try monitorSelectedOutput(output)
            try syncMasterVolumeMonitorToSelectedOutput()
            volumeSafety.switchToUndo = nil  // E30 S5: this start was not refused
            setLastError(exclusiveRestoreMessageAfterRebuild())
        } catch {
            tearDownTransport(fadeOut: false)
            if ExclusiveOutputAccess.isExclusiveAccessRefusal(error), exclusiveHolder(of: output) != nil {
                // E23 S8: start-up states cannot enter the hold directly; settle in idle, then wait for the device.
                settleIdleAfterStartRefusal()
                if holdIfExclusiveAccessRefused(error, output: output) { return }
            }
            forceFailedState(error)
            if let named = exclusiveSourceRefusalMessage(error, output: output) { setLastError(named) }  // G74
            throw error
        }
    }

    func setLifecycle(_ nextState: AudioLifecycleState) throws {
        let leavingHold = lifecycle.state == .outputHeldByAnotherApp && nextState != .outputHeldByAnotherApp
        try lifecycle.transition(to: nextState)
        if nextState == .failed { transport.setProcessingOffHold(false) }  // E38 I6 fix: a failure shows as such
        mirrorLifecycleState()
        mainsHumTracker.update(engine: self)  // E38 S49 (G191)
        // E23 S8 (G73): every exit from the hold puts back the device mute or volume the hold set.
        if leavingHold { exclusiveHoldEnded(next: nextState) }
        endGroupWaitIfLeft(for: nextState)  // E39 S6i (G112)
        transport.lifecycleObserver?(nextState)  // E38 I6: the processing-off silence tap follows the lifecycle
    }

    func buildTransport(output requested: AudioOutputDevice) throws {
        try requireCrossoverForBuild(output: requested)  // E39 S6d
        let output = try prepareOutputGroup(for: requested)  // E39 S5: common rate and buffer on every member
        noteBuiltRates(leader: output)
        applyVolumeSafetyBeforeBuild()  // E30 S5
        #if DEBUG
        try transport.buildTransportInterceptorForTesting?(output)
        #endif
        guard output.nominalSampleRate <= RateCapacity.supportedMaximumSampleRate else {
            throw CoreAudioTransportError.sampleRateAboveSupportedMaximum(
                rate: output.nominalSampleRate, maximum: RateCapacity.supportedMaximumSampleRate)
        }
        applyLowLatencyOutputProfile(to: output)
        applyUserOutputBuffer(to: output)  // E38 I13: no-op while the low-latency profile owns the size
        if let headphone = headphoneDeviceProfileConfiguration, headphone.enabled {
            if outputDeviceProfileConfiguration?.enabled == true {
                throw HeadphoneDeviceProfileError.speakerProfileConflict
            }
            if headphone.spatialMode == .virtualSpeakers {
                try buildBinauralHeadphoneTransport(output: output, profile: headphone)
            } else {
                try buildStereoTransport(output: output)
            }
            return
        }
        if let routing = speakerRoutingConfiguration, routing.enabled {
            try buildRoutedTransport(output: output, routing: routing)
            return
        }
        if outputDeviceProfileConfiguration?.enabled == true {
            try buildNChannelTransport(output: output)
            return
        }
        try buildStereoTransport(output: output)
    }

    /// E8 S4: the graph configuration of a routed session: the program lanes and sub lanes the N-channel path
    /// builds, with the routing compiled onto them (ROUTE, XOVER, delay alignment, per-output protection).
    func makeRoutedGraphConfiguration(
        routing: SpeakerRoutingConfiguration,
        routePlan: LiveNChannelOutputRoutePlan,
        sampleRate: Double,
        inputs: LiveGraphInputs,
        deviceLatencySeconds: [String: Double] = [:],
        requestPhaseDesigns: Bool = true
    ) throws -> UnifiedGraphConfiguration {
        guard let shape = UnifiedGraphLayoutShape(roles: routePlan.programLayout.roles) else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.laneCountMismatch)
        }
        let program = try makeUnifiedProgramDSP(
            sampleRate: sampleRate, shape: shape, virtualSpeakers: false,
            subwooferCount: Int(routePlan.subwooferCount), inputs: inputs, routePlan: routePlan)
        // The routing's sub sources decide the sub lanes; bass management supplies their crossover and trims.
        var bass = renderBassManagementConfiguration(inputs.bass)
        bass.enabled = routePlan.subwooferCount > 0
        switch UnifiedGraphTranslator.nChannelEligibility(
            routePlan: routePlan, sampleRate: sampleRate, gainConfiguration: inputs.gain,
            bassManagementConfiguration: bass, programDSP: program
        ) {
        case .success(var base):
            // The user's protection moves from the program lanes to every output lane (the compiler gives each
            // output its own PROTECTION stage, aligned in latency); a program-lane limiter would run on cleared lanes.
            if base.protection == nil, let moved = base.programDSP?.protection { base.protection = moved }
            base.programDSP?.protection = nil
            // The bridge reads the output lanes as the last `routedOutputPhysicalChannels.count` graph lanes, so the
            // compiled routing must have exactly that many (it does by construction; this keeps it so).
            guard routing.outputEndpoints.count == routePlan.routedOutputPhysicalChannels.count else {
                throw LiveNChannelTransportError.routingRefused("the routing outputs do not match the output plan.")
            }
            return try compileRoutedAttachingTreatment(
                routing, onto: base, deviceLatencySeconds: deviceLatencySeconds, phaseBass: inputs.bass,
                phaseDynamics: inputs.dynamics, restoreLanes: Self.restoreLaneCount(routePlan: routePlan),
                requestPhaseDesigns: requestPhaseDesigns)
        case .failure(let reason): throw LiveNChannelTransportError.unifiedGraphRejected(reason)
        }
    }

    /// Checks that apply to any enabled routing, whether it is being set or started.
    func validateSpeakerRoutingActivation(_ routing: SpeakerRoutingConfiguration) throws {
        try routing.requireActivation(
            bassOn: bassManagementConfiguration.enabled,
            headphoneProfileOn: headphoneDeviceProfileConfiguration?.enabled == true,
            legacyRoutingOn: multiOutputRoutingConfiguration?.enabled == true)
    }

    /// Volume and Mute act on the selected output: a group's silent leader that has its own would keep them from the
    /// speakers. Asked of the device, not of the cache, which says software-only until a sync has succeeded.
    private func requireSpeakersHearVolume(leader: AudioOutputDevice, routing: SpeakerRoutingConfiguration) throws {
        guard !routing.outputEndpoints.contains(where: { $0.deviceUID == leader.uid }) else { return }
        let capabilities = try masterVolumeController.inspect(deviceID: leader.deviceID).capabilities
        if capabilities.controlMode == .device || capabilities.usesDeviceMute {
            throw OutputDeviceProfileError.silentLeaderHasOwnVolume(leader.name)
        }
    }

    /// E8 S4: sets (or, with nil, clears) the speaker routing. Idle, it just stores it. Running, an edit that keeps
    /// the same outputs and subwoofer sources (crossover corners, gains, trims, delays, EQ) is republished to the
    /// graph, which posts gain changes over 5 ms and fades a family or order change; any other change is a
    /// session-kind change and reconfigures with the shutdown fade. Throws, leaving the routing and the running
    /// session as they were, when the routing cannot run.
    func replaceSpeakerRoutingConfiguration(_ configuration: SpeakerRoutingConfiguration?) throws {
        let active = configuration?.enabled == true
        if let configuration, active { try validateSpeakerRoutingActivation(configuration) }
        guard configuration != speakerRoutingConfiguration else { return }
        let wasActive = speakerRoutingConfiguration?.enabled == true
        if lifecycle.state == .outputHeldByAnotherApp {
            // E23 G90: nothing of ours plays; store it, then mute the held device if it now feeds a crossover.
            transport.setSpeakerRoutingConfiguration(configuration)
            refreshExclusiveHold()
            return
        }
        // G144: an edit that would be refused at the rebuild is refused now, while the old routing still plays. An edit
        // of the same outputs cannot silence the leader. The group and leader are the new routing's.
        if let configuration, active, lifecycle.state != .idle, lifecycle.state != .failed,
           !wasActive || configuration.outputEndpoints != speakerRoutingConfiguration?.outputEndpoints
            || configuration.outputGroup != speakerRoutingConfiguration?.outputGroup,
           FeatureFlags().isEnabled(.multiDAC),
           let group = OutputGroupTransportPlanner.group(
               published: recovery.publishedOutputGroup, routing: configuration,
               selectedUID: routeConfiguration.selectedOutputUID),
           let leader = outputDevices.first(where: { $0.uid == group.leaderUID }) {
            try requireSpeakersHearVolume(leader: leader, routing: configuration)
        }
        guard lifecycle.state != .idle, active || wasActive else {
            transport.setSpeakerRoutingConfiguration(configuration)
            clearLastErrorUnlessHeld()
            return
        }
        if let configuration, active, let current = speakerRoutingConfiguration, wasActive,
           let session = nChannelTransportSession, session.routePlan.isRouted, liveGraphEditsAvailable,
           current.outputEndpoints == configuration.outputEndpoints,
           current.subwooferSourceCount == configuration.subwooferSourceCount,
           current.programLayout == configuration.programLayout {
            try republishLiveGraph(currentLiveGraphInputs, routing: configuration)
            transport.setSpeakerRoutingConfiguration(configuration)
            clearLastErrorUnlessHeld()
            return
        }
        transport.setSpeakerRoutingConfiguration(configuration)
        clearLastErrorUnlessHeld()
        scheduleSampleRateReconfiguration(countsAsSampleRateChange: false, fadeOut: true, settleDelay: 0.03)
    }

    func buildRoutedTransport(output: AudioOutputDevice, routing: SpeakerRoutingConfiguration) throws {
        try validateSpeakerRoutingActivation(routing)
        prepareCommissioningForStart(routing: routing, deviceUID: output.uid)
        try validateLiveNChannelActivation()
        try requireNoCrossoverAudition(bassManagementConfiguration)
        // The program layout is the routing's own (5.1 and so on), an enabled Output Device Profile's, else stereo. The
        // routing owns every physical output, so the profile's speaker and subwoofer assignments are not used.
        let layout = routedProgramLayout
        let routePlan = try routing.makeLivePlan(
            programLayout: layout,
            availableDevices: outputDevices,
            sampleRate: output.nominalSampleRate,
            selectedOutputUID: output.uid,
            bassManagementEnabled: routing.subwooferSourceCount > 0,
            allowsSilentReference: activeOutputGroup != nil  // the leader may only give the clock (E39 S6c, G119)
        )
        // E39 S6c (G144), before anything plays.
        if activeOutputGroup != nil { try requireSpeakersHearVolume(leader: output, routing: routing) }
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraphStorage(
            routePlan: routePlan,
            sampleRate: output.nominalSampleRate,
            gainConfiguration: gainConfiguration,
            bassManagementConfiguration: bassManagementConfiguration
        )
        let configuration = try makeRoutedGraphConfiguration(
            routing: routing, routePlan: routePlan, sampleRate: output.nominalSampleRate,
            inputs: currentLiveGraphInputs)
        let request = RoutedSessionRequest(
            output: output, routePlan: routePlan, renderGraph: renderGraph, outputGain: currentMasterSoftwareGain,
            audioUnitRack: stagedAudioUnitRack, configuration: configuration, outputSilenced: transport.processingOffHold)
        let session = try makeRoutedSession(request)
        observeSatelliteChanges(of: session)
        programs.clearAll()
        nChannelTransportSession = session
    }

    func validateLiveNChannelActivation() throws {
        if multiOutputRoutingConfiguration?.enabled == true {
            throw OutputDeviceProfileError.legacyPhysicalRoutingConflict
        }
        if !speakerDriverProcessingConfiguration.isNeutral {
            throw LiveNChannelTransportError.unsupportedActiveDSP("per-driver speaker processing")
        }
        if bassManagementConfiguration.physicalOutputMode != nil {
            throw LiveNChannelTransportError.unsupportedActiveDSP("physical crossover routing")
        }
    }

    /// E8 S11b: true when the session is stereo plus 1 to 8 subs on the unified graph, unrouted, so the stereo
    /// crossover's monitor mode, phase-alignment all-pass and filter family fold into its bass management.
    func foldsStereoCrossover(
        routePlan: LiveNChannelOutputRoutePlan, bass: BassManagementConfiguration, requiresRackFree: Bool = false
    ) -> Bool {
        guard bass.enabled, !routePlan.isRouted, routePlan.subwooferCount >= 1,
              !(requiresRackFree && stagedAudioUnitRack != nil),
              let shape = UnifiedGraphLayoutShape(roles: routePlan.programLayout.roles),
              shape.laneCount == 2, shape.lfeLane == nil else { return false }
        return true
    }

    /// Where the crossover does not fold, its monitor audition and single-sub phase alignment have no stage to run in.
    func requireNoCrossoverAudition(_ bass: BassManagementConfiguration) throws {
        if bass.subPhaseAlignmentEnabled {
            throw LiveNChannelTransportError.unsupportedActiveDSP("single-sub phase alignment")
        }
        if bass.monitorMode != .recombined {
            throw LiveNChannelTransportError.unsupportedActiveDSP("stereo crossover monitor audition")
        }
    }

    func buildNChannelTransport(output: AudioOutputDevice) throws {
        guard let profile = outputDeviceProfileConfiguration, profile.enabled else {
            throw OutputDeviceProfileError.profileDisabled
        }
        try validateLiveNChannelActivation()
        let routePlan = try profile.makeLivePlan(
            availableDevices: outputDevices,
            sampleRate: output.nominalSampleRate,
            selectedOutputUID: output.uid,
            bassManagementEnabled: bassManagementConfiguration.enabled
        )
        let foldsCrossover = foldsStereoCrossover(
            routePlan: routePlan, bass: renderBassManagementConfiguration(), requiresRackFree: true)
        if !foldsCrossover { try requireNoCrossoverAudition(bassManagementConfiguration) }
        let graph = try LiveNChannelRenderGraphCompiler.makeGraphStorage(
            routePlan: routePlan,
            sampleRate: output.nominalSampleRate,
            gainConfiguration: gainConfiguration,
            bassManagementConfiguration: bassManagementConfiguration
        )
        let ancSplitter = hostedQuietZoneSplitter(routePlan: routePlan, sampleRate: output.nominalSampleRate)
        // E23 K1: the graph is the only renderer. Stereo-class DSP runs on it or activation throws the named reason;
        // nothing is dropped and no unprocessed audio plays.
        guard let shape = UnifiedGraphLayoutShape(roles: routePlan.programLayout.roles) else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.laneCountMismatch)
        }
        let programDSP = try makeUnifiedProgramDSP(
            sampleRate: output.nominalSampleRate, shape: shape, virtualSpeakers: false,
            subwooferCount: Int(routePlan.subwooferCount), foldStereoCrossover: foldsCrossover, routePlan: routePlan)
        var graphConfiguration: UnifiedGraphConfiguration
        switch UnifiedGraphTranslator.nChannelEligibility(
            routePlan: routePlan,
            sampleRate: output.nominalSampleRate,
            gainConfiguration: gainConfiguration,
            bassManagementConfiguration: bassManagementConfiguration,
            programDSP: programDSP,
            ancHostFeed: ancSplitter != nil,
            userOutputGain: currentMasterSoftwareGain
        ) {
        case .success(let configuration): graphConfiguration = configuration
        case .failure(let reason): throw LiveNChannelTransportError.unifiedGraphRejected(reason)
        }
        attachStagedMIMOTreatment(to: &graphConfiguration)
        applyCrossoverPhase(
            to: &graphConfiguration, bass: bassManagementConfiguration, sampleRate: output.nominalSampleRate,
            restoreLanes: Self.restoreLaneCount(routePlan: routePlan))
        let session = try CoreAudioNChannelTransportSession(
            selectedOutput: output,
            routePlan: routePlan,
            renderGraph: graph,
            outputGain: currentMasterSoftwareGain,
            audioUnitRack: stagedAudioUnitRack,
            unifiedGraphConfiguration: graphConfiguration,
            ancFeedSplitter: ancSplitter,
            outputSilenced: transport.processingOffHold
        )
        programs.clearAll()
        nChannelTransportSession = session
        adoptQuietZoneReferenceHost()
    }

    /// E26 S7b2c: a new profile session starts with fresh reference rings, so the anchor fan-out restarts and the
    /// speaker-drive demand is re-applied to the new feed (a no-op unless the profile session hosts Quiet Zone).
    func adoptQuietZoneReferenceHost() {
        speakerDrive.resetAnchorFanout()
        applySpeakerDriveDemand()
    }

    /// E26 S7b2: the bus splitter the Quiet Zone feed renders through, for a profile session that is class A (two mains
    /// plus one sub output) with `e26.sub-aware-anc` on; nil otherwise, which leaves the graph exactly as before. The
    /// splitter is the app's own mains-plus-sub design from the active bass management.
    func hostedQuietZoneSplitter(
        routePlan: LiveNChannelOutputRoutePlan, sampleRate: Double
    ) -> N60SpeakerBusSplitterSnapshot? {
        // A routed session (the ROUTE stage owns every physical output) never hosts Quiet Zone in v1 (gap G18).
        guard FeatureFlags().isEnabled(.subAwareAnc), bassManagementConfiguration.enabled, !routePlan.isRouted,
              routePlan.subwooferCount == 1, routePlan.programLayout.roles.count == 2 else { return nil }
        var bass = bassManagementConfiguration
        bass.physicalOutputMode = .mainsSub
        return try? bass.makeSpeakerBusSplitterSnapshot(sampleRate: sampleRate)
    }

    func validateBinauralHeadphoneActivation() throws {
        if multiOutputRoutingConfiguration?.enabled == true {
            throw HeadphoneDeviceProfileError.legacyPhysicalRoutingConflict
        }
        if outputDeviceProfileConfiguration?.enabled == true {
            throw HeadphoneDeviceProfileError.speakerProfileConflict
        }
        if !speakerDriverProcessingConfiguration.isNeutral {
            throw LiveNChannelTransportError.unsupportedActiveDSP("per-driver speaker processing")
        }
        if bassManagementConfiguration.enabled
            || bassManagementConfiguration.physicalOutputMode != nil
            || bassManagementConfiguration.subPhaseAlignmentEnabled
            || bassManagementConfiguration.monitorMode != .recombined {
            throw LiveNChannelTransportError.unsupportedActiveDSP("speaker bass management in Virtual Speakers mode")
        }
        if roomCorrectionConfiguration.enabled {
            throw LiveNChannelTransportError.unsupportedActiveDSP("speaker room correction in Virtual Speakers mode")
        }
        if speakerIRConfiguration.enabled {
            throw LiveNChannelTransportError.unsupportedActiveDSP("Speaker IR in Virtual Speakers mode")
        }
    }

    func buildBinauralHeadphoneTransport(
        output: AudioOutputDevice,
        profile: HeadphoneDeviceProfileConfiguration
    ) throws {
        try validateBinauralHeadphoneActivation()
        let selected = try profile.validateForActivation(
            availableDevices: outputDevices,
            selectedOutputUID: output.uid,
            sampleRate: output.nominalSampleRate
        )
        let source = try profile.resolveProgramSource(
            availableDevices: outputDevices,
            selectedOutput: selected
        )
        guard source.supports(sampleRate: output.nominalSampleRate) else {
            throw BinauralHeadphoneTransportError.sampleRateMismatch(
                source: source.nominalSampleRate, output: output.nominalSampleRate
            )
        }
        guard let reference = profile.binauralProfile else {
            throw HeadphoneDeviceProfileError.binauralProfileRequired
        }
        // HRIRs measured at another rate are converted off the realtime path
        // rather than refusing to start after a nominal-rate change.
        let asset = try binauralAssetCache.asset(
            for: reference, sampleRate: output.nominalSampleRate, store: binauralProfileAssetStore)
        transport.setRenderedBinauralProfile(reference)
        let prepared = try asset.prepare(for: profile.programLayout)
        let headphoneSnapshot = try profile.makeRealtimeSnapshot(
            sampleRate: output.nominalSampleRate
        )
        let combinedGainDB = gainConfiguration.inputPreampDB
            + gainConfiguration.headroomAttenuationDB
            + gainConfiguration.outputGainDB
        let programGain = DSPGainConfiguration.linearGain(forDB: combinedGainDB)
        guard programGain.isFinite, programGain > 0, programGain <= 16 else {
            throw BinauralHeadphoneTransportError.bridgeAllocationFailed
        }
        // E23 K1: the core renders binaural, headphone DSP and protection. A setup it cannot reproduce ends the start
        // with the named reason; there is no legacy pipeline to fall back to.
        let graphSpec: UnifiedGraphSpec
        let graphBaseSpec: UnifiedGraphSpec
        guard let shape = UnifiedGraphLayoutShape(roles: profile.programLayout.roles) else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.laneCountMismatch)
        }
        let programDSP = try makeUnifiedProgramDSP(
            sampleRate: output.nominalSampleRate, shape: shape, virtualSpeakers: true)
        do {
            switch UnifiedGraphTranslator.binauralBaseSpec(
                asset: asset,
                layout: profile.programLayout,
                profile: profile,
                outputChannels: UInt32(output.outputChannelCount),
                sampleRate: output.nominalSampleRate,
                headTracking: profile.headTracking?.enabled == true,
                programGain: Float(programGain)
            ) {
            case .success(let base):
                switch UnifiedGraphTranslator.binauralApplyProgram(
                    base: base, programDSP: programDSP, programGain: Float(programGain)
                ) {
                case .success(let spec):
                    graphBaseSpec = base
                    graphSpec = spec
                case .failure(let reason): throw LiveNChannelTransportError.unifiedGraphRejected(reason)
                }
            case .failure(let reason): throw LiveNChannelTransportError.unifiedGraphRejected(reason)
            }
        }
        let session = try CoreAudioBinauralHeadphoneTransportSession(
            selectedOutput: output,
            programSource: source,
            programLayout: profile.programLayout,
            preparedProfile: prepared.truncated(toTaps: Int(N60_BINAURAL_MAX_TAPS)),
            headphoneSnapshot: headphoneSnapshot,
            programGain: programGain,
            outputGain: currentMasterSoftwareGain,
            audioUnitRack: stagedAudioUnitRack,
            unifiedGraphSpec: graphSpec,
            unifiedGraphBaseSpec: graphBaseSpec,
            outputSilenced: transport.processingOffHold
        )
        programs.clearAll()
        transport.setBinauralHeadphoneSession(session)

        if let tracking = profile.headTracking, tracking.enabled {
            let controller = SpatialHeadTrackingController(
                configuration: tracking,
                asset: asset,
                layout: profile.programLayout,
                session: session
            ) { [weak self] status in
                Task { @MainActor [weak self] in
                    self?.transport.setHeadTrackingRuntimeStatus(status)
                }
            }
            transport.setHeadTrackingController(controller)
            try controller.start()
        } else {
            transport.setHeadTrackingController(nil)
            transport.setHeadTrackingRuntimeStatus(.disabled)
        }
    }

    func buildStereoTransport(output: AudioOutputDevice) throws {
        var headphoneSnapshot: N60HeadphoneDSPSnapshot?
        if let headphone = headphoneDeviceProfileConfiguration, headphone.enabled {
            _ = try headphone.validateForActivation(
                availableDevices: outputDevices,
                selectedOutputUID: output.uid,
                sampleRate: output.nominalSampleRate
            )
            guard headphone.spatialMode == .stereo else {
                throw HeadphoneDeviceProfileError.binauralRuntimeUnavailable
            }
            guard multiOutputRoutingConfiguration?.enabled != true else {
                throw HeadphoneDeviceProfileError.legacyPhysicalRoutingConflict
            }
            guard outputDeviceProfileConfiguration?.enabled != true else {
                throw HeadphoneDeviceProfileError.speakerProfileConflict
            }
            guard speakerDriverProcessingConfiguration.isNeutral else {
                throw HeadphoneDeviceProfileError.speakerProcessingConflict("per-driver speaker processing")
            }
            guard !bassManagementConfiguration.enabled else {
                throw HeadphoneDeviceProfileError.speakerProcessingConflict("speaker bass management")
            }
            guard !roomCorrectionConfiguration.enabled else {
                throw HeadphoneDeviceProfileError.speakerProcessingConflict("speaker room correction")
            }
            guard !speakerIRConfiguration.enabled else {
                throw HeadphoneDeviceProfileError.speakerProcessingConflict("Speaker IR")
            }
            headphoneSnapshot = try headphone.makeRealtimeSnapshot(sampleRate: output.nominalSampleRate)
        }

        let sameDeviceOutputPlan: SameDeviceOutputRoutePlan?
        let aggregateDeviceOutputPlan: AggregateDeviceOutputRoutePlan?
        if let routing = multiOutputRoutingConfiguration, routing.enabled {
            if routing.usesMultiplePhysicalDevices {
                let plan = try routing.makeAggregateDevicePlan(
                    availableDevices: outputDevices,
                    sampleRate: output.nominalSampleRate
                )
                try plan.validateForC3LiveTransport(selectedOutputUID: output.uid)
                aggregateDeviceOutputPlan = plan
                sameDeviceOutputPlan = nil
            } else {
                let plan = try routing.makeSameDevicePlan(
                    availableDevices: outputDevices,
                    sampleRate: output.nominalSampleRate
                )
                try plan.validateForC2bLiveTransport(selectedOutputUID: output.uid)
                sameDeviceOutputPlan = plan
                aggregateDeviceOutputPlan = nil
            }
        } else {
            sameDeviceOutputPlan = nil
            aggregateDeviceOutputPlan = nil
        }
        let speakerCrossoverMode: SpeakerCrossoverMode?
        let speakerBusSplitterSnapshot: N60SpeakerBusSplitterSnapshot?
        if physicalSpeakerBusRoutingActive {
            speakerCrossoverMode = bassManagementConfiguration.physicalOutputMode
            speakerBusSplitterSnapshot = try bassManagementConfiguration.makeSpeakerBusSplitterSnapshot(
                sampleRate: output.nominalSampleRate
            )
        } else {
            speakerCrossoverMode = nil
            speakerBusSplitterSnapshot = nil
        }
        if let plan = sameDeviceOutputPlan {
            try plan.validateForC4LiveTransport(
                selectedOutputUID: output.uid,
                crossoverMode: speakerCrossoverMode
            )
        }
        if let plan = aggregateDeviceOutputPlan {
            try plan.validateForC4LiveTransport(
                selectedOutputUID: output.uid,
                crossoverMode: speakerCrossoverMode
            )
        }
        let speakerDriverProcessingSnapshot = try speakerDriverProcessingConfiguration
            .makeRealtimeSnapshot(sampleRate: output.nominalSampleRate)
        var foldSource: AudioOutputDevice?
        var foldPlan: ProgramFoldDownPlan?
        var surroundDesign: VirtualSpeakerSurroundDesign?
        transport.setFoldMatrixInUse(nil)
        transport.setProgramSurroundStatus(.fold)
        switch programFoldBuildDecision(for: output) {
        case .standard: break
        case .tapSource(let device):
            if let reason = ProgramFoldDownPlan.incompatibility(
                sameDeviceOrAggregateOutput: sameDeviceOutputPlan != nil || aggregateDeviceOutputPlan != nil,
                headphoneProfileEnabled: headphoneSnapshot != nil) {
                throw CoreAudioTransportError.programFoldFailed(reason)
            }
            foldSource = device
            foldPlan = programFoldPlan
            surroundDesign = programSurroundDesign(for: programFoldPlan, sampleRate: output.nominalSampleRate)
            transport.setFoldMatrixInUse(programFoldPlan?.matrix)
        case .waitForSource(let uid): throw CoreAudioTransportError.programFoldFailed(.sourceUnavailable(uid: uid))
        case .refuse(let reason): throw CoreAudioTransportError.programFoldFailed(reason)
        }
        let session = try CoreAudioTransportSession(
            selectedOutput: output,
            sameDeviceOutputPlan: sameDeviceOutputPlan,
            aggregateDeviceOutputPlan: aggregateDeviceOutputPlan,
            speakerCrossoverMode: speakerCrossoverMode,
            speakerBusSplitterSnapshot: speakerBusSplitterSnapshot,
            speakerDriverProcessingSnapshot: speakerDriverProcessingSnapshot,
            audioUnitRack: stagedAudioUnitRack,
            programSource: foldSource,
            programFoldPlan: foldPlan,
            surroundDesign: surroundDesign
        )
        recordProgramSurround(session)
        // E6 S12h part 2b: a plain stereo speaker session renders the Quiet Zone on the unified graph (the ANC lane feed
        // as its EXTERNAL stage). Decided here, before the first graph is built, and never changed for the session.
        // Authorisation is unchanged: only a snapshot carrying `activeQuietZone.enabled` (an armed target) arms the feed.
        session.hostsQuietZoneFeedRequested = headphoneSnapshot == nil && foldSource == nil
            && headphoneDeviceProfileConfiguration?.enabled != true
            && outputDeviceProfileConfiguration?.enabled != true
            && multiOutputRoutingConfiguration?.enabled != true
        session.setInitialStereoAlignment(stereoAlignment)
        session.setInitialCrosstalk(speaker3DStereoParameters(sampleRate: session.outputFormat.sampleRate))
        session.setDynamicsExtras(DynamicsGraphExtras.make(
            dynamicsConfiguration, sampleRate: session.outputFormat.sampleRate, flagOn: FeatureFlags().isEnabled(.dynamicsExtras),
            restoreContext: restoreEngineContext(bass: bassManagementConfiguration, laneCount: Self.stereoRestoreLaneCount)))
        session.setInitialAnalyserTaps(installed: analyserTapsInstalled)
        try session.configureHeadphoneDSP(
            headphoneSnapshot, profile: headphoneSnapshot == nil ? nil : headphoneDeviceProfileConfiguration)
        programs.resetForNewSession()
        eqFIRCache.keepOnly(sampleRate: session.outputFormat.sampleRate)  // E38 S24: a design made off main before the start is reused
        let graph = try stereoTransportStartGraphStorage(sampleRate: session.outputFormat.sampleRate)

        if FIRUpdatePolicy.shouldPrepareEQFIR(
            stereoEQ: renderStereoEQConfiguration,
            playback: playbackControlConfiguration
        ) {
            let preparedProgram = try prepareEQFIRProgram(renderStereoEQConfiguration, for: session)
            programs.setActiveEQFIRProgram(preparedProgram)
            programs.setLinearPhaseDesignInfo(preparedProgram.designInfo)
            try attachEQFIRProgram(preparedProgram, to: &graph.value)
        } else {
            programs.setLinearPhaseDesignInfo(nil)
        }

        programs.setRoomCorrectionInactiveReason(roomCorrectionConfiguration.enabled && roomCorrectionConfiguration.lanes != nil
            ? .needsSpeakerProfile : nil)
        if roomCorrectionConfiguration.isActiveOnStereoKernel {
            guard let filter = roomCorrectionConfiguration.filter else {
                throw RoomCorrectionConfigurationError.filterRequired
            }
            try validateRoomCorrectionFilter(filter, outputSampleRate: session.outputFormat.sampleRate)
            if FIRUpdatePolicy.shouldPrepareRoomCorrection(
                roomCorrection: roomCorrectionConfiguration,
                playback: playbackControlConfiguration
            ) {
                let preparedProgram = try prepareRoomCorrectionProgram(filter, for: session)
                programs.setActiveRoomCorrectionProgram(preparedProgram)
                try attachRoomCorrectionProgram(preparedProgram, to: &graph.value)
            }
        }

        if speakerIRConfiguration.enabled {
            guard let filter = speakerIRConfiguration.filter else {
                throw SpeakerIRConfigurationError.filterRequired
            }
            try validateSpeakerIRFilter(filter, outputSampleRate: session.outputFormat.sampleRate)
            if FIRUpdatePolicy.shouldPrepareSpeakerIR(
                speakerIR: speakerIRConfiguration,
                playback: playbackControlConfiguration
            ) {
                let preparedProgram = try prepareSpeakerIRProgram(filter, for: session)
                programs.setActiveSpeakerIRProgram(preparedProgram)
                try attachSpeakerIRProgram(preparedProgram, to: &graph.value)
            }
        }

        try applyAudioUnitRackLatency(to: &graph.value)
        if transport.processingOffHold { session.setOutputSilenced(true) }  // E38 I6 fix: before IO starts
        try session.publishDSPGraph(graph)
        transport.setSession(session)
        speakerDrive.resetAnchorFanout()
        applySpeakerDriveDemand()
    }

    /// Base graph for a newly built stereo transport (start, rate change,
    /// recovery, wake). It must carry the current software master gain and
    /// mute; the realtime kernel otherwise starts at unity until the next
    /// volume change republishes the graph.
    /// On the heap (E23 G114), so it is safe on a 512 KB worker stack.
    func stereoTransportStartGraphStorage(sampleRate: Double) throws -> DSPGraphSnapshotStorage {
        try renderStereoEQConfiguration.makeGraphSnapshotStorage(
            sampleRate: sampleRate,
            gainConfiguration: gainConfiguration,
            bassManagementConfiguration: renderBassManagementConfiguration(),
            dynamicsConfiguration: renderDynamicsConfiguration(),
            playbackConfiguration: playbackControlConfiguration,
            masterGainLinear: currentMasterSoftwareGain
        )
    }

    func tearDownTransport(fadeOut: Bool, cause: TransportTeardownCause = .other) {
        let gapMute = crossoverGapMute(cause: cause)  // E39 S6f (G61)
        defer { endCrossoverGapIfAbandoned(by: cause) }
        liveGenerator = nil
        transport.setFoldMatrixInUse(nil)
        auditionOverride = nil
        // E27 S3b: an audition never outlives the transport. The stored EQ is untouched.
        if eqAudition != nil { commitEQAudition(nil, after: publishingNothing(because: "teardown, the sessions that rendered it are gone")) }
        // E28 S7d (G36): the graph dies with the transport, and so does listening and solo (Stop, output change, Quit).
        commitDynamicsListener(nil, after: publishingNothing(because: "teardown"))
        commitDynamicsSoloBands([], after: publishingNothing(because: "teardown"))
        if let controller = headTrackingController {
            controller.stop()
            transport.setHeadTrackingController(nil)
        }
        if headphoneDeviceProfileConfiguration?.enabled == true,
           headphoneDeviceProfileConfiguration?.spatialMode == .virtualSpeakers,
           headphoneDeviceProfileConfiguration?.headTracking?.enabled == true {
            transport.setHeadTrackingRuntimeStatus(.configuredStopped)
        } else {
            transport.setHeadTrackingRuntimeStatus(.disabled)
        }

        if let session = transportSession {
            let counters = session.counters()
            transport.archive(counters)
            // E4 S25 follow-up: the reference ring dies with the session; the pump must not outlive it.
            feedForwardLiveDriver.stop()
            speakerDrive.resetAnchorFanout()
            session.stop(fadeOut: fadeOut, whenSilent: gapMute)
            transport.setSession(nil)
        }
        if let session = nChannelTransportSession {
            let counters = session.counters()
            transport.archive(counters)
            // The reference ring dies with the session; the live pump must not outlive it.
            if session.hostsQuietZone {
                feedForwardLiveDriver.stop()
                speakerDrive.resetAnchorFanout()
            }
            session.stop(fadeOut: fadeOut, whenSilent: gapMute)
            nChannelTransportSession = nil
        }
        if let session = binauralHeadphoneTransportSession {
            let counters = session.counters()
            transport.archive(counters)
            session.stop(fadeOut: fadeOut, whenSilent: gapMute)
            transport.setBinauralHeadphoneSession(nil)
        }
        programs.clearActivePrograms()
        // E4 S30c: a transport rebuild clears the unmasking cuts (the session that held them is gone).
        var ambientTarget = ambientCompensationRuntimeTarget
        ambientTarget.unmaskingCutsDB = nil
        commitAmbientCompensationRuntimeTarget(ambientTarget, after: publishingNothing(because: "teardown, the next transport build reads it"))
        syncActiveQuietZoneLease(active: false)
        // The app's own profile switch happens while arming and keeps the arm (see `disarmReason`).
        if cause != .plannedProfileChange { transport.advanceLiveTreatmentGeneration() }
        notifyTransportTeardown(cause)
    }

    func forceFailedState(_ error: Error) {
        setLastError(error.localizedDescription)
        if AudioLifecycleStateMachine.canTransition(from: lifecycle.state, to: .failed) {
            try? setLifecycle(.failed)  // runs the G73 restore when leaving the exclusive hold
        }
    }

    func handleDeviceListChanged() {
        do { try refreshOutputDevices() } catch { return }
        defer { takeBackOtherReturns() }  // E30 G54
        guard let selectedUID = outputGroupReferenceUID ?? routeConfiguration.selectedOutputUID else { return retryPendingExclusiveRestore() }
        let selectedIsPresent = outputDevices.contains { $0.uid == selectedUID }
        let groupComplete = absentGroupMemberUIDs().isEmpty  // E39 S5: any missing member stops the whole group
        let spatialSourceUID = headphoneDeviceProfileConfiguration?.spatialMode == .virtualSpeakers
            ? (headphoneDeviceProfileConfiguration?.programSourceDeviceUID ?? selectedUID)
            : selectedUID
        let foldSourceIsPresent = programFoldPlan.map { plan in plan.foldDown.usesDriverSource || outputDevices.contains { $0.uid == plan.sourceUID } } ?? true
        let spatialSourceIsPresent = foldSourceIsPresent && outputDevices.contains { $0.uid == spatialSourceUID }

        if !selectedIsPresent {
            masterVolumeController.stopMonitoring()
            masterVolume.setCapabilities(.softwareOnly)
            volumeSafetyOutputLeft()  // E30 S5
        } else if lifecycle.state != .outputHeldByAnotherApp, !exclusiveRestorePendingForSelectedOutput {
            // E23 S8 (G73, G91): while held or still carrying the engine's own mute the monitor stays off, so that mute
            // is not mirrored into the user's master volume; the restore restarts it.
            try? syncMasterVolumeMonitorToSelectedOutput()
        }
        retryPendingExclusiveRestore()
        holdGroupWaitMutes()  // E39 S6i (G112): a device that came back while another one is still away
        // E23 G76: a device that re-enumerated while held (new AudioDeviceID) is watched and protected again.
        if selectedIsPresent, lifecycle.state == .outputHeldByAnotherApp { refreshExclusiveHold() }

        if (!selectedIsPresent || !spatialSourceIsPresent || !groupComplete)
            && (lifecycle.state == .running || lifecycle.state == .reconfiguring
                || lifecycle.state == .outputHeldByAnotherApp) {
            beginOutputRecovery()
            return
        }

        // Fast-path only while waiting for an absent output. After a failed build
        // the backoff schedule owns retries; our own tap/aggregate teardown also
        // posts device-list changes and must not turn backoff into a tight loop.
        if selectedIsPresent, groupComplete,
           lifecycle.state == .recoveringOutput,
           recoveryConsecutiveBuildFailures == 0 {
            scheduleRecoveryAttempt(generation: recoveryGeneration, delay: 0)
        }
    }
}
