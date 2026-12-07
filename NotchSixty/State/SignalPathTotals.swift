import Foundation

/// E31 S2 (design notes 3 and 4): what the Signal path page adds around `SignalPathModel`. Pure value types and rules, built
/// from reads the engine makes on the control plane; nothing here touches the audio thread or the live graph.

/// E31 S3 (G12): what sits in front of the graph. Tap path: the private aggregate's input side (its buffer, latency and
/// safety offset) plus the bridge's steady-state queue. Virtual-driver path: the ring prime the reader holds plus the same
/// bridge queue. Timing model (also the reference lab's, `e31_lipsync_reference.py`): a sample waits for its capture buffer
/// to fill, then for the queue ahead of it, so both count whole.
struct SignalPathInputBuffering: Equatable, Sendable {
    enum Path: String, Equatable, Sendable {
        case processTap
        case virtualDriver
    }

    var path: Path
    /// Tap path: the aggregate's input buffer plus its input latency and safety offset. Driver path: the ring prime.
    var captureSeconds: Double
    /// The bridge's steady-state target fill, less the part of the capture block it already holds when it converts the
    /// rate (G21): the two callbacks then run at different periods, not phase-locked, so on average a sample waits for
    /// half the shorter of the two periods after its block arrives, not for the whole block. The legacy adaptive SRC
    /// settles to this fill within about five minutes of a start (G29); the total reports the settled value.
    var queueSeconds: Double
    /// E35 S3 (G16): the surround-from-two-speakers render on the capture side (`n60_xtc_surround_latency_frames`), which
    /// delays the programme before it reaches the bridge queue; 0 when the matrix fold (or no fold) runs.
    var renderSeconds: Double = 0

    /// The capture buffer and the bridge queue (the "Capture input buffer" line).
    var bufferSeconds: Double { captureSeconds + queueSeconds }
    /// Everything in front of the graph, for the lip-sync total.
    var seconds: Double { bufferSeconds + renderSeconds }

    /// From a session's capture side. `aggregateReading` is the aggregate's input-scope Core Audio reading (tap path only);
    /// `outputBufferSeconds` the output's I/O buffer (the output callback's period), nil when unknown.
    static func make(
        _ buffering: TransportCaptureBuffering, aggregateReading: AudioDeviceLatencyReader.Reading?,
        outputBufferSeconds: Double? = nil
    ) -> SignalPathInputBuffering? {
        let rate = buffering.inputRate
        guard rate.isFinite, rate > 0 else { return nil }
        let target = Double(buffering.bridgeTargetFrames) / rate
        let render = Double(buffering.captureRenderFrames) / rate
        if let prime = buffering.ringPrimeFrames {
            return SignalPathInputBuffering(
                path: .virtualDriver, captureSeconds: Double(prime) / rate, queueSeconds: target, renderSeconds: render)
        }
        // Tap path without an aggregate reading (no aggregate yet): not reported, rather than a 0 ms capture side.
        guard let aggregateReading else { return nil }
        let capture = aggregateReading.bufferSeconds + aggregateReading.latencySeconds
        // G21: the capture side above counts the whole capture block (the aggregate's buffer, one capture period). With a
        // rate-converting bridge (clock core or legacy SRC) a sample's mean wait from its block's arrival to the output
        // callback that reads it is half the shorter period, and the queue behind it is the target; so the queue line is
        // the target less (block - shorter / 2). Downsampling or near-equal rates: half the block. Neither resampler's
        // kernel adds anything beyond the fill (`n60core_lipsync_input_delay`).
        let block = aggregateReading.bufferSeconds
        let shorter = min(block, outputBufferSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? block)
        let held = buffering.rateConverting ? min(block - shorter / 2, target) : 0
        return SignalPathInputBuffering(
            path: .processTap, captureSeconds: capture, queueSeconds: target - held, renderSeconds: render)
    }
}

/// The total delay the app adds (lip sync, design note 4). "Added by Notch Sixty" is the input side (capture buffer and the
/// bridge queue, or the driver's ring), the graph's latency (the lane maximum, which already holds the AU rack, the EQ's
/// linear-phase delay and the satellite alignment delays the routing compiler put in the graph) and the output I/O buffer.
/// "To the speaker" also adds the device's own latency.
struct SignalPathTotals: Equatable, Sendable {
    var sampleRate: Double
    /// `SignalPathModel.graphLatencyFrames`: the largest lane, as the core reports it.
    var graphFrames: Int
    /// The output device's I/O buffer, in seconds; nil when it could not be read.
    var bufferSeconds: Double?
    /// The output device's own latency (HAL latency, safety offset, stream latency). With satellites, the earliest device's
    /// (`alignedDeviceSeconds`): the compiler delays every other output to land with the slowest one, so the lane with the
    /// largest graph delay is the fastest device's.
    var deviceSeconds: Double?
    /// The AU rack's declared latency, shown on its own line. It is not added to `graphFrames`: the graph total holds the
    /// rack only where it raises the lane maximum (`SignalPathModel.graphLatencyFrames`, G23), so this can exceed the part
    /// of `graphFrames` the rack accounts for.
    var rackFrames: Int = 0
    /// E31 S3 (G12): the input side; nil when the session could not report it.
    var input: SignalPathInputBuffering?

    var graphSeconds: Double { sampleRate > 0 ? Double(graphFrames) / sampleRate : 0 }
    var addedSeconds: Double { (input?.seconds ?? 0) + graphSeconds + (bufferSeconds ?? 0) }
    var toSpeakerSeconds: Double? { deviceSeconds.map { addedSeconds + $0 } }
    var virtualDriverInput: Bool { input?.path == .virtualDriver }

    static func milliseconds(_ seconds: Double) -> String { String(format: "%.1f ms", seconds * 1_000) }

    var addedText: String { Self.milliseconds(addedSeconds) }
    var toSpeakerText: String { toSpeakerSeconds.map(Self.milliseconds) ?? "Not reported by the device" }
    var inputText: String? { input.map { Self.milliseconds($0.bufferSeconds) } }
    /// E35 S3 (G16): the surround render's delay, when it runs.
    var surroundRenderText: String? {
        guard let render = input?.renderSeconds, render > 0 else { return nil }
        return Self.milliseconds(render)
    }

    /// The lip-sync hint (design note 4). With the virtual driver as the input, macOS already receives "to the speaker"
    /// from the driver (E36 G13), so the player needs no offset for the app's own delay.
    func hint(virtualDriverInput: Bool) -> String {
        if virtualDriverInput {
            return "Video players already receive the delay to the speaker from the Notch Sixty driver, so no audio offset is needed."
        }
        return "If video looks ahead of the sound, set the video player's audio offset to \(addedText)."
    }

    /// The hint for the input this total was read on.
    var hint: String { hint(virtualDriverInput: virtualDriverInput) }

    /// A short form for the Dashboard tile.
    var shortHint: String {
        virtualDriverInput ? "Video players get this from the driver" : "Video audio offset: \(addedText)"
    }

    /// The device latency the total adds after "added by Notch Sixty". One output: its own. Satellites (the E37 map by UID):
    /// the earliest device, because the routing compiler delays each lane so every device lands with the slowest one. Until
    /// the compiler has applied the current E37 alignment (or for a move under its rebuild threshold) this under-reports by
    /// up to the satellite spread; the next poll corrects it.
    static func alignedDeviceSeconds(single: Double?, satellites entries: [String: Double]) -> Double? {
        entries.values.min() ?? single
    }

    /// What the virtual driver tells macOS (E36 G13): "added by Notch Sixty" and the device latency, in frames at the output
    /// rate (the driver runs at the DAC's rate), so the written total is "to the speaker". nil until the rate is known.
    var driverLatencyInputs: DriverLatencyInputs? {
        guard sampleRate.isFinite, sampleRate > 0 else { return nil }
        func frames(_ seconds: Double) -> UInt32 { UInt32(clamping: Int((max(seconds, 0) * sampleRate).rounded())) }
        return DriverLatencyInputs(addedDelayFrames: frames(addedSeconds), deviceLatencyFrames: frames(deviceSeconds ?? 0))
    }
}

/// One satellite device's row (E37 G10 and G15): the path latency and offset compensation from the E37 map and the lock line.
struct SignalPathSatelliteRow: Equatable, Sendable, Identifiable {
    var id: String { uid }
    var uid: String
    var name: String
    /// The device's path latency in seconds (HAL latency, what the satellite path adds, and the stored residual).
    var pathLatencySeconds: Double
    /// false: reported latencies only, "estimated" until the offset is measured.
    var measured: Bool
    /// How much later than the master this device is, in seconds (what the routing compiler delays the others by).
    var offsetFromMasterSeconds: Double
    /// "Locked to <device>: no resampling", or the resampler state (`ClockDoctorText.status`).
    var lockLine: String
    /// The satellite follows the clock by resampling (not locked 1:1), which breaks bit-exact.
    var resampling: Bool

    var latencyText: String {
        SignalPathTotals.milliseconds(pathLatencySeconds) + (measured ? "" : " (estimated)")
    }

    /// Rows for every satellite report, in the report order. `entries` is the E37 map (`deviceLatencyEntries`), keyed by UID.
    static func rows(
        reports: [SatelliteReport], devices: [AudioOutputDevice], masterUID: String?,
        entries: [String: DeviceLatencyCompensation.Entry], now: Date = Date()
    ) -> [SignalPathSatelliteRow] {
        let masterName = devices.first { $0.uid == masterUID }?.name ?? "the master"
        let masterSeconds = masterUID.flatMap { entries[$0]?.seconds } ?? 0
        return reports.map { report in
            let entry = entries[report.uid]
            let name = devices.first { $0.uid == report.uid }?.name ?? report.uid
            let locked = report.followerState == N60_CLOCK_STATE_LOCKED
            return SignalPathSatelliteRow(
                uid: report.uid, name: name, pathLatencySeconds: entry?.seconds ?? report.addedLatencySeconds,
                measured: entry?.measured ?? false, offsetFromMasterSeconds: (entry?.seconds ?? 0) - masterSeconds,
                lockLine: ClockDoctorText.status(report: report, masterName: masterName, lockedForSeconds: nil),
                resampling: locked)
        }
    }
}

/// Live values of one poll (4 Hz), from the shared meter hub: the only reader of the read-and-reset meters.
struct SignalPathLive: Equatable, Sendable {
    /// Peak (dBFS) per meter point and lane 0 and 1 (the stereo readings the hub carries); nil when not reported.
    var peakDBFS: [UInt32: [Double]] = [:]
    /// Gain reduction (positive dB) per stage kind that reports one.
    var reductionDB: [UInt32: Float] = [:]

    static let floorDB = -120.0

    /// The meter stage kinds the hub reports peaks for: input, post-EQ and final output (the other two meter points, the
    /// analyser taps, have no hub reading, see E31 gap G11).
    static let meterKinds: [UInt32] = [N60_STAGE_METER_IN.rawValue, N60_STAGE_METER_OUT.rawValue, N60_STAGE_FINAL_METER.rawValue]

    func peak(forKind kind: UInt32, lane: Int) -> Double? {
        guard let values = peakDBFS[kind], lane >= 0, lane < values.count else { return nil }
        return values[lane]
    }

    func reduction(forKind kind: UInt32) -> Float? { reductionDB[kind] }

    /// The reductions the bit-exact part (d) looks at, named for the reason text.
    var namedReductions: [(name: String, db: Float)] {
        reductionDB.sorted { $0.key < $1.key }.map { (SignalPathNames.name(kind: $0.key), $0.value) }
    }

    static func db(linear: Float) -> Double { linear > 0 ? max(floorDB, 20 * log10(Double(linear))) : floorDB }
}
