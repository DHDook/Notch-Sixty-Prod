import Foundation

// E37 S4c: the engine's side of the aggregate offset (Q11 (ii)): measure it with the S4 loopback cables through the HAL
// measurement aggregate, store it beside the satellite record, and hand the table to the E8 alignment planner. Control
// plane only; kept out of `AudioIOEngine.swift`.
extension AudioIOEngine {
    /// The table the alignment planner corrects Lab captures with; nil with `e37.clock-sync` off, so the planner then
    /// behaves exactly as before.
    func aggregateOffsetTableForAlignment() -> DeviceOffsetTable? {
        guard FeatureFlags().isEnabled(.clockSync) else { return nil }
        return outputDeviceProfileConfiguration?.deviceOffsets ?? DeviceOffsetTable()
    }

    /// Measures how much later `satelliteUID` plays than the master through the measurement aggregate, with the cables in
    /// `setup`, and stores it in the output device profile. Needs the running satellite path (its route plan names both
    /// devices and its live plan answers the Q13 cable check); playback stops for the pass, like any Lab measurement.
    /// `makeTransport` replaces the Core Audio transport in tests.
    @MainActor
    @discardableResult
    func measureAggregateOffset(
        satelliteUID: String, setup: DeviceOffsetLoopbackSetup, amplifierOffConfirmed: Bool = false,
        makeTransport injected: AggregateOffsetTransportFactory? = nil
    ) async throws -> AggregateOffsetRecord {
        guard FeatureFlags().isEnabled(.clockSync), let session = nChannelTransportSession,
              let output = session.satelliteOutput else { throw ClockOffsetMeasurementError.noProbe }
        let plan = session.routePlan
        let driven = plan.drivenPhysicalChannels
        try setup.checkCables(amplifierOffConfirmed: amplifierOffConfirmed) { cable in
            output.probeChannel(deviceUID: cable.deviceUID, channel: cable.channel).map { driven.contains($0) }
        }
        let masterUID = plan.referenceDeviceUID
        guard masterUID != satelliteUID, plan.orderedDeviceUIDs.contains(satelliteUID),
              let masterCable = setup.output(deviceUID: masterUID), let satelliteCable = setup.output(deviceUID: satelliteUID),
              let masterChannel = output.probeChannel(deviceUID: masterUID, channel: masterCable.channel),
              let satelliteChannel = output.probeChannel(deviceUID: satelliteUID, channel: satelliteCable.channel)
        else { throw ClockOffsetMeasurementError.noProbe }
        let rate = session.outputFormat.sampleRate
        let outputs = outputDevices
        let makeTransport: AggregateOffsetTransportFactory
        if let injected {
            makeTransport = injected
        } else {
            guard let input = ((try? CoreAudioInputDeviceCatalog().inputDevices()) ?? []).first(where: { $0.uid == setup.inputDeviceUID }) else {
                throw ClockOffsetMeasurementError.recorder("the loopback input is not connected")
            }
            makeTransport = { program, a, b, master, satellite in
                try MultichannelCalibrationTransport(
                    routePlan: plan, availableOutputs: outputs, input: input, inputChannelIndex: a, referenceInputChannelIndex: b,
                    program: program, physicalOutputChannelIndex: master, referenceProgram: satellite)
            }
        }
        let name = { (uid: String) in outputs.first { $0.uid == uid }?.name ?? uid }
        // The aggregate needs the devices to itself (the same rule as every Lab measurement).
        _ = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(self)
        let result = try await AggregateOffsetMeasurer.measure(
            sampleRate: rate, masterChannel: masterChannel, satelliteChannel: satelliteChannel,
            inputChannelA: Int(setup.inputChannelA), inputChannelB: Int(setup.inputChannelB),
            masterName: name(masterUID), satelliteName: name(satelliteUID), makeTransport: makeTransport)
        let record = AggregateOffsetRecord(
            referenceUID: masterUID, deviceUID: satelliteUID, sampleRate: rate, offsetSeconds: result.offsetSeconds,
            spreadFrames: result.spreadFrames, measuredAt: Date())
        var profile = outputDeviceProfileConfiguration ?? OutputDeviceProfileConfiguration()
        var table = profile.deviceOffsets ?? DeviceOffsetTable()
        table.storeAggregate(record)
        table.loopback = setup
        profile.deviceOffsets = table
        commitOutputDeviceProfileConfiguration(
            profile, after: publishingNothing(because: "the aggregate offset only corrects Lab captures; the live graph is unchanged"))
        return record
    }
}
