import Combine
import Foundation

typealias SpeakerMeasurementLabProtectedTransportFactory = (
    LiveNChannelOutputRoutePlan,
    [AudioOutputDevice],
    AudioInputDevice,
    Int,
    RoomCorrectionSweepProgram,
    UInt32,
    [Float]
) throws -> any MultichannelCalibrationTransporting

enum SpeakerMeasurementLabControllerError:
    Error, Equatable, LocalizedError {
    case playbackSystemRequired
    case outputDeviceProfileRequired
    case microphonePermissionRequired
    case measurementInputRequired
    case outputRequired
    case protocolsRequired
    case sessionRequired
    case sessionEnvironmentChanged
    case measurementAlreadyActive
    case measurementNotActive
    case transportBlocked(String)

    var errorDescription: String? {
        switch self {
        case .playbackSystemRequired:
            return "Select a Playback System before starting the Advanced Speaker Measurement Lab."
        case .outputDeviceProfileRequired:
            return "Enable and configure an Output Device Profile before starting the Advanced Speaker Measurement Lab."
        case .microphonePermissionRequired:
            return "Microphone access is required before an Advanced Speaker Measurement Lab sweep."
        case .measurementInputRequired:
            return "Select a measurement microphone before starting the lab."
        case .outputRequired:
            return "Select the commissioned Playback System output before starting the lab."
        case .protocolsRequired:
            return "Add at least one supported lab measurement protocol."
        case .sessionRequired:
            return "Start or resume an Advanced Speaker Measurement Lab session first."
        case .sessionEnvironmentChanged:
            return "Playback System, physical routing, microphone identity, or sample rate changed after this lab session was created."
        case .measurementAlreadyActive:
            return "An Advanced Speaker Measurement Lab sweep is already active."
        case .measurementNotActive:
            return "No Advanced Speaker Measurement Lab sweep is active."
        case .transportBlocked(let reason):
            return "Advanced Speaker Measurement Lab sweep is blocked: \(reason)"
        }
    }
}

/// Live acquisition bridge for PR106 safe lab modes.
///
/// This controller deliberately reuses MultichannelCalibrationTransport and
/// RoomCorrectionMeasurementAnalyzer. Before EVERY sweep it re-runs the PR106
/// capability planner against the current Playback System state. A protocol
/// that was safe when persisted therefore cannot bypass a later active
/// crossover or limiter configuration.
@MainActor
final class SpeakerMeasurementLabController: ObservableObject {
    let engine: AudioIOEngine
    let profiles: ProductProfileController
    let microphone: RoomCorrectionCalibrationController

    private let store: SpeakerMeasurementLabSessionStore
    private let transportFactory: MultichannelCalibrationTransportFactory
    private let protectedTransportFactory:
        SpeakerMeasurementLabProtectedTransportFactory
    private let analysisOperation: MultichannelCalibrationAnalysisOperation
    private let capabilityPlanner =
        SpeakerMeasurementLabCapabilityPlanner()
    private let captureBuilder = SpeakerMeasurementLabCaptureBuilder()
    private let orchestrator = SpeakerMeasurementLabSessionOrchestrator()
    private let sweepGenerator = RoomCorrectionSweepGenerator()
    private let routedWayAcquisitionPlanner =
        SpeakerMeasurementLabRoutedWayAcquisitionPlanner()

    private var activeTransport:
        (any MultichannelCalibrationTransporting)?
    private var activeProgram: RoomCorrectionSweepProgram?
    private var sweepWatch: MeasurementSweepWatch?
    private var activeStep: SpeakerMeasurementLabSessionStep?
    private var activeRoutedWayProvenance:
        SpeakerMeasurementLabRoutedWayCaptureProvenance?
    /// E11 S12: what a distortion-vs-level step plays after the sweep and how its capture splits.
    private var activeLevelSeriesExcitation: SpeakerMeasurementLabLevelSeriesExcitation?
    private let levelSeriesEvaluator = SpeakerMeasurementLabLevelSeriesEvaluator()
    private var analysisGeneration: UInt64 = 0
    /// Reads a group member's reported latency when no aggregate offset is stored. Replaced in tests.
    var groupLatencySeconds: (AudioOutputDevice) -> Double? = AudioIOEngine.reportedOutputLatencySeconds

    @Published private(set) var state:
        SpeakerOptimizerMeasurementControllerState = .idle
    @Published private(set) var session: SpeakerMeasurementLabSession?
    @Published private(set) var activeCapabilityPlan:
        SpeakerMeasurementLabPlan?
    @Published private(set) var lastErrorDescription: String?
    /// Set when starting a measurement stopped normal playback (E24 S2).
    @Published private(set) var playbackNotice: String?

    init(
        engine: AudioIOEngine,
        profiles: ProductProfileController,
        microphone: RoomCorrectionCalibrationController,
        store: SpeakerMeasurementLabSessionStore =
            SpeakerMeasurementLabSessionStore(),
        transportFactory:
            @escaping MultichannelCalibrationTransportFactory = {
                routePlan, outputs, input, inputChannel,
                program, physicalOutput in
                try MultichannelCalibrationTransport(
                    routePlan: routePlan,
                    availableOutputs: outputs,
                    input: input,
                    inputChannelIndex: inputChannel,
                    program: program,
                    physicalOutputChannelIndex: physicalOutput
                )
            },
        protectedTransportFactory:
            @escaping SpeakerMeasurementLabProtectedTransportFactory = {
                routePlan, outputs, input, inputChannel,
                program, physicalOutput, outputSamples in
                try MultichannelCalibrationTransport(
                    routePlan: routePlan,
                    availableOutputs: outputs,
                    input: input,
                    inputChannelIndex: inputChannel,
                    program: program,
                    physicalOutputChannelIndex: physicalOutput,
                    outputSweepSamples: outputSamples
                )
            },
        analysisOperation:
            @escaping MultichannelCalibrationAnalysisOperation = {
                capture, program, microphoneCalibration in
                try await Task.detached(priority: .userInitiated) {
                    try RoomCorrectionMeasurementAnalyzer()
                        .analyzeSingleChannel(
                            rawCapture: capture.samples,
                            program: program,
                            microphoneCalibration:
                                microphoneCalibration
                        )
                }.value
            }
    ) {
        self.engine = engine
        self.profiles = profiles
        self.microphone = microphone
        self.store = store
        self.transportFactory = transportFactory
        self.protectedTransportFactory = protectedTransportFactory
        self.analysisOperation = analysisOperation
    }

    var progress: SpeakerMeasurementLabSessionProgress? {
        guard let session else { return nil }
        return try? orchestrator.progress(for: session)
    }

    var nextStep: SpeakerMeasurementLabSessionStep? {
        guard let session else { return nil }
        return try? orchestrator.nextPendingStep(for: session)
    }

    var activeOrNextStep: SpeakerMeasurementLabSessionStep? {
        activeStep ?? nextStep
    }

    var activeMeasurementProgress: Double {
        guard let snapshot = activeTransport?.snapshot(),
              snapshot.totalFrameCount > 0 else {
            return 0
        }
        return min(
            max(
                Double(snapshot.frameCursor)
                    / Double(snapshot.totalFrameCount),
                0
            ),
            1
        )
    }

    /// Why a lab sweep cannot start now, or `.ready` (E24 S2). Playback is not a blocker.
    var readiness: MeasurementReadiness {
        MeasurementReadiness.evaluate(.init(
            permission: microphone.permissionStatus,
            hasInputDevice: microphone.selectedInputDevice != nil,
            hasOutputDevice: engine.measurementOutputDevice != nil,
            outputIsWireless: WirelessOutputPolicy.applies(engine.measurementOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)),
            requiresProfile: true,
            hasProfile: (try? profiles.labProfile(activeDrivers: true)) != nil,
            profileReason: profiles.labGroupRefusal(activeDrivers: true) ?? SystemCapabilityText.profileRequiredReason(
                profile: profiles.selectedSystemProfile,
                deviceChannelCount: Int(engine.measurementOutputDevice?.outputChannelCount ?? 0)),
            requiresWork: true,
            hasWork: session != nil && nextStep != nil,
            transportActive: activeTransport != nil,
            busyDescription: state == .measuring ? "measuring" : (state == .analyzing ? "being analyzed" : nil),
            stateAllowsStart: state == .ready || state == .reviewing))
    }

    var canBeginMeasurement: Bool { readiness.isReady }

    func startNewSession(
        protocols: [SpeakerMeasurementLabProtocol],
        sharedClockReferenceConfiguration:
            SpeakerMeasurementLabSharedClockReferenceConfiguration? = nil,
        createdAt: Date = Date()
    ) throws {
        guard activeTransport == nil else {
            throw SpeakerMeasurementLabControllerError
                .measurementAlreadyActive
        }
        guard !protocols.isEmpty else {
            throw SpeakerMeasurementLabControllerError.protocolsRequired
        }
        for labProtocol in protocols {
            try labProtocol.validateForAcquisition()
        }

        guard let systemID = profiles.selectedSystemProfileID else {
            throw SpeakerMeasurementLabControllerError
                .playbackSystemRequired
        }
        guard let profile = try profiles.labProfile(activeDrivers: true) else {
            throw SpeakerMeasurementLabControllerError
                .outputDeviceProfileRequired
        }
        guard let output = engine.measurementOutputDevice else {
            throw SpeakerMeasurementLabControllerError.outputRequired
        }
        guard microphone.permissionStatus == .authorized else {
            throw SpeakerMeasurementLabControllerError
                .microphonePermissionRequired
        }
        guard let input = microphone.selectedInputDevice else {
            throw SpeakerMeasurementLabControllerError
                .measurementInputRequired
        }

        let mic = SpeakerOptimizerMicrophoneIdentity(
            deviceUID: input.uid,
            inputChannelIndex:
                microphone.selectedInputChannelIndex,
            calibrationFingerprint:
                microphone.microphoneCalibration?.sourceName
        )
        let fresh = SpeakerMeasurementLabSession(
            playbackSystemID: systemID,
            routingSignature:
                profile.multichannelCalibrationRoutingSignature,
            microphone: mic,
            microphoneCalibration: microphone.microphoneCalibration,
            sharedClockReferenceConfiguration:
                sharedClockReferenceConfiguration,
            sampleRate: output.nominalSampleRate,
            protocols: protocols,
            captures: [],
            createdAt: createdAt,
            modifiedAt: createdAt
        )
        try fresh.validateStructure()
        try store.save(fresh)
        session = fresh
        activeCapabilityPlan = nil
        state = .ready
        lastErrorDescription = nil
    }

    func resumeSession(_ sessionID: UUID) throws {
        guard activeTransport == nil else {
            throw SpeakerMeasurementLabControllerError
                .measurementAlreadyActive
        }
        guard let stored = try store.load(sessionID) else {
            throw SpeakerMeasurementLabControllerError.sessionRequired
        }
        try validateCurrentEnvironment(for: stored)
        session = stored
        activeCapabilityPlan = nil
        state = try orchestrator.progress(for: stored).complete
            ? .reviewing : .ready
        lastErrorDescription = nil
    }

    /// G125: with one device a full-range Lab sweep never reaches an output whose routed driver nobody named, nor one named
    /// as a tweeter or midrange. A group's route plan has already asked this.
    private func refuseUnnamedDriver(
        behind source: MultichannelCalibrationSource, profile: OutputDeviceProfileConfiguration
    ) throws {
        guard engine.activeOutputGroup == nil, let routing = profiles.labSpeakerRouting, routing.enabled else { return }
        let endpoint: PhysicalOutputEndpoint?
        switch source {
        case .speaker(let role): endpoint = profile.speakerAssignments.first { $0.role == role }?.destination
        case .subwoofer(let index): endpoint = profile.subwooferAssignments.first { $0.index == index }?.destination
        }
        for speaker in routing.speakers {
            for way in speaker.ways where way.endpoint == endpoint {
                let refusal: Error
                if !way.isDriverTypeKnown {
                    refusal = SpeakerMeasurementLabRoutedWayError.driverTypeUnknown(SpeakerSetupPlanner.driverName(speaker, way))
                } else if way.role == .tweeter || way.role == .midrange {
                    refusal = OutputGroupMeasurementIssue.activeSpeaker(speaker.name)
                } else { continue }
                state = .blocked
                lastErrorDescription = refusal.localizedDescription
                throw refusal
            }
        }
    }

    func beginNextMeasurement() throws {
        guard activeTransport == nil else {
            throw SpeakerMeasurementLabControllerError
                .measurementAlreadyActive
        }
        guard microphone.permissionStatus == .authorized else {
            throw SpeakerMeasurementLabControllerError
                .microphonePermissionRequired
        }
        guard let input = microphone.selectedInputDevice else {
            throw SpeakerMeasurementLabControllerError
                .measurementInputRequired
        }
        guard let output = engine.measurementOutputDevice,
              let selectedOutputUID = engine.measurementReferenceUID else {
            throw SpeakerMeasurementLabControllerError.outputRequired
        }
        guard let systemProfile = profiles.selectedSystemProfile,
              let profile = try profiles.labProfile(activeDrivers: true) else {
            throw SpeakerMeasurementLabControllerError
                .outputDeviceProfileRequired
        }
        guard let session,
              let step = try orchestrator.nextPendingStep(
                  for: session
              ) else {
            throw SpeakerMeasurementLabControllerError.sessionRequired
        }
        try validateCurrentEnvironment(for: session)
        try refuseLevelSeriesStepAboveProtection(step, in: session)

        // A group's plan refuses a full-range sweep of a speaker whose driver must not get one (E39 S6c, G21, G22).
        let sweptSource = step.labProtocol.sweptWayID == nil ? step.labProtocol.captureSource : nil
        let onGroup = engine.activeOutputGroup != nil
        let routePlan = try engine.measurementLabRoutePlan(for: sweptSource) ?? profile.makeLivePlan(
            availableDevices: engine.outputDevices,
            sampleRate: output.nominalSampleRate,
            selectedOutputUID: selectedOutputUID,
            bassManagementEnabled:
                systemProfile.state.bassManagement.enabled
        )
        if let sweptSource { try refuseUnnamedDriver(behind: sweptSource, profile: profile) }
        let capability = try capabilityPlanner.plan(
            step.labProtocol.request,
            routePlan: routePlan,
            multiOutputRouting: systemProfile.state.outputRouting,
            speakerDriverProcessing:
                systemProfile.state.speakerDriverProcessing,
            speakerRouting: profiles.labSpeakerRouting,
            routedWayEnvironment: SpeakerMeasurementLabRoutedWayEnvironment(
                availableOutputs: engine.outputDevices,
                sampleRate: output.nominalSampleRate,
                selectedOutputUID: selectedOutputUID,
                isOutputGroup: onGroup, requiresNamedDrivers: true),
            coherentLeg: step.labProtocol.coherentLeg,
            sharedClockReferenceAvailable:
                session.sharedClockReferenceConfiguration != nil
        )
        activeCapabilityPlan = capability

        if step.labProtocol.request.mode == .coherentMainsSubTiming {
            guard Self.coherentLegIsOnReferenceDevice(
                      legDeviceUID: step.labProtocol.captureSource.flatMap {
                          coherentEndpointDeviceUID(for: $0, profile: profile)
                      },
                      reference: session.sharedClockReferenceConfiguration,
                      routePlan: routePlan) else {
                state = .blocked
                let error = SpeakerMeasurementLabControllerError
                    .transportBlocked(
                        "Coherent mains/sub acquisition currently requires both source endpoints and the simultaneous reference path to use the same reference output device."
                    )
                lastErrorDescription = error.localizedDescription
                throw error
            }
        }

        guard capability.canStartMeasurement else {
            state = .blocked
            let reason = capability.blockReasons
                .map(\.message)
                .joined(separator: " ")
            let error = SpeakerMeasurementLabControllerError
                .transportBlocked(
                    reason.isEmpty
                        ? "the measurement safety contract was not satisfied"
                        : reason
                )
            lastErrorDescription = error.localizedDescription
            throw error
        }

        // E24 S2: every checked refusal is behind us; measuring needs the output to itself, so
        // stop normal playback and say so. The state is the same one the old idle guard demanded.
        playbackNotice = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(engine)

        let settings = RoomCorrectionSweepSettings(
            sampleRate: output.nominalSampleRate,
            startFrequencyHz: microphone.sweepStartFrequencyHz,
            endFrequencyHz: microphone.sweepEndFrequencyHz,
            durationSeconds: microphone.sweepDurationSeconds,
            levelDBFS: step.labProtocol.resolvedExcitationLevelDBFS(
                default: microphone.sweepLevelDBFS
            ),
            leadInSeconds: microphone.sweepLeadInSeconds,
            tailSeconds: microphone.sweepTailSeconds,
            fadeSeconds: microphone.sweepFadeSeconds
        )
        let program = try sweepGenerator.makeProgram(
            settings: settings
        )
        // E11 S12: a series step adds the multitone after the sweep (repeat 0, ordinary path only).
        // A routed way's series step is built below, from the way's pass band and render (E38 I15 S36).
        var levelSeriesExcitation: SpeakerMeasurementLabLevelSeriesExcitation? = try capability.protectedRoutedWayID != nil ? nil : step.labProtocol.levelSeriesID.map { _ in
            try SpeakerMeasurementLabLevelSeriesExcitation.make(
                program: program,
                repeatIndex: session.sharedClockReferenceConfiguration == nil ? step.repeatIndex : -1,
                includeTwoTone: FeatureFlags().isEnabled(.imd))
        }

        var transport: any MultichannelCalibrationTransporting
        let analysisProgram: RoomCorrectionSweepProgram
        var routedProvenance:
            SpeakerMeasurementLabRoutedWayCaptureProvenance? = nil

        if let wayID = capability.protectedRoutedWayID {
            // The sweep is regenerated inside the way's passband (guard corners at 1.5x), rendered offline through the
            // way's own crossover, EQ, delay and limiter, and played on its physical channel only.
            let wayEnvironment = SpeakerMeasurementLabRoutedWayEnvironment(
                availableOutputs: engine.outputDevices,
                sampleRate: output.nominalSampleRate,
                selectedOutputUID: selectedOutputUID,
                isOutputGroup: onGroup, requiresNamedDrivers: true)
            let acquisition: SpeakerMeasurementLabRoutedWayAcquisition
            if step.labProtocol.levelSeriesID != nil {
                let prepared = try routedWayAcquisitionPlanner.prepareSeries(
                    wayID: wayID, routing: profiles.labSpeakerRouting, environment: wayEnvironment,
                    sweep: settings,
                    repeatIndex: session.sharedClockReferenceConfiguration == nil ? step.repeatIndex : -1,
                    includeTwoTone: FeatureFlags().isEnabled(.imd))
                acquisition = prepared.acquisition
                levelSeriesExcitation = prepared.series
            } else {
                acquisition = try routedWayAcquisitionPlanner.prepare(
                    wayID: wayID, routing: profiles.labSpeakerRouting, environment: wayEnvironment,
                    sweep: settings)
            }
            routedProvenance = acquisition.provenance
            if FeatureFlags().isEnabled(.clockSync) { // E37 S4c: the aggregate's clock device, for the offset shift
                routedProvenance?.aggregateReferenceUID = acquisition.binding.carrierRoutePlan.referenceDeviceUID
            }
            analysisProgram = acquisition.analysisProgram
            transport = try protectedTransportFactory(
                acquisition.binding.carrierRoutePlan,
                engine.outputDevices,
                input,
                microphone.selectedInputChannelIndex,
                acquisition.sweepProgram,
                acquisition.binding.physicalOutputChannelIndex,
                acquisition.excitation.renderedSamples
            )

            // Re-read the selected Playback System immediately before hardware start. Any change to the way, its
            // outputs or the selected device after compilation cancels rather than plays a stale waveform.
            guard profiles.selectedSystemProfileID == session.playbackSystemID,
                  acquisition.binding.matchesCurrentState(
                      routing: profiles.labSpeakerRouting),
                  engine.measurementReferenceUID
                    == acquisition.binding.carrierRoutePlan.referenceDeviceUID else {
                throw SpeakerMeasurementLabRoutedWayError.wayChanged
            }
        } else {
            guard capability.delegatedTransportPlans.count == 1, !onGroup || sweptSource != nil,
                  let physicalOutput =
                    capability.delegatedTransportPlans[0]
                        .physicalOutputChannelIndex else {
                throw SpeakerMeasurementLabControllerError
                    .transportBlocked(
                        "Ordinary Lab acquisition did not resolve one safe physical output."
                    )
            }
            analysisProgram = program
            if let reference =
                    session.sharedClockReferenceConfiguration {
                guard reference.inputDeviceUID == input.uid,
                      reference.outputReferenceDeviceUID
                        == routePlan.referenceDeviceUID else {
                    throw SpeakerMeasurementLabControllerError
                        .sessionEnvironmentChanged
                }
                transport = try MultichannelCalibrationTransport(
                    routePlan: routePlan,
                    availableOutputs: engine.outputDevices,
                    input: input,
                    inputChannelIndex:
                        microphone.selectedInputChannelIndex,
                    referenceInputChannelIndex:
                        reference.inputChannelIndex,
                    program: program,
                    physicalOutputChannelIndex: physicalOutput
                )
            } else if let levelSeriesExcitation {
                transport = try protectedTransportFactory(
                    routePlan,
                    engine.outputDevices,
                    input,
                    microphone.selectedInputChannelIndex,
                    program,
                    physicalOutput,
                    levelSeriesExcitation.outputSamples
                )
            } else {
                transport = try transportFactory(
                    routePlan,
                    engine.outputDevices,
                    input,
                    microphone.selectedInputChannelIndex,
                    program,
                    physicalOutput
                )
            }
        }

        if routedProvenance == nil, let channel = capability.delegatedTransportPlans.first?.physicalOutputChannelIndex {
            // A speaker on another device of the group carries that device's offset; `finishMeasurementIfComplete` takes it out.
            transport = OffsetMarkingCalibrationTransport.wrapping(
                transport,
                correction: engine.measurementOffset(
                    ofPhysicalChannel: channel, routePlan: routePlan, sampleRate: program.sampleRate,
                    latencySeconds: groupLatencySeconds),
                sampleRate: program.sampleRate)
        }
        analysisGeneration &+= 1
        activeTransport = transport
        activeProgram = analysisProgram
        activeRoutedWayProvenance = routedProvenance
        activeLevelSeriesExcitation = levelSeriesExcitation
        activeStep = step
        do {
            try transport.start()
            sweepWatch = microphone.watchSweep(route: routePlan, output: output, inputs: [input])
            state = .measuring
            lastErrorDescription = nil
        } catch {
            transport.cancel()
            clearActiveMeasurement()
            recordFailure(error)
            throw error
        }
    }

    @discardableResult
    func finishMeasurementIfComplete() async throws -> Bool {
        guard state == .measuring,
              let transport = activeTransport else {
            return false
        }
        guard let snapshot = transport.snapshot(), snapshot.complete else {
            // E39 S6c (G122): a device that went away ends the sweep with a reason.
            if let reason = sweepWatch?.interruption(cursor: UInt64(transport.snapshot()?.frameCursor ?? 0)) {
                recordFailure(reason)
                throw reason
            }
            return false
        }

        let materialized: MultichannelCalibrationCapture
        do {
            materialized = try transport.finishAndMaterialize()
        } catch {
            clearActiveMeasurement()
            recordFailure(error)
            throw error
        }
        activeTransport = nil

        guard let program = activeProgram,
              let step = activeStep,
              var session else {
            clearActiveMeasurement()
            let error = SpeakerMeasurementLabControllerError
                .measurementNotActive
            recordFailure(error)
            throw error
        }
        activeProgram = nil
        let levelSeriesExcitation = activeLevelSeriesExcitation
        activeLevelSeriesExcitation = nil
        let rawCapture = levelSeriesExcitation?.sweepCapture(materialized) ?? materialized
        state = .analyzing
        let generation = analysisGeneration

        do {
            let analysisCapture = rawCapture.pendingOffset == nil ? rawCapture
                : try await Task.detached(priority: .userInitiated) { try rawCapture.offsetCorrected() }.value
            let analyzed = try await analysisOperation(
                analysisCapture,
                program,
                microphone.microphoneCalibration
            )
            guard generation == analysisGeneration,
                  state == .analyzing else {
                return false
            }

            var referenceEvidence:
                SpeakerMeasurementLabSharedClockReferenceEvidence? = nil
            if let referenceSamples = analysisCapture.referenceSamples,
               let referenceConfiguration =
                    session.sharedClockReferenceConfiguration {
                let referenceAnalyzed =
                    try RoomCorrectionMeasurementAnalyzer()
                        .analyzeSingleChannel(
                            rawCapture: referenceSamples,
                            program: program,
                            microphoneCalibration: nil
                        )
                referenceEvidence =
                    try SpeakerMeasurementLabSharedClockReferenceEvaluator()
                        .build(
                            analyzed: referenceAnalyzed,
                            configuration: referenceConfiguration,
                            microphone: session.microphone,
                            sampleRate: session.sampleRate
                        )
            } else if session.sharedClockReferenceConfiguration != nil {
                throw SpeakerMeasurementLabSessionError
                    .sharedClockReferenceUnqualified
            }

            var capture = try captureBuilder.build(
                analyzed: analyzed,
                session: session,
                step: step,
                excitationLevelDBFS: program.settings.levelDBFS,
                routedWayProvenance: activeRoutedWayProvenance,
                sharedClockReference: referenceEvidence
            )
            if let levelSeriesExcitation {
                // E11 S12: THD and multitone at capture time (the raw capture is not kept). A failure leaves nil, which
                // the stop rule treats as "not known to be safe".
                let samples = materialized.samples
                capture.levelDistortion = try? await Task.detached(priority: .userInitiated) {
                    try levelSeriesExcitation.analyze(rawCapture: samples, program: program)
                }.value
                guard generation == analysisGeneration, state == .analyzing else { return false }
            }
            session = try orchestrator.appending(
                capture,
                to: session,
                for: step
            )
            if let stop = levelSeriesEvaluator.stop(afterCaptureOf: step.labProtocol.id, in: session) {
                session.levelSeriesStops = (session.levelSeriesStops ?? []) + [stop]
                try session.validateStructure()
            }
            self.session = session
            try store.save(session)
            activeStep = nil
            activeCapabilityPlan = nil
            activeRoutedWayProvenance = nil
            state = try orchestrator.progress(for: session).complete
                ? .reviewing : .ready
            lastErrorDescription = nil
            return true
        } catch {
            activeStep = nil
            activeCapabilityPlan = nil
            recordFailure(error)
            throw error
        }
    }

    func cancelMeasurement() {
        analysisGeneration &+= 1
        activeTransport?.cancel()
        clearActiveMeasurement()
        if let session {
            state = (try? orchestrator.progress(for: session).complete)
                == true ? .reviewing : .ready
        } else {
            state = .idle
        }
    }

    func retryLatestCapture(protocolID: UUID) throws {
        guard activeTransport == nil,
              let session else {
            throw SpeakerMeasurementLabControllerError.sessionRequired
        }
        let updated = try orchestrator.retryLatestCapture(
            in: session,
            protocolID: protocolID
        )
        self.session = updated
        try store.save(updated)
        state = .ready
        lastErrorDescription = nil
    }

    /// E11 S12b (G6): continue a series that stopped at the protection ceiling after the user lowered protection or raised
    /// the ceiling. Only a stop the current settings no longer refuse is cleared.
    func clearProtectionStop(seriesID: UUID) throws {
        guard activeTransport == nil, let session,
              let report = levelSeriesEvaluator.report(seriesID: seriesID, in: session),
              SpeakerMeasurementLabLevelSeriesProtection.canClearStop(
                report, in: session, dynamics: engine.dynamicsConfiguration, lanes: engine.outputProtectionLanes)
        else { throw SpeakerMeasurementLabControllerError.sessionRequired }
        let updated = try orchestrator.clearingProtectionStop(in: session, seriesID: seriesID)
        self.session = updated
        try store.save(updated)
        state = .ready
        lastErrorDescription = nil
    }

    private func validateCurrentEnvironment(
        for session: SpeakerMeasurementLabSession
    ) throws {
        guard profiles.selectedSystemProfileID
                == session.playbackSystemID,
              let profile = try profiles.labProfile(activeDrivers: true),
              profile.multichannelCalibrationRoutingSignature
                == session.routingSignature,
              let output = engine.measurementOutputDevice,
              abs(output.nominalSampleRate - session.sampleRate)
                < 0.5,
              let input = microphone.selectedInputDevice else {
            throw SpeakerMeasurementLabControllerError
                .sessionEnvironmentChanged
        }

        let mic = SpeakerOptimizerMicrophoneIdentity(
            deviceUID: input.uid,
            inputChannelIndex:
                microphone.selectedInputChannelIndex,
            calibrationFingerprint:
                microphone.microphoneCalibration?.sourceName
        )
        guard mic == session.microphone else {
            throw SpeakerMeasurementLabControllerError
                .sessionEnvironmentChanged
        }
    }

    /// E37 S4c, S6 (G25): a coherent mains/sub leg is captured with no aggregate offset shift, so it must play on the
    /// aggregate's clock (reference) device: the leg's device, the simultaneous reference path's output device and the
    /// route plan's reference must all be the same device. Anything else is refused before playback stops.
    static func coherentLegIsOnReferenceDevice(
        legDeviceUID: String?,
        reference: SpeakerMeasurementLabSharedClockReferenceConfiguration?,
        routePlan: LiveNChannelOutputRoutePlan
    ) -> Bool {
        guard let legDeviceUID, let reference else { return false }
        return legDeviceUID == reference.outputReferenceDeviceUID
            && reference.outputReferenceDeviceUID == routePlan.referenceDeviceUID
    }

    private func coherentEndpointDeviceUID(
        for source: MultichannelCalibrationSource,
        profile: OutputDeviceProfileConfiguration
    ) -> String? {
        switch source {
        case .speaker(let role):
            return profile.speakerAssignments.first {
                $0.role == role
            }?.destination.deviceUID
        case .subwoofer(let index):
            return profile.subwooferAssignments.first {
                $0.index == index
            }?.destination.deviceUID
        }
    }

    /// E11 S12: Lab captures bypass the graph, so a series step above the output's protection ceiling is never played:
    /// the series stops there (saved), and the refusal is reported before playback stops.
    private func refuseLevelSeriesStepAboveProtection(
        _ step: SpeakerMeasurementLabSessionStep, in session: SpeakerMeasurementLabSession
    ) throws {
        guard let refusal = SpeakerMeasurementLabLevelSeriesProtection.refusal(
            for: step.labProtocol, dynamics: engine.dynamicsConfiguration, lanes: engine.outputProtectionLanes) else { return }
        var stopped = session
        stopped.levelSeriesStops = (stopped.levelSeriesStops ?? []) + [refusal]
        stopped.modifiedAt = Date()
        try stopped.validateStructure()
        try store.save(stopped)
        self.session = stopped
        state = try orchestrator.progress(for: stopped).complete ? .reviewing : .ready
        let error = SpeakerMeasurementLabControllerError.transportBlocked(
            "the \(Int(refusal.levelDBFS.rounded())) dBFS step is above this output's protection ceiling, so the series stops below it.")
        lastErrorDescription = error.localizedDescription
        throw error
    }

    private func clearActiveMeasurement() {
        activeLevelSeriesExcitation = nil
        activeTransport = nil
        activeProgram = nil
        activeStep = nil
        activeCapabilityPlan = nil
        activeRoutedWayProvenance = nil
    }

    private func recordFailure(_ error: Error) {
        activeTransport?.cancel()
        clearActiveMeasurement()
        state = .failed
        lastErrorDescription = error.localizedDescription
    }
}
