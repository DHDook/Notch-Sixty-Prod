import CoreAudio
import Foundation

/// E11 S8, design note 7: the RTA and SPL meter's input. An input-only IOProc on the microphone device (no
/// aggregate, no output, no tap) copies one channel into the core's SPSC ring (`N60MeasurementMonitorProc.c`);
/// a worker queue drains the ring through the SPL meter and the RTA every 50 ms and publishes readings to the
/// main actor. The audio callback never waits: a slow worker shows up as counted overrun frames.
enum MeasurementInputMonitorError: Error, LocalizedError, Equatable {
    case channelUnavailable
    case unsupportedFormat
    case allocationFailed
    case coreAudioFailure(String, Int32)

    var errorDescription: String? {
        switch self {
        case .channelUnavailable: "The selected microphone channel is unavailable."
        case .unsupportedFormat: "The monitor needs a 32-bit floating-point input stream."
        case .allocationFailed: "The monitor could not allocate its analysis buffers."
        case .coreAudioFailure(let action, let code): "Core Audio could not \(action) (\(code))."
        }
    }
}

@MainActor
final class MeasurementInputMonitor: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var reading: SPLReading?
    @Published private(set) var spectrum: RTASpectrum?
    @Published private(set) var overrunFrames: UInt64 = 0
    @Published private(set) var isCalibrated = false
    /// E30 S4: which microphone the calibration belongs to and where it came from; nil for a calibration that did not say.
    @Published private(set) var absoluteCalibration: AbsoluteMicrophoneCalibration?
    @Published private(set) var lastError: String?
    @Published private(set) var log = MeasurementLevelLog(calibrated: false, weighting: .a)
    /// The rate of the input being drained (the microphone's own, or the attached ring's); 0 when stopped.
    private(set) var sampleRate = 0.0

    var weighting = SPLWeighting.a
    var rtaSettings = RTASettings()
    var isLogging = false

    private let queue = DispatchQueue(label: "notchsixty.measurement.monitor", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var ring: MonitorSampleRing?
    private var context: OpaquePointer?
    private var ioProc: AudioDeviceIOProcID?
    private var deviceID: AudioDeviceID = 0
    private var pipeline: MeasurementMonitorPipeline?
    private var calibrationOffset = 0.0
    private var startedAt = Date()
    private let io: any InputCaptureIO

    init(io: any InputCaptureIO = CoreAudioInputCaptureIO()) { self.io = io }

    /// Frames waiting in the ring (0 when stopped).
    var bufferedFrames: Int { ring?.availableFrames ?? 0 }

    func start(microphone: AudioInputDevice, channel: Int) {
        guard !isRunning else { return }
        lastError = nil
        do {
            try openAndStart(microphone: microphone, channel: channel)
            isRunning = true
        } catch {
            teardown()
            lastError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    /// E24 S1: drains a ring that the level session's IOProc fills (the microphone channel of the calibration
    /// aggregate) through the same SPL meter and RTA. No IOProc of its own is created.
    func attach(ring externalRing: MonitorSampleRing, sampleRate: Double) {
        guard !isRunning else { return }
        lastError = nil
        do {
            let pipeline = try MeasurementMonitorPipeline(
                ring: externalRing, sampleRate: sampleRate, weighting: weighting, rta: rtaSettings,
                calibrationOffsetDB: calibrationOffset)
            ring = externalRing
            self.pipeline = pipeline
            self.sampleRate = sampleRate
            log = MeasurementLevelLog(calibrated: isCalibrated, weighting: weighting)
            startedAt = Date()
            startTimer(pipeline: pipeline)
            isRunning = true
        } catch {
            lastError = MeasurementInputMonitorError.allocationFailed.errorDescription
        }
    }

    func stop() {
        guard isRunning else { return }
        teardown()
        isRunning = false
    }

    /// Sets the meter so the tone now playing (an acoustic calibrator: 94 or 114 dB at 1 kHz) reads `referenceSPL`.
    /// `input` names the microphone the calibration belongs to (E30 S4).
    func calibrate(toReferenceSPL referenceSPL: Double, input: MeasurementInputKey? = nil) {
        guard let pipeline else { return }
        queue.async { [weak self] in
            guard let offset = pipeline.calibrate(toReferenceSPL: referenceSPL) else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.adoptCalibration(offsetDB: offset, input: input)
                    self?.isCalibrated = true
                }
            }
        }
    }

    private func adoptCalibration(offsetDB: Double, input: MeasurementInputKey?) {
        calibrationOffset = offsetDB
        absoluteCalibration = input.map { AbsoluteMicrophoneCalibration(input: $0, source: .acousticCalibrator) }
    }

    /// E30 S4: takes the offset a calibration file's sensitivity line gives (nil clears any calibration), for the meter
    /// running now and the ones started later.
    func setCalibration(offsetDB: Double?, input: MeasurementInputKey? = nil) {
        calibrationOffset = offsetDB ?? 0
        isCalibrated = offsetDB != nil
        absoluteCalibration = offsetDB == nil ? nil : input.map { AbsoluteMicrophoneCalibration(input: $0, source: .calibrationFile) }
        guard let pipeline else { return }
        let offset = calibrationOffset
        queue.async { pipeline.setCalibration(offsetDB: offset) }
    }

    /// E38 S2: hands every drained block to `sink` as well (nil removes it), on the worker queue, from the next drain.
    /// Returns false when nothing is running to drain.
    @discardableResult
    func setBlockSink(_ sink: MonitorBlockSink?) -> Bool {
        guard let pipeline else { return false }
        queue.async { pipeline.blockSink = sink }
        return true
    }

    func resetReadings() {
        guard let pipeline else { return }
        queue.async { pipeline.reset() }
    }

    func writeLog(named name: String, in directory: URL) throws -> URL {
        try log.write(named: name, in: directory)
    }

    // MARK: - Core Audio

    private func openAndStart(microphone: AudioInputDevice, channel: Int) throws {
        let (status, asbd) = io.inputFormat(of: microphone.deviceID)
        try Self.check(status, "read the input format")
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mSampleRate >= 8_000 else {
            throw MeasurementInputMonitorError.unsupportedFormat
        }
        guard channel >= 0, channel < Int(asbd.mChannelsPerFrame) else { throw MeasurementInputMonitorError.channelUnavailable }

        let sampleRate = asbd.mSampleRate
        let ring: MonitorSampleRing
        let pipeline: MeasurementMonitorPipeline
        do {
            ring = try MonitorSampleRing(capacityFrames: Self.ringFrames(sampleRate: sampleRate))
            pipeline = try MeasurementMonitorPipeline(
                ring: ring, sampleRate: sampleRate, weighting: weighting, rta: rtaSettings, calibrationOffsetDB: calibrationOffset)
        } catch {
            throw MeasurementInputMonitorError.allocationFailed
        }
        guard let context = N60MeasurementMonitorContextCreate(ring.handle, UInt32(channel)) else {
            throw MeasurementInputMonitorError.allocationFailed
        }
        self.ring = ring
        self.pipeline = pipeline
        self.sampleRate = sampleRate
        self.context = context
        self.deviceID = microphone.deviceID
        log = MeasurementLevelLog(calibrated: isCalibrated, weighting: weighting)

        let created = io.createIOProc(on: microphone.deviceID, context: context)
        ioProc = created.id
        try Self.check(created.status, "register the monitor callback")
        guard let ioProc = created.id else { throw MeasurementInputMonitorError.coreAudioFailure("register the monitor callback", -1) }
        startedAt = Date()
        startTimer(pipeline: pipeline)
        try Self.check(io.start(microphone.deviceID, ioProc), "start the monitor")
    }

    private func teardown() {
        timer?.cancel()
        timer = nil
        if let ioProc { io.stopAndDestroy(deviceID, ioProc) }
        ioProc = nil
        // Let a drain in flight finish before the analysers go; the block sink is cleared on the drain queue it lives on.
        let draining = pipeline
        queue.sync { draining?.blockSink = nil }
        if let context { N60MeasurementMonitorContextDestroy(context) }
        context = nil
        pipeline = nil
        ring = nil
        sampleRate = 0
    }

    private func startTimer(pipeline: MeasurementMonitorPipeline) {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        // `@Sendable`: runs on `queue`, not the main actor this is formed on. The analysers are used only on that queue and
        // the readings hop to main as values.
        source.setEventHandler { @Sendable [weak self] in
            pipeline.drain()
            let reading = pipeline.meter.read()
            let spectrum = pipeline.rta.read()
            let overruns = pipeline.ring.overrunFrames
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.reading = reading
                    self.spectrum = spectrum
                    self.overrunFrames = overruns
                    if self.isLogging, Int(reading.elapsedSeconds) > Int(self.log.rows.last?.seconds ?? -1) {
                        self.log.append(seconds: reading.elapsedSeconds.rounded(.down), reading: reading)
                    }
                }
            }
        }
        timer = source
        source.resume()
    }

    /// About two seconds of audio, a power of two, so a stalled worker overruns instead of growing.
    nonisolated static func ringFrames(sampleRate: Double) -> Int {
        var n = 1 << 14
        while Double(n) < sampleRate * 2, n < (1 << 20) { n <<= 1 }
        return n
    }

    private static func check(_ code: OSStatus, _ action: String) throws {
        guard code == noErr else { throw MeasurementInputMonitorError.coreAudioFailure(action, code) }
    }
}
