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
    /// E31 S3 (G12): the capture side (tap aggregate and bridge queue, or the driver ring); nil when not reported.
    var input: SignalPathInputBuffering? = nil

    var satelliteResampling: Bool { satellites.contains { $0.resampling } }
}

/// E31 S3: the Core Audio reads behind the lip-sync total, shared by the page and the driver's latency source.
struct LipSyncReadings: Sendable {
    var bufferSeconds: Double?
    var deviceSeconds: Double?
    var input: SignalPathInputBuffering?
}

extension AudioIOEngine {
    /// nil while no graph renders. Control plane: takes the host lock, reads Core Audio properties.
    func signalPathSnapshot() -> SignalPathSnapshot? {
        guard let host = overloadLiveGraphHost else { return nil }
        let spec = host.appliedSpec
        let lanes = Int(spec.outputChannels)
        let protection = outputProtectionLanes
        let labels = (0..<lanes).map { lane in protection.first { $0.index == lane }?.label ?? "Output \(lane + 1)" }
        var satellites: [SignalPathSatelliteRow] = []
        if let session = nChannelTransportSession {
            let entries = deviceLatencyEntries(session: session)
            satellites = SignalPathSatelliteRow.rows(
                reports: clockDoctorReports(), devices: outputDevices, masterUID: clockMasterUID, entries: entries)
        }
        let readings = lipSyncReadings(sampleRate: spec.sampleRate)
        return SignalPathSnapshot(
            spec: spec, laneLabels: labels, outputFormat: selectedOutputDevice?.physicalFormats.first, rack: signalPathRack,
            satellites: satellites, bufferSeconds: readings.bufferSeconds, deviceSeconds: readings.deviceSeconds,
            input: readings.input)
    }

    /// The lip-sync total without building the page's model (Dashboard tile, the virtual driver's reported latency). The
    /// graph part is the core's lane maximum of the running graph, plus the rack when the spec does not carry it yet (the
    /// same rule `SignalPathModel` applies). nil while no graph renders. Control plane.
    func lipSyncTotals() -> SignalPathTotals? {
        guard let host = overloadLiveGraphHost else { return nil }
        let spec = host.appliedSpec
        guard spec.sampleRate > 0 else { return nil }
        let rack = signalPathRack
        let rackInSpec = spec.stages.contains { $0.kind == N60_STAGE_EXTERNAL.rawValue }
        let rackFrames = rack.map(\.latencyFrames) ?? 0
        let graphFrames = Int(host.latencyFrames) + (rackInSpec ? 0 : rackFrames)
        let readings = lipSyncReadings(sampleRate: spec.sampleRate)
        return SignalPathTotals(
            sampleRate: spec.sampleRate, graphFrames: graphFrames, bufferSeconds: readings.bufferSeconds,
            deviceSeconds: readings.deviceSeconds, rackFrames: rackFrames, input: readings.input)
    }

    private var signalPathRack: SignalPathRack? {
        stagedAudioUnitRack.map { SignalPathRack(latencyFrames: max($0.latencyFrames, 0), channelCount: $0.format.channelCount) }
    }

    /// The output buffer and device latency of the selected output (with satellites, the earliest device of the E37 map,
    /// `SignalPathTotals.alignedDeviceSeconds`) and the running session's capture side.
    func lipSyncReadings(sampleRate rate: Double) -> LipSyncReadings {
        var readings = LipSyncReadings()
        if let device = selectedOutputDevice, rate > 0 {
            let reading = AudioDeviceLatencyReader.read(deviceID: device.deviceID, input: false, fallbackRate: rate)
            readings.bufferSeconds = reading.bufferSeconds
            readings.deviceSeconds = reading.latencySeconds
        }
        if let session = nChannelTransportSession {
            let entries = DeviceLatencyCompensation.seconds(deviceLatencyEntries(session: session))
            readings.deviceSeconds = SignalPathTotals.alignedDeviceSeconds(single: readings.deviceSeconds, satellites: entries)
        }
        let capture = transportSession?.captureBuffering
            ?? nChannelTransportSession?.captureBuffering
            ?? binauralHeadphoneTransportSession?.captureBuffering
        if let capture {
            let aggregate = capture.aggregateDeviceID.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }.map {
                AudioDeviceLatencyReader.read(deviceID: $0, input: true, fallbackRate: capture.inputRate)
            }
            readings.input = SignalPathInputBuffering.make(capture, aggregateReading: aggregate)
        }
        return readings
    }
}
