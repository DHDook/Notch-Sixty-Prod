import Foundation

/// What `buildRoutedTransport` hands the session it creates (E37 G31: also what a test's session factory receives).
struct RoutedSessionRequest {
    let output: AudioOutputDevice
    let routePlan: LiveNChannelOutputRoutePlan
    let renderGraph: HeapCStruct<N60LiveNChannelRenderGraph>
    let outputGain: Float
    let audioUnitRack: AudioUnitLiveRackSwitchboard?
    let configuration: UnifiedGraphConfiguration
    /// E38 I6 fix: start silent (processing off, session kept running).
    var outputSilenced = false
}

// E37 S3: the engine's read side for the clock doctor and the master choice. Kept out of `AudioIOEngine.swift`.
extension AudioIOEngine {
    /// One report per satellite device; empty when the route does not use the satellite path.
    func clockDoctorReports() -> [SatelliteReport] { nChannelTransportSession?.satelliteReports() ?? [] }

    /// E37 G28: the implausible-drift alarm for the Dashboard attention item and the Transport page; nil with
    /// `e37.clock-sync` off, without satellites, or while every locked satellite resamples by less than 200 ppm.
    var clockDriftAlarm: String? {
        guard FeatureFlags().isEnabled(.clockSync) else { return nil }
        return ClockHealth.driftAlarm(reports: clockDoctorReports(), devices: outputDevices, meterPPM: satelliteClockReadings())
    }

    /// E37 G32: Core Audio's clock reading of each running satellite against the master, settled and smoothed, so the
    /// alarm also covers a satellite that never locks. Empty without a satellite route or a readable master clock.
    func satelliteClockReadings(paced: Bool = false) -> [String: Double] {
        guard nChannelTransportSession != nil, let master = selectedOutputDevice else { return [:] }
        let devices = outputDevices
        let satellites = clockDoctorReports().filter { $0.state == .running && $0.uid != master.uid }.compactMap { report in
            devices.first { $0.uid == report.uid }.map { ClockDriftDevice(uid: $0.uid, deviceID: $0.deviceID, name: $0.name) }
        }
        guard !satellites.isEmpty else { return [:] }
        let reference = ClockDriftDevice(uid: master.uid, deviceID: master.deviceID, name: master.name)
        return paced ? SatelliteDriftWatch.shared.pacedPoll(master: reference, satellites: satellites)
            : SatelliteDriftWatch.shared.poll(master: reference, satellites: satellites)
    }

    /// E37 G28: the Transport page's clock sync card; nil with the flag off or without satellites.
    var clockSyncTransportSummary: (value: String, detail: String)? {
        guard FeatureFlags().isEnabled(.clockSync) else { return nil }
        return ClockHealth.transportSummary(
            reports: clockDoctorReports(), devices: outputDevices, meterPPM: satelliteClockReadings())
    }

    /// The device that runs the graph's clock: the selected output (a multi-device route requires it to be the reference).
    var clockMasterUID: String? { selectedOutputDevice?.uid }

    /// The device the master rule recommends for the current routing; nil with fewer than two devices.
    func recommendedClockMasterUID() -> String? {
        ClockMasterAdvisor.recommendedMaster(
            scores: ClockMasterAdvisor.scores(routing: speakerRoutingConfiguration, profile: outputDeviceProfileConfiguration),
            selectedUID: selectedOutputDevice?.uid)
    }

    /// The user override: make `uid` the clock master. Changes the selected output and the profile's reference device
    /// together, only while stopped (the same rule as every routing change).
    func useAsClockMaster(uid: String) throws {
        try requireNoSetupChange()  // before the profile, so both parts are refused together
        if processingOffHoldBuilt { return try rebuildingProcessingOffHold { try useAsClockMaster(uid: uid) } }
        guard lifecycleState == .idle else { throw MultiOutputRoutingError.routingChangeRequiresIdle }
        if var profile = outputDeviceProfileConfiguration, profile.enabled, profile.referenceDeviceUID != uid {
            profile.referenceDeviceUID = uid
            try replaceOutputDeviceProfileConfiguration(profile)
        }
        try selectOutput(uid: uid)
    }

    // MARK: E37 S4a: device offset compensation and measurement

    /// Each output device's path latency for the routing compiler's alignment (G10), keyed by device UID: the HAL latency,
    /// plus for a satellite its path latency and the stored residual for the pair and rates (reported only, "estimated",
    /// until measured). Empty with `e37.clock-sync` off or when the route does not use the satellite path, so the graph is
    /// then compiled exactly as before.
    func deviceLatencyEntries(session: CoreAudioNChannelTransportSession) -> [String: DeviceLatencyCompensation.Entry] {
        guard FeatureFlags().isEnabled(.clockSync), let output = session.satelliteOutput else { return [:] }
        let snapshot = output.latencySnapshot()
        guard let master = snapshot.master, !snapshot.satellites.isEmpty else { return [:] }
        let estimated = outputGroupEstimatedOffsets(output: output)  // E39 S6a: empty unless a group's check has run
        return DeviceLatencyCompensation.entries(
            master: DeviceLatencyCompensation.Device(
                uid: master.uid, rate: master.rate, halLatencySeconds: master.halLatencySeconds, addedLatencySeconds: 0),
            satellites: snapshot.satellites.map {
                DeviceLatencyCompensation.Device(
                    uid: $0.uid, rate: $0.rate, halLatencySeconds: $0.halLatencySeconds, addedLatencySeconds: $0.addedLatencySeconds,
                    estimatedOffsetSeconds: estimated[$0.uid])
            },
            table: storedDeviceOffsets)
    }

    func deviceLatencyCompensation(session: CoreAudioNChannelTransportSession) -> [String: Double] {
        DeviceLatencyCompensation.seconds(deviceLatencyEntries(session: session))
    }

    /// E37 S4a: once the satellites are up, the device latencies are known; align the outputs to them. The routed start
    /// calls this right after creating the session; the session forwards it to its already running satellite controller.
    func observeSatelliteChanges(of session: CoreAudioNChannelTransportSession) {
        session.onSatellitesChanged = { [weak self, weak session] in
            MainActor.assumeIsolated {
                self?.refreshDeviceOffsetCompensation()
                if let session { self?.scheduleOutputGroupOffsetCheck(session: session) }  // E39 S6a: no-op unless a group plays
            }
        }
    }

    /// The routed start's session: on the HAL, or (debug builds, E37 G31) from a test's factory on a fake driver, so the
    /// `observeSatelliteChanges` call after it in `buildRoutedTransport` is pinned by a test.
    func makeRoutedSession(_ request: RoutedSessionRequest) throws -> CoreAudioNChannelTransportSession {
        #if DEBUG
        if let factory = transport.routedSessionFactoryForTesting { return try factory(request) }
        #endif
        return try CoreAudioNChannelTransportSession(
            selectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph,
            outputGain: request.outputGain, audioUnitRack: request.audioUnitRack,
            unifiedGraphConfiguration: request.configuration, outputSilenced: request.outputSilenced)
    }

    /// Called when satellites come up or go and after a measurement: rebuilds the running graph through the normal live
    /// edit when the alignment would move by at least a quarter frame. A refused rebuild keeps the running graph and says why.
    func refreshDeviceOffsetCompensation() {
        guard let session = nChannelTransportSession, session.routePlan.isRouted, let output = session.satelliteOutput,
              liveGraphEditsAvailable else { return }
        let map = deviceLatencyCompensation(session: session)
        guard DeviceLatencyCompensation.moved(
            from: output.appliedDeviceLatencySeconds, to: map, sampleRate: session.outputFormat.sampleRate) else { return }
        do {
            try republishLiveGraph(currentLiveGraphInputs)
            output.appliedDeviceLatencySeconds = map
        } catch {
            setLastError("Device offset compensation was not applied: \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
        }
    }

    /// Measures the offset between the master and `satelliteUID` with the loopback cables in `setup`, stores the residual
    /// in the output device profile and re-aligns the running graph. The satellite must be locked. A borrowed speaker
    /// channel needs `amplifierOffConfirmed` (Q13). The "Measure offset" sheet (S4b) is the user-facing caller.
    @discardableResult
    func measureDeviceOffset(
        satelliteUID: String, setup: DeviceOffsetLoopbackSetup, amplifierOffConfirmed: Bool = false,
        recorder injected: ClockOffsetLoopbackRecording? = nil
    ) async throws -> DeviceOffsetRecord {
        try requireStoredCrossover()  // E36 S13: the probe plays straight to the outputs, also over a silent session
        guard FeatureFlags().isEnabled(.clockSync), let session = nChannelTransportSession,
              let output = session.satelliteOutput else { throw ClockOffsetMeasurementError.noProbe }
        // Q13 against the live path (not the stored routing, which is nil for a profile-only session).
        let driven = session.routePlan.drivenPhysicalChannels
        try setup.checkCables(amplifierOffConfirmed: amplifierOffConfirmed) { cable in
            output.probeChannel(deviceUID: cable.deviceUID, channel: cable.channel).map { driven.contains($0) }
        }
        let snapshot = output.latencySnapshot()
        guard let master = snapshot.master, let satellite = snapshot.satellites.first(where: { $0.uid == satelliteUID }),
              satellite.followerState == N60_CLOCK_STATE_LOCKED || satellite.followerState == N60_CLOCK_STATE_BYPASS,
              let masterCable = setup.output(deviceUID: master.uid), let satelliteCable = setup.output(deviceUID: satelliteUID),
              let masterChannel = output.probeChannel(deviceUID: master.uid, channel: masterCable.channel),
              let satelliteChannel = output.probeChannel(deviceUID: satelliteUID, channel: satelliteCable.channel)
        else { throw ClockOffsetMeasurementError.noProbe }
        let recorder: ClockOffsetLoopbackRecording
        if let injected {
            recorder = injected
        } else {
            guard let input = ((try? CoreAudioInputDeviceCatalog().inputDevices()) ?? []).first(where: { $0.uid == setup.inputDeviceUID }) else {
                throw ClockOffsetMeasurementError.recorder("the loopback input is not connected")
            }
            recorder = try CoreAudioLoopbackRecorder(
                deviceID: input.deviceID, channelA: setup.inputChannelA, channelB: setup.inputChannelB)
        }
        let measurer = ClockOffsetMeasurer(probe: output, recorder: recorder, masterRate: master.rate)
        let result = try await measurer.measure(
            masterChannel: masterChannel, satelliteChannel: satelliteChannel, masterName: master.uid, satelliteName: satelliteUID,
            reportedMasterSeconds: master.halLatencySeconds ?? 0,
            reportedSatelliteSeconds: (satellite.halLatencySeconds ?? 0) + satellite.addedLatencySeconds)
        let record = DeviceOffsetRecord(
            masterUID: master.uid, masterRate: master.rate, satelliteUID: satelliteUID, satelliteRate: satellite.rate,
            residualSeconds: result.residualSeconds, spreadMasterFrames: result.spreadMasterFrames, measuredAt: Date())
        var table = storedDeviceOffsets ?? DeviceOffsetTable()
        table.store(record)
        // E39 S6a: a loopback measurement re-baselines the start check (the offset it just measured is the reference now).
        if let status = output.offsetStatuses[satelliteUID], let unexplained = status.unexplainedSeconds {
            table.storeStartBaseline(StartOffsetBaseline(
                leaderUID: master.uid, leaderRate: master.rate, memberUID: satelliteUID, memberRate: satellite.rate,
                seconds: unexplained, measured: true, storedAt: Date()))
        }
        table.loopback = setup
        commitDeviceOffsets(table, because: "device offsets reach the graph through the alignment refresh below")
        refreshDeviceOffsetCompensation()
        return record
    }
}
