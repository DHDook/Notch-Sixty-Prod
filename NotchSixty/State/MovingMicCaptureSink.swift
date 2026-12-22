import Foundation

/// E38 S2 (design note 7): the moving-mic take's timeline in microphone samples. Every phase is counted on the
/// microphone's own clock, so the fade, the settling period and the capture line up with what the averager sees.
///
/// lead-in 0.25 s (the programme mute ramps, the input settles) | noise floor 2P (silent) | fade-in 3 s in 100 ms steps
/// from -60 dBFS | one settling period P | capture of whole periods | fade-out 0.5 s | stop. Everything but the noise
/// floor and the capture is discarded.
struct MovingMicTimeline: Equatable, Sendable {
    static let captureChoices: [Double] = [15, 30, 45, 60]
    static let defaultCaptureSeconds = 30.0
    static let levelRange: ClosedRange<Double> = -40 ... SignalGeneratorSettings.hardCeilingDB
    static let defaultLevelDB = SignalGeneratorSettings.defaultLevelDB
    /// The level the excitation starts at: silent, but the generator is active, so the programme is already muted.
    static let silentDB = -120.0
    static let fadeStartDB = -60.0
    static let fadeSteps = 30
    static let fadeOutSteps = 5
    static let stepSeconds = 0.1
    static let leadInSeconds = 0.25
    static let autoStopMarginSeconds = 2.0

    let sampleRate: Double
    let periodFrames: Int
    /// Whole periods averaged.
    let captureFrames: Int
    let levelDB: Double

    init(sampleRate: Double, captureSeconds: Double, levelDB: Double) {
        self.sampleRate = sampleRate
        periodFrames = MovingMicAverager.period(sampleRate: sampleRate)
        captureFrames = max(1, Int((captureSeconds * sampleRate / Double(max(1, periodFrames))).rounded(.down)))
        self.levelDB = min(max(levelDB, Self.levelRange.lowerBound), Self.levelRange.upperBound)
    }

    var leadInSamples: Int { Int((Self.leadInSeconds * sampleRate).rounded()) }
    var noiseFloorSamples: Int { 2 * periodFrames }
    var stepSamples: Int { max(1, Int((Self.stepSeconds * sampleRate).rounded())) }
    var settleSamples: Int { periodFrames }
    var captureSamples: Int { captureFrames * periodFrames }

    /// Samples before the capture starts (everything the countdown covers).
    var preCaptureSamples: Int { leadInSamples + noiseFloorSamples + Self.fadeSteps * stepSamples + settleSamples }
    var totalSamples: Int { preCaptureSamples + captureSamples + Self.fadeOutSteps * stepSamples }
    var totalSeconds: Double { Double(totalSamples) / sampleRate }
    /// The generator's own stop: the whole run plus 2 s, so a stuck UI cannot leave noise playing.
    var autoStopSeconds: Double { min(SignalGeneratorSettings.maxAutoStopSeconds, totalSeconds + Self.autoStopMarginSeconds) }

    /// Level posted at fade step `step` (0 ... fadeSteps): -60 dBFS rising in equal dB steps to the take level.
    func fadeLevel(step: Int) -> Double {
        let clamped = Double(min(max(step, 0), Self.fadeSteps))
        return Self.fadeStartDB + (levelDB - Self.fadeStartDB) * clamped / Double(Self.fadeSteps)
    }

    /// Level posted at fade-out step `step` (1 ... fadeOutSteps): the take level falling to -60 dBFS.
    func fadeOutLevel(step: Int) -> Double {
        let clamped = Double(min(max(step, 0), Self.fadeOutSteps))
        return levelDB + (Self.fadeStartDB - levelDB) * clamped / Double(Self.fadeOutSteps)
    }

    /// The generator settings for the take at `levelDB` (periodic band pink, band 20 Hz to 20 kHz capped at 0.45 fs).
    func settings(levelDB: Double) -> SignalGeneratorSettings {
        var settings = SignalGeneratorSettings()
        settings.kind = .periodicBandPink
        settings.levelDB = levelDB
        settings.ceilingDB = SignalGeneratorSettings.hardCeilingDB
        settings.lowHz = 20
        settings.highHz = 20_000
        settings.periodFrames = periodFrames
        settings.seed = 1
        settings.muteOtherAudio = true
        settings.autoStopSeconds = autoStopSeconds
        settings.stopOnOutputChange = true
        return settings
    }

    /// The averager parameters that match `settings(levelDB:)` at this rate and level.
    func averagerParams() -> n60_measure_movavg_params {
        var params = MovingMicAverager.defaults(sampleRate: sampleRate)
        let played = settings(levelDB: levelDB)
        params.low_hz = played.lowHz
        params.high_hz = played.stageHighHz(sampleRate: sampleRate)
        params.level_dbfs = played.effectiveLevelDB
        return params
    }
}

/// E38 S2: why a take ended without a result. The text is what the sheet shows.
enum MovingMicTakeFailure: Error, Equatable, LocalizedError {
    case clipped
    case tooManyRejected
    case tooFewFrames
    case noSignal
    case stopped(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .clipped: "The microphone clipped. Lower the level or the microphone input gain, then retake."
        case .tooManyRejected:
            "Too many periods were rejected (the microphone was knocked or covered, or samples were lost). Move slowly and steadily, then retake."
        case .tooFewFrames: "Too few periods were captured to average. Retake with a longer capture."
        case .noSignal: "The microphone did not hear the noise. Check the microphone and the speaker, then retake."
        case .stopped(let why), .failed(let why): why
        }
    }

    init(_ failure: MovingMicAverager.Failure) {
        switch failure {
        case .tooFewFrames: self = .tooFewFrames
        case .tooManyRejected: self = .tooManyRejected
        case .noSignal: self = .noSignal
        case .invalidMicrophoneCalibration: self = .failed("The microphone calibration file cannot be applied to this take.")
        case .invalidArguments(let code), .core(let code): self = .failed("The averager refused the take (\(code)).")
        }
    }
}

/// One accepted or rejected period, as the live view shows it.
struct MovingMicLiveFrame: Equatable, Sendable {
    var framesDone: Int
    var status: MovingMicAverager.Status
    /// The running average at 1/6 octave (uncalibrated), or nil before the first accepted frame.
    var curve: RoomCorrectionFrequencyResponse?
}

/// E38 S2: the take's sample clock and averager. Takes every block the monitor pipeline drains, labels it by the
/// timeline (noise, discard or signal) and reports each phase change, step and frame through `deliver`.
///
/// Thread: the monitor's drain queue (or, in tests, the caller), never an audio callback. Allocation: the averager is
/// created by the caller; a snapshot per period allocates its grid (off any realtime path). Synchronisation: `cancel`
/// and `markDropout` come from the main actor under a lock; everything else is touched only by `consume`. Sample rate:
/// the microphone's, which equals the output's. Channels: mono. Reset: one sink per take.
final class MovingMicCaptureSink: MonitorBlockSink, @unchecked Sendable {
    enum Event: Sendable {
        /// The noise floor is captured; post fade level `step` (0 starts the fade, `fadeSteps` reaches the take level).
        case fadeStep(Int)
        case captureStarted
        case frame(MovingMicLiveFrame)
        case captureDone(Result<MovingMicAverager.Result, MovingMicTakeFailure>)
        case fadeOutStep(Int)
        /// The fade-out is over: stop the noise.
        case finished
    }

    private enum Stage { case leadIn, noise, fade, settle, capture, fadeOut, done }

    let timeline: MovingMicTimeline
    private let averager: MovingMicAverager
    private let calibration: RoomCorrectionMicrophoneCalibration?
    private let deliver: @Sendable (Event) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var dropoutPending = false

    private var stage = Stage.leadIn
    private var remaining: Int
    private var step = 0
    private var framesDone = 0
    private var lastOverrun: UInt64?

    init(timeline: MovingMicTimeline, calibration: RoomCorrectionMicrophoneCalibration?, deliver: @escaping @Sendable (Event) -> Void) throws {
        self.timeline = timeline
        averager = try MovingMicAverager(params: timeline.averagerParams())
        self.calibration = calibration
        self.deliver = deliver
        remaining = timeline.leadInSamples
    }

    /// Stops labelling: later blocks are ignored and nothing more is delivered. Main actor.
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    /// Marks the frame the next block lands in as a dropout (reported by the dropout watcher). Main actor.
    func markDropout() {
        lock.lock(); dropoutPending = true; lock.unlock()
    }

    func consume(_ samples: [Float], overrunFrames: UInt64) {
        lock.lock()
        let stop = cancelled
        var dropout = dropoutPending
        dropoutPending = false
        lock.unlock()
        if stop || stage == .done { return }
        if let last = lastOverrun, overrunFrames > last { dropout = true }
        lastOverrun = overrunFrames
        samples.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < buffer.count, stage != .done, !isCancelled {
                let count = min(remaining, buffer.count - offset)
                if count > 0 {
                    let slice = UnsafeBufferPointer(rebasing: buffer[offset ..< offset + count])
                    if let kind = kind, (try? averager.push(slice, kind: kind, dropout: dropout && kind != .discard)) == nil {
                        finishCapture(.failure(.failed("The averager refused the microphone samples.")))
                        return
                    }
                    dropout = false
                    offset += count
                    remaining -= count
                }
                if remaining == 0 { advance() }
            }
        }
    }

    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    private var kind: MovingMicAverager.Kind? {
        switch stage {
        case .noise: .noise
        case .capture: .signal
        case .done: nil
        default: .discard
        }
    }

    private func advance() {
        switch stage {
        case .leadIn:
            stage = .noise
            remaining = timeline.noiseFloorSamples
        case .noise:
            stage = .fade
            step = 0
            remaining = timeline.stepSamples
            deliver(.fadeStep(0))
        case .fade:
            step += 1
            deliver(.fadeStep(step))
            if step >= MovingMicTimeline.fadeSteps {
                stage = .settle
                remaining = timeline.settleSamples
            } else {
                remaining = timeline.stepSamples
            }
        case .settle:
            stage = .capture
            remaining = timeline.periodFrames
            deliver(.captureStarted)
        case .capture:
            framesDone += 1
            reportFrame()
            guard stage == .capture else { return }
            if framesDone >= timeline.captureFrames {
                do { finishCapture(.success(try averager.finish(calibration: calibration))) } catch {
                    finishCapture(.failure((error as? MovingMicAverager.Failure).map(MovingMicTakeFailure.init) ?? .failed("\(error)")))
                }
            } else {
                remaining = timeline.periodFrames
            }
        case .fadeOut:
            step += 1
            deliver(.fadeOutStep(step))
            if step >= MovingMicTimeline.fadeOutSteps {
                stage = .done
                deliver(.finished)
            } else {
                remaining = timeline.stepSamples
            }
        case .done:
            break
        }
    }

    /// Reports the frame just closed, and ends the take early once it can no longer pass: more rejected frames than a
    /// quarter of the whole capture.
    private func reportFrame() {
        guard let snapshot = try? averager.snapshot() else { return }
        let status = snapshot.status
        var curve: RoomCorrectionFrequencyResponse?
        if status.acceptedFrames > 0 {
            let raw = RoomCorrectionFrequencyResponse(
                frequenciesHz: snapshot.frequenciesHz, magnitudeDB: snapshot.magnitudeDB, phaseRadians: nil)
            curve = RoomCorrectionFrequencyResponse(
                frequenciesHz: raw.frequenciesHz, magnitudeDB: MeasurementComparison.smooth(raw, .octave6), phaseRadians: nil)
        }
        deliver(.frame(MovingMicLiveFrame(framesDone: framesDone, status: status, curve: curve)))
        let allowed = Int((0.25 * Double(timeline.captureFrames)).rounded(.down))
        if status.rejectedFrames > allowed {
            finishCapture(.failure(2 * status.rejectedClipped >= status.rejectedFrames ? .clipped : .tooManyRejected))
        }
    }

    private func finishCapture(_ outcome: Result<MovingMicAverager.Result, MovingMicTakeFailure>) {
        deliver(.captureDone(outcome))
        stage = .fadeOut
        step = 0
        remaining = timeline.stepSamples
    }
}
