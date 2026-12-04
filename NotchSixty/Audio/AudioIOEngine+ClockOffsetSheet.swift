import Foundation

// E37 S4b: the engine's side of the "Measure offset" sheet: which output channels a loopback cable may use, and a
// measurement entry that also returns the aligned latencies for the result text. Control plane only.
extension AudioIOEngine {
    /// Output channels of `deviceUID` on the running path: spare (nothing in the graph drives them) and borrowed (a routed
    /// speaker channel). Empty when the satellite path is not running. Judged from the live route plan, like the Q13 check.
    func offsetCableChoices(deviceUID: String) -> ClockOffsetCableChoices {
        guard let session = nChannelTransportSession, let output = session.satelliteOutput,
              let device = outputDevices.first(where: { $0.uid == deviceUID }) else { return ClockOffsetCableChoices(spare: [], borrowed: []) }
        let driven = session.routePlan.drivenPhysicalChannels
        var spare: [UInt32] = []
        var borrowed: [UInt32] = []
        for channel in 0..<device.outputChannelCount {
            guard let flat = output.probeChannel(deviceUID: deviceUID, channel: channel) else { continue }
            if driven.contains(flat) { borrowed.append(channel) } else { spare.append(channel) }
        }
        return ClockOffsetCableChoices(spare: spare, borrowed: borrowed)
    }

    /// Measures the pair and returns the record with the master's and the satellite's aligned path latency after it.
    func measureDeviceOffsetOutcome(
        satelliteUID: String, setup: DeviceOffsetLoopbackSetup, amplifierOffConfirmed: Bool
    ) async throws -> ClockOffsetOutcome {
        let record = try await measureDeviceOffset(
            satelliteUID: satelliteUID, setup: setup, amplifierOffConfirmed: amplifierOffConfirmed)
        let seconds = nChannelTransportSession.map { deviceLatencyCompensation(session: $0) } ?? [:]
        return ClockOffsetOutcome(
            record: record, masterSeconds: seconds[record.masterUID] ?? 0, satelliteSeconds: seconds[record.satelliteUID] ?? 0)
    }

    /// The sheet's model for one satellite, wired to this engine. `store` saves the table into the stored Playback System.
    @MainActor
    func makeOffsetSheetModel(
        satelliteUID: String, store: ((DeviceOffsetTable) -> Void)?
    ) -> ClockOffsetSheetModel? {
        guard let masterUID = clockMasterUID else { return nil }
        let name = { (uid: String) in self.outputDevices.first { $0.uid == uid }?.name ?? uid }
        return ClockOffsetSheetModel(
            masterUID: masterUID, masterName: name(masterUID), satelliteUID: satelliteUID, satelliteName: name(satelliteUID),
            masterRate: selectedOutputDevice?.nominalSampleRate ?? 48_000,
            inputs: (try? CoreAudioInputDeviceCatalog().inputDevices()) ?? [],
            choices: [masterUID: offsetCableChoices(deviceUID: masterUID), satelliteUID: offsetCableChoices(deviceUID: satelliteUID)],
            stored: outputDeviceProfileConfiguration?.deviceOffsets?.loopback,
            perform: { [weak self] setup, confirmed in
                guard let self else { throw ClockOffsetMeasurementError.noProbe }
                let outcome = try await self.measureDeviceOffsetOutcome(
                    satelliteUID: satelliteUID, setup: setup, amplifierOffConfirmed: confirmed)
                if let table = self.outputDeviceProfileConfiguration?.deviceOffsets { store?(table) }
                return outcome
            },
            performAggregate: { [weak self] setup, confirmed in
                // E37 S4c: the Lab (measurement aggregate) offset with the same cables.
                guard let self else { throw ClockOffsetMeasurementError.noProbe }
                let record = try await self.measureAggregateOffset(
                    satelliteUID: satelliteUID, setup: setup, amplifierOffConfirmed: confirmed)
                if let table = self.outputDeviceProfileConfiguration?.deviceOffsets { store?(table) }
                return record
            })
    }
}
