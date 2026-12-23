import Combine
import Foundation

/// E38 S38 (design note I16): what a music take needs from the app. The engine-backed implementation is
/// `EngineMusicTakeEnvironment`; tests inject a fake.
@MainActor
protocol MusicTakeEnvironment: AnyObject {
    /// Why a take cannot start (no microphone, permission, no output, wireless output), or nil.
    var readinessReason: String? { get }
    /// The speakers and subwoofers a take can play on, in order.
    var laneChoices: [MusicTakeLane] { get }
    /// The selected output's nominal rate, nil when there is no output.
    var outputSampleRate: Double? { get }
    /// The room measurement's sweep level, dBFS peak, which the track's RMS is matched to.
    var sweepLevelDBFS: Double { get }
    var microphoneName: String? { get }
    var microphoneCalibration: RoomCorrectionMicrophoneCalibration? { get }
    var captureStamp: RoomCaptureStamp? { get }
    /// The calibration transport for the take, graph bypassed (Q51), and the notice when playback was stopped for it.
    func makeTransport(lane: Int, program: RoomCorrectionSweepProgram) throws
        -> (transport: any MultichannelCalibrationTransporting, notice: String?)
    /// The bulk delay (samples from the take start) a loopback reference measured, nil when none is wired (G141).
    func loopbackDelaySamples(capture: MultichannelCalibrationCapture, prerollFrames: Int) -> Double?
    func observeOutputUID(_ onChange: @escaping @MainActor (String?) -> Void) -> AnyObject
    func beginDropoutWatch(ioDevice: UInt32?)
    /// Dropouts since the watch began; ends the watch.
    func endDropoutWatch() -> UInt64
}

struct MusicTakeLane: Equatable, Sendable {
    var index: Int
    var name: String
}

/// Runs one music take from the sheet: builds the played buffer, plays it through the calibration transport, runs the core
/// estimator off the main actor and keeps the result until the user saves or retakes. Every exit (finish, cancel, failure,
/// output change) cancels the transport and saves nothing.
@MainActor
final class MusicTakeController: ObservableObject {
    enum Phase: Equatable {
        case setup
        case preparing
        /// Playing and capturing; `progress` is 0...1 through the take.
        case playing(progress: Double)
        case analysing
        case result
        case failed(String)
    }

    @Published private(set) var phase = Phase.setup
    @Published var settings = MusicTakeSettings()
    @Published var lane = 0
    @Published private(set) var analysis: MusicTakeAnalysis?
    @Published private(set) var notice: String?
    @Published private(set) var warnings: [String] = []
    /// The buffer the last take played (also what the tests compare).
    private(set) var playedProgram: MusicTakeProgram?

    private let environment: MusicTakeEnvironment
    private let reader: MusicFileReading
    private let analyse: @Sendable (MusicTakeProgram, [Float], Int, Double?, RoomCorrectionMicrophoneCalibration?) throws
        -> MusicTakeAnalysis
    private var transport: (any MultichannelCalibrationTransporting)?
    private var outputToken: AnyObject?
    private var prerollFrames = 0
    private var run = 0

    init(
        environment: MusicTakeEnvironment, reader: MusicFileReading = AVMusicFileReader(),
        analyse: @escaping @Sendable (MusicTakeProgram, [Float], Int, Double?, RoomCorrectionMicrophoneCalibration?) throws
            -> MusicTakeAnalysis = { program, capture, preroll, delay, calibration in
                try MusicTakeAnalyzer.analyse(
                    program: program, capture: capture, prerollFrames: preroll, knownDelaySamples: delay,
                    microphoneCalibration: calibration)
            }
    ) {
        self.environment = environment
        self.reader = reader
        self.analyse = analyse
        lane = environment.laneChoices.first?.index ?? 0
        settings.sweepLevelDBFS = environment.sweepLevelDBFS
    }

    var laneChoices: [MusicTakeLane] { environment.laneChoices }

    var isRunning: Bool {
        switch phase {
        case .preparing, .playing, .analysing: true
        default: false
        }
    }

    /// Why Start is unavailable, or nil.
    var startRefusal: String? {
        if let reason = environment.readinessReason { return reason }
        if !environment.laneChoices.contains(where: { $0.index == lane }) { return "Choose a speaker to measure." }
        if settings.durationSeconds < MusicTakeSettings.minimumSeconds || settings.durationSeconds > MusicTakeSettings.maximumSeconds {
            return "The take must be \(Int(MusicTakeSettings.minimumSeconds)) to \(Int(MusicTakeSettings.maximumSeconds)) seconds."
        }
        if settings.startSeconds < 0 { return "The start point cannot be negative." }
        return nil
    }

    // MARK: - Flow

    /// Builds the buffer off the main actor, opens the transport and starts it. Returns when the take is playing or failed.
    func start() async {
        guard !isRunning else { return }
        if let refusal = startRefusal { phase = .failed(refusal); return }
        guard let rate = environment.outputSampleRate else { phase = .failed("No output device is selected."); return }
        run += 1
        let thisRun = run
        analysis = nil
        notice = nil
        warnings = []
        phase = .preparing
        let settings = settings
        let reader = reader
        let program: MusicTakeProgram
        do {
            program = try await Task.detached(priority: .userInitiated) {
                try MusicTakeSourceBuilder.build(settings: settings, deviceRate: rate, reader: reader)
            }.value
        } catch {
            if thisRun == run { fail(error) }
            return
        }
        guard thisRun == run, phase == .preparing else { return }
        playedProgram = program
        prerollFrames = Int((MusicTakeSettings.prerollSeconds * rate).rounded())
        var sweep = RoomCorrectionSweepSettings(sampleRate: rate)
        sweep.levelDBFS = settings.sweepLevelDBFS
        let sweepProgram = RoomCorrectionSweepProgram(
            settings: sweep, sampleRate: rate, sweepSamples: program.samples, inverseFilter: [],
            leadInFrames: prerollFrames, tailFrames: Int((MusicTakeSettings.tailSeconds * rate).rounded()))
        do {
            let made = try environment.makeTransport(lane: lane, program: sweepProgram)
            transport = made.transport
            notice = made.notice
            outputToken = environment.observeOutputUID { [weak self] _ in
                guard let self, self.isRunning else { return }
                self.endRun()
                self.phase = .failed("The output changed, so the take was stopped. Nothing was saved.")
            }
            environment.beginDropoutWatch(ioDevice: made.transport.ioDeviceID)
            try made.transport.start()
            phase = .playing(progress: 0)
        } catch {
            endRun()
            fail(error)
        }
    }

    /// Checks the transport: updates progress, and when the capture is complete runs the analysis off the main actor.
    func poll() async {
        guard case .playing = phase, let transport else { return }
        let thisRun = run
        guard let snapshot = transport.snapshot() else { return }
        guard snapshot.complete else {
            if snapshot.totalFrameCount > 0 {
                phase = .playing(progress: min(max(Double(snapshot.frameCursor) / Double(snapshot.totalFrameCount), 0), 1))
            }
            return
        }
        let capture: MultichannelCalibrationCapture
        do { capture = try transport.finishAndMaterialize() } catch {
            endRun()
            fail(error)
            return
        }
        self.transport = nil
        outputToken = nil
        let dropouts = environment.endDropoutWatch()
        guard let program = playedProgram else { return }
        phase = .analysing
        let delay = environment.loopbackDelaySamples(capture: capture, prerollFrames: prerollFrames)
        let calibration = environment.microphoneCalibration
        let preroll = prerollFrames
        let analyse = analyse
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try analyse(program, capture.offsetCorrected().samples, preroll, delay, calibration)
            }.value
            guard thisRun == run, phase == .analysing else { return }
            analysis = result
            if let estimated = capture.pendingOffset?.correction.warning { warnings.append(estimated) }
            if dropouts > 0 { warnings.append(MeasurementTakePolicy.warning(dropouts: dropouts)) }
            if result.confidence.noiseDuringTake {
                warnings.append("There was noise in the room during the take; the bands it reached are marked low-confidence.")
            }
            phase = .result
        } catch {
            guard thisRun == run else { return }
            fail(error)
        }
    }

    /// Cancels the take (releases the transport) and drops its result; nothing is saved.
    func cancel() {
        run += 1
        endRun()
        analysis = nil
        phase = .setup
    }

    func retake() { cancel() }

    private func endRun() {
        transport?.cancel()
        transport = nil
        outputToken = nil
        _ = environment.endDropoutWatch()
    }

    private func fail(_ error: Error) {
        phase = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
    }

    // MARK: - Save

    /// The record a finished take saves as: complex, with its impulse response, method `.music`.
    func record(createdAt: Date = Date()) -> MeasurementRecord? {
        guard phase == .result, let analysis, let program = playedProgram else { return nil }
        let dateText = createdAt.formatted(date: .abbreviated, time: .shortened)
        let laneName = environment.laneChoices.first { $0.index == lane }?.name ?? "Lane \(lane + 1)"
        var record = MeasurementRecord(
            name: "Music · \(laneName) · \(dateText)", group: "Music", tags: ["music"], createdAt: createdAt,
            sampleRate: program.sampleRate)
        record.channel = laneName
        record.notes = program.sourceName
        record.microphone = environment.microphoneName
        record.calibrationName = environment.microphoneCalibration?.sourceName
        record.timingTier = "none"
        record.method = .music
        record.responseKind = .complex
        record.response = RoomCorrectionFrequencyResponse(
            frequenciesHz: analysis.frequenciesHz, magnitudeDB: analysis.magnitudeDB, phaseRadians: nil)
        record.quality.sweepComplete = true
        record.quality.driftPPM = analysis.confidence.driftPPM
        // The stored impulse response has `removedSamples` taken off its front (G143): its direct arrival is at index
        // delay - removed, which is what every impulse-response consumer reads `directArrivalSeconds` as.
        record.quality.directArrivalSeconds =
            max(0, analysis.confidence.delaySamples - Double(analysis.confidence.removedSamples)) / program.sampleRate
        record.quality.warnings = warnings
        var confidence = analysis.confidence
        confidence.captureStamp = environment.captureStamp
        record.confidence = confidence
        return record
    }

    @discardableResult
    func save(to library: MeasurementLibrary, createdAt: Date = Date()) throws -> MeasurementRecord? {
        guard let record = record(createdAt: createdAt), let analysis else { return nil }
        let saved = try library.save(record, impulseResponse: analysis.impulseResponse)
        notice = "Saved to the library."
        return saved
    }
}
