import Foundation

/// E31 S2: everything the Signal path page reads from the engine, in one control-plane copy. Kept out of `AudioIOEngine.swift`
/// (no slice makes it longer).
struct SignalPathSnapshot: Sendable {
    /// The spec the running graph was built from, with the host's dither stages (`UnifiedGraphHost.appliedSpec`, G7).
    var spec: UnifiedGraphSpec
    var laneLabels: [String]
    /// The selected output's physical format (the first stream); nil when unknown.
    var outputFormat: OutputStreamFormat?
    var rack: SignalPathRack?
    var satellites: [SignalPathSatelliteRow]
    var bufferSeconds: Double?
    var deviceSeconds: Double?

    var satelliteResampling: Bool { satellites.contains { $0.resampling } }
}

extension AudioIOEngine {
    /// nil while no graph renders. Control plane: takes the host lock, reads Core Audio properties.
    func signalPathSnapshot() -> SignalPathSnapshot? {
        guard let host = overloadLiveGraphHost else { return nil }
        let spec = host.appliedSpec
        let lanes = Int(spec.outputChannels)
        let protection = outputProtectionLanes
        let labels = (0..<lanes).map { lane in protection.first { $0.index == lane }?.label ?? "Output \(lane + 1)" }
        let device = selectedOutputDevice
        let rate = spec.sampleRate
        var buffer: Double?
        var deviceSeconds: Double?
        if let device, rate > 0 {
            let reading = AudioDeviceLatencyReader.read(deviceID: device.deviceID, input: false, fallbackRate: rate)
            buffer = reading.bufferSeconds
            deviceSeconds = reading.latencySeconds
        }
        var satellites: [SignalPathSatelliteRow] = []
        if let session = nChannelTransportSession {
            let entries = deviceLatencyEntries(session: session)
            satellites = SignalPathSatelliteRow.rows(
                reports: clockDoctorReports(), devices: outputDevices, masterUID: clockMasterUID, entries: entries)
            if let slowest = entries.values.map(\.seconds).max() { deviceSeconds = slowest }
        }
        let rack = stagedAudioUnitRack.map {
            SignalPathRack(latencyFrames: max($0.latencyFrames, 0), channelCount: $0.format.channelCount)
        }
        return SignalPathSnapshot(
            spec: spec, laneLabels: labels, outputFormat: device?.physicalFormats.first, rack: rack,
            satellites: satellites, bufferSeconds: buffer, deviceSeconds: deviceSeconds)
    }
}
