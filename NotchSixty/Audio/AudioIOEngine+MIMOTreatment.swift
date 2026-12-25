import Foundation

/// E19 S6: the engine's side of the graph MIMO treatment (`MIMOGraphTreatment`). The engine hands the controller its
/// context (running, output, rate, stage attached, hard limit, lease, video mode, per-output trims), attaches the staged
/// stage to a new graph, keeps a control-plane poll running (the lease of design note 8: the treatment is armed only while
/// the poll runs) and forwards teardown causes. Nothing here arms: `requestMIMOTreatmentArm` is the user action, called by
/// the E19 S8 screen (`MIMOTreatmentController`); the realtime path is untouched.
extension AudioIOEngine {
    static let mimoPollNanoseconds: UInt64 = 250_000_000

    func makeMIMOGraphTreatment() -> MIMOGraphTreatment {
        let treatment = MIMOGraphTreatment(flags: FeatureFlags())
        // E12 S28b2: an open system comparison ends and restores before this treatment arms.
        treatment.willArm = { [weak self] in self?.endAuditionForArming() }
        treatment.publish = { [weak self] stage in
            // A failed post throws; the controller keeps the word and re-posts it from every poll tick.
            guard let session = self?.nChannelTransportSession else { throw MIMOGraphTreatment.ArmRefusal.stageNotAttached }
            try session.applyMIMOStage(stage)
        }
        treatment.checkNow = { [weak self] in self?.pollMIMOTreatment() }  // E38 S49 (G193)
        _ = addTransportTeardownObserver { [weak treatment, weak self] cause in
            treatment?.arm.transportTornDown(cause)
            // A planned stop is not a disarm cause of the switch, but the lease ends with the poll: the switch goes off too.
            if treatment?.isArmed == true { treatment?.arm.disarm(.engineStopped) }
            self?.stopMIMOPoll()
        }
        return treatment
    }

    /// The facts the controller decides on, read on the main actor.
    func mimoTreatmentContext() -> MIMOGraphTreatment.Context {
        refreshMIMOVideoLatencyInput()
        let session = nChannelTransportSession
        let laneCount = session.map { $0.routePlan.programLayout.roles.count + Int($0.routePlan.subwooferCount) } ?? 0
        let settings = dynamicsConfiguration.outputProtection ?? OutputProtectionSettings()
        return MIMOGraphTreatment.Context(
            engineRunning: lifecycle.state == .running && session != nil,
            outputDeviceUID: session?.selectedOutput.uid,
            sampleRate: session?.outputFormat.sampleRate,
            stageAttached: session?.mimoStageAttached ?? false,
            hardLimitPresent: UnifiedGraphOutputProtection.current() != nil,
            engineLeaseHeld: mimoPollTask != nil,
            videoLatencyMode: mimoVideoLatencyMode,
            outputTrimsDB: (0..<laneCount).map { settings.lane($0).trimDB },
            laneCount: laneCount,
            routedDigest: speakerRoutingConfiguration.map(MIMORoutedTreatmentPlanner.digest(of:)) ?? "",
            selfQualificationBinding: MIMOTreatmentSelfQualification.engineBinding(protection: settings),
            outputIsWireless: WirelessOutputPolicy.applies(
                selectedOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)),
            outputGroupClockRefusal: outputGroupClockRefusal)
    }

    /// Stages a designed stage for the next start (idle only, like the legacy staging). Never arms.
    func stageMIMOTreatment(_ stage: UnifiedGraphMIMOStage?) throws {
        if processingOffHoldBuilt { return try rebuildingProcessingOffHold { try stageMIMOTreatment(stage) } }  // E38 I6 fix
        guard lifecycle.state == .idle else { throw LiveNChannelTransportError.configurationChangeRequiresRestart }
        mimoGraphTreatment.stage(stage)
    }

    /// The single user action that starts the 3 s fade-in. Throws the named refusal when a gate fails.
    func requestMIMOTreatmentArm() async throws {
        try await mimoGraphTreatment.requestArm(context: mimoTreatmentContext(), refresh: { [unowned self] in self.mimoTreatmentContext() })
    }

    /// E19 S7: verifies and issues (or refuses) the permit for the staged design against the engine's own context. The video
    /// latency input is `mimoVideoLatencyInput`, read from the installed room correction (E19 S8, G30); the qualification table
    /// is empty until E22 files bench records, so production issues no permit before then. Never arms.
    @discardableResult
    func issueMIMOTreatmentPermit(
        verification: MIMOTreatmentVerificationResult?, acceptance: MIMORoomTreatmentHardwareAcceptance?,
        registry: MIMOTreatmentQualificationRegistry = .production,
        selfQualification: MIMOTreatmentSelfQualificationEvidence? = nil
    ) -> Result<MIMOGraphTreatment.Permit, MIMOTreatmentPermitRefusal> {
        mimoGraphTreatment.issuePermit(
            context: mimoTreatmentContext(), videoLatency: mimoVideoLatencyInput, verification: verification,
            acceptance: acceptance, registry: registry, selfQualification: selfQualification, routed: speakerRoutingConfiguration != nil,
            inBandWays: speakerRoutingConfiguration.map {
                MIMORoutedTreatmentPlanner.inBandWayCount(of: $0, overrides: mimoGraphTreatment.routedSupportOverrides)
            } ?? 1)
    }

    func disarmMIMOTreatment() { mimoGraphTreatment.userDisarm() }
    func disarmMIMOTreatment(reason: LiveTreatmentDisarmReason) { mimoGraphTreatment.arm.disarm(reason) }

    /// E19 S12b (D11): the ticket for the treated measurement (SQ1 to SQ4 must pass on the evidence). Never arms; with the
    /// production registry (no engine baseline until E22) no ticket is issued.
    @discardableResult
    func issueMIMOProbeTicket(
        evidence: MIMOTreatmentSelfQualificationEvidence, registry: MIMOTreatmentQualificationRegistry = .production
    ) -> Result<MIMOTreatmentProbeTicket, MIMOTreatmentProbeRefusal> {
        mimoGraphTreatment.issueProbeTicket(
            context: mimoTreatmentContext(), videoLatency: mimoVideoLatencyInput, evidence: evidence, registry: registry)
    }

    /// E19 S12b: the single user action that arms the staged design for the treated measurement only (same gates, ticket in
    /// place of a permit, 3 s fade-in, 120 s per seat).
    func requestMIMOProbeArm() async throws {
        try await mimoGraphTreatment.requestProbeArm(
            context: mimoTreatmentContext(), refresh: { [unowned self] in self.mimoTreatmentContext() })
    }

    /// Called while a new session's configuration is built: attaches the staged stage (disarmed, held) when the flag is on
    /// and the graph accepts it. A graph that refuses it (a stage that does not match the routing, Quiet Zone actuators, no hard limit) runs without the
    /// stage, so audio is never lost to the treatment, and the arm gate "stage attached" stays closed.
    func attachStagedMIMOTreatment(to configuration: inout UnifiedGraphConfiguration) {
        mimoGraphTreatment.graphRebuilt()
        mimoGraphTreatment.chainDigest = ""
        guard FeatureFlags().isEnabled(.mimoTreatment), let stage = mimoGraphTreatment.stage else { return }
        var candidate = configuration
        candidate.mimo = stage
        guard (try? candidate.makeSpec()) != nil else { return }
        configuration.mimo = stage
        mimoGraphTreatment.chainDigest = MIMOGraphTreatment.chainDigest(of: configuration)
        startMIMOPoll()
    }

    /// E19 S10: compiles the routing onto the base graph and attaches the staged treatment (routed or not) to the result.
    /// The attach keeps its own check (`makeSpec`), so a stage that does not fit this routing is left off and audio runs.
    /// `deviceLatencySeconds` (E37 S4a): each output device's path latency for the alignment (empty with the flag off).
    func compileRoutedAttachingTreatment(
        _ routing: SpeakerRoutingConfiguration, onto base: UnifiedGraphConfiguration,
        deviceLatencySeconds: [String: Double] = [:],
        phaseBass: BassManagementConfiguration? = nil,
        phaseDynamics: DynamicsConfiguration? = nil,
        restoreLanes: Int? = nil,
        requestPhaseDesigns: Bool = true
    ) throws -> UnifiedGraphConfiguration {
        // E8 S14: mute, solo, Identify and the held first start are an overlay on the compiled copy; the stored routing is untouched.
        let routing = commissioningOverlay(of: routing)
        do {
            // E8 S16 (G12, G13, G26): the commissioning rules and role defaults apply to a stored profile at compile, and
            // the engine's low-latency (video) output profile makes linear-phase ways, linearisations and imported FIRs
            // render without their FIR. The flag is read here, in Swift; the compiler never sees it.
            let commissioning = FeatureFlags().isEnabled(.activeCommissioning)
            var configuration = try SpeakerRoutingCompiler.compile(
                routing, onto: base, preferLowLatency: commissioning && lowLatencyOutputProfileActive,
                enforceDriverRoles: commissioning, deviceLatencySeconds: deviceLatencySeconds,
                phase: routedPhasePolicy(
                    bass: phaseBass ?? bassManagementConfiguration, sampleRate: base.sampleRate, dynamics: phaseDynamics,
                    restoreLanes: restoreLanes))
            // E38 S10 part 2 (G52): designs the compile found missing are made off the main actor and the running graph is
            // republished when they are ready (minimum phase plays until then).
            if requestPhaseDesigns { requestRoutedPhaseDesigns(configuration.routing?.pendingPhaseDesigns ?? []) }
            // A staged MIMO treatment is planned against the routing's own latencies; with a speaker's all-pass C in the
            // graph those no longer match, so it stays detached and the arm gate "stage attached" stays closed.
            if routedPhaseCompensationPlays(
                routing, sampleRate: base.sampleRate, bass: phaseBass ?? bassManagementConfiguration, dynamics: phaseDynamics,
                restoreLanes: restoreLanes) {
                mimoGraphTreatment.graphRebuilt()
                mimoGraphTreatment.chainDigest = ""
                return configuration
            }
            attachStagedMIMOTreatment(to: &configuration)
            return configuration
        } catch UnifiedGraphFallbackReason.latencyAlignment {
            // E37 S4a: a device offset over the graph's delay limit.
            throw LiveNChannelTransportError.unifiedGraphRejected(.latencyAlignment)
        } catch SpeakerRoutingCompileError.invalid(let errors) {
            throw LiveNChannelTransportError.routingRefused("the routing is not valid (\(errors.map { "\($0)" }.joined(separator: ", "))).")
        }
    }

    /// The control-plane keeper. While it runs the lease gate is open; each tick re-checks the arm switch against the
    /// live context and the stage's own fault latch.
    func startMIMOPoll() {
        guard mimoPollTask == nil else { return }
        mimoPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.mimoPollNanoseconds)
                guard let self, !Task.isCancelled else { return }
                self.pollMIMOTreatment()
            }
        }
    }

    func stopMIMOPoll() {
        mimoPollTask?.cancel()
        mimoPollTask = nil
    }

    func pollMIMOTreatment() {
        let context = mimoTreatmentContext()
        // The lease ends with the session: a stopped or failed start leaves no stale keeper behind.
        if lifecycle.state == .idle { stopMIMOPoll() }
        // Read only while a probe is armed. The probe has its own share: it sees an event the meters read first, and the
        // meters keep what it takes (E38 S47, G182).
        let hardLimit: Double? = mimoGraphTreatment.probeSession.flatMap { $0.isLive && $0.armed } == true
            ? outputProtectionReadings(for: .probe).map { Double($0.hardLimitGainReductionDB) }.max() : nil
        mimoGraphTreatment.observe(
            context: context, readback: nChannelTransportSession?.mimoReadback(), hardLimitGainReductionDB: hardLimit)
    }
}
