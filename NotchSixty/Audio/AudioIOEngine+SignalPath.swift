import CoreAudio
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

/// E31 S7 part 2 (G13, G25): what the lip-sync readings need from the engine, copied on the main actor in one pass (the
/// satellite entries once, under the satellite controller's lock). `read()` makes the Core Audio property reads and runs
/// on any thread, so the page, the Dashboard and the driver source make them off the main actor.
struct LipSyncGather: Sendable {
    var sampleRate: Double
    /// The selected output device; nil when none is selected.
    var outputDeviceID: AudioDeviceID?
    /// Each device's aligned path latency from the E37 map (`DeviceLatencyCompensation.seconds`); empty without satellites.
    var satelliteSeconds: [String: Double] = [:]
    /// True when a routed (N-channel) session runs: its map decides the device latency even when empty.
    var routed = false
    var capture: TransportCaptureBuffering?

    /// The HAL reads (output buffer and latency, the tap aggregate's input side). Any thread; never the audio thread.
    func read() -> LipSyncReadings {
        var readings = LipSyncReadings()
        if let outputDeviceID, sampleRate > 0 {
            let reading = AudioDeviceLatencyReader.read(deviceID: outputDeviceID, input: false, fallbackRate: sampleRate)
            readings.bufferSeconds = reading.bufferSeconds
            readings.deviceSeconds = reading.latencySeconds
        }
        if routed {
            readings.deviceSeconds = SignalPathTotals.alignedDeviceSeconds(single: readings.deviceSeconds, satellites: satelliteSeconds)
        }
        if let capture {
            let aggregate = capture.aggregateDeviceID.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }.map {
                AudioDeviceLatencyReader.read(deviceID: $0, input: true, fallbackRate: capture.inputRate)
            }
            readings.input = SignalPathInputBuffering.make(
                capture, aggregateReading: aggregate, outputBufferSeconds: readings.bufferSeconds)
        }
        return readings
    }
}

/// The page's snapshot before its Core Audio reads: everything in-process, copied on the main actor.
struct SignalPathGather: Sendable {
    var spec: UnifiedGraphSpec
    var laneLabels: [String]
    var outputFormat: OutputStreamFormat?
    var rack: SignalPathRack?
    var satellites: [SignalPathSatelliteRow]
    var lipSync: LipSyncGather

    func snapshot() -> SignalPathSnapshot {
        let readings = lipSync.read()
        return SignalPathSnapshot(
            spec: spec, laneLabels: laneLabels, outputFormat: outputFormat, rack: rack, satellites: satellites,
            bufferSeconds: readings.bufferSeconds, deviceSeconds: readings.deviceSeconds, input: readings.input)
    }
}

/// The lip-sync total before its Core Audio reads and, while a rack is staged but not yet in the spec, its latency
/// description (G23).
struct LipSyncTotalsGather: Sendable {
    var spec: UnifiedGraphSpec
    var hostLatencyFrames: Int
    var rack: SignalPathRack?
    var lipSync: LipSyncGather

    func totals() -> SignalPathTotals {
        let graphFrames = SignalPathModel.graphLatencyFrames(published: spec, hostLatencyFrames: hostLatencyFrames, rack: rack)
        let readings = lipSync.read()
        return SignalPathTotals(
            sampleRate: spec.sampleRate, graphFrames: graphFrames, bufferSeconds: readings.bufferSeconds,
            deviceSeconds: readings.deviceSeconds, rackFrames: rack.map { max($0.latencyFrames, 0) } ?? 0, input: readings.input)
    }
}

extension AudioIOEngine {
    /// nil while no graph renders. Control plane: takes the host lock, reads Core Audio properties on the calling thread.
    /// The page uses `signalPathSnapshotOffMain()`.
    func signalPathSnapshot() -> SignalPathSnapshot? { signalPathGather()?.snapshot() }

    /// G13: the same snapshot with the Core Audio reads on a detached utility task; the main actor only copies state.
    func signalPathSnapshotOffMain() async -> SignalPathSnapshot? {
        guard let gather = signalPathGather() else { return nil }
        return await Task.detached(priority: .utility) { gather.snapshot() }.value
    }

    /// The lip-sync total without building the page's model (Dashboard tile, the virtual driver's reported latency). The
    /// graph part is the core's lane maximum of the running graph; while the rack is staged but not yet in the spec, the
    /// lane maximum with the rack on its own lanes (`SignalPathModel.graphLatencyFrames`, the page's rule, G23). nil while
    /// no graph renders. Control plane: reads Core Audio properties on the calling thread; prefer `lipSyncTotalsOffMain()`.
    func lipSyncTotals() -> SignalPathTotals? { lipSyncTotalsGather()?.totals() }

    /// G25: the Dashboard's and the driver source's reading, with the Core Audio reads off the main actor.
    func lipSyncTotalsOffMain() async -> SignalPathTotals? {
        guard let gather = lipSyncTotalsGather() else { return nil }
        return await Task.detached(priority: .utility) { gather.totals() }.value
    }

    func signalPathGather() -> SignalPathGather? {
        guard let host = overloadLiveGraphHost else { return nil }
        let spec = host.appliedSpec
        let lanes = Int(spec.outputChannels)
        let protection = outputProtectionLanes
        let labels = (0..<lanes).map { lane in protection.first { $0.index == lane }?.label ?? "Output \(lane + 1)" }
        var satellites: [SignalPathSatelliteRow] = []
        // G25: the E37 map is read once per tick and shared by the rows and the device latency.
        var entries: [String: DeviceLatencyCompensation.Entry] = [:]
        if let session = nChannelTransportSession {
            entries = deviceLatencyEntries(session: session)
            satellites = SignalPathSatelliteRow.rows(
                reports: clockDoctorReports(), devices: outputDevices, masterUID: clockMasterUID, entries: entries)
        }
        return SignalPathGather(
            spec: spec, laneLabels: labels, outputFormat: selectedOutputDevice?.physicalFormats.first, rack: signalPathRack,
            satellites: satellites, lipSync: lipSyncGather(sampleRate: spec.sampleRate, entries: entries))
    }

    func lipSyncTotalsGather() -> LipSyncTotalsGather? {
        guard let host = overloadLiveGraphHost else { return nil }
        let spec = host.appliedSpec
        guard spec.sampleRate > 0 else { return nil }
        let entries = nChannelTransportSession.map { deviceLatencyEntries(session: $0) } ?? [:]
        return LipSyncTotalsGather(
            spec: spec, hostLatencyFrames: Int(host.latencyFrames), rack: signalPathRack,
            lipSync: lipSyncGather(sampleRate: spec.sampleRate, entries: entries))
    }

    private var signalPathRack: SignalPathRack? {
        stagedAudioUnitRack.map { SignalPathRack(latencyFrames: max($0.latencyFrames, 0), channelCount: $0.format.channelCount) }
    }

    /// The selected output (with satellites, the earliest device of the E37 map, `SignalPathTotals.alignedDeviceSeconds`)
    /// and the running session's capture side. In-process state only; `LipSyncGather.read()` makes the HAL reads.
    private func lipSyncGather(sampleRate rate: Double, entries: [String: DeviceLatencyCompensation.Entry]) -> LipSyncGather {
        LipSyncGather(
            sampleRate: rate, outputDeviceID: selectedOutputDevice?.deviceID,
            satelliteSeconds: DeviceLatencyCompensation.seconds(entries), routed: nChannelTransportSession != nil,
            capture: transportSession?.captureBuffering
                ?? nChannelTransportSession?.captureBuffering
                ?? binauralHeadphoneTransportSession?.captureBuffering)
    }
}
