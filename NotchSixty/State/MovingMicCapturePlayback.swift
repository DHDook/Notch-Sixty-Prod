import CoreAudio
import Foundation

// E38 S2 (design note 7): where a moving-mic take's noise plays and where its microphone comes from.
// Unrouted layouts play through the level session (its own aggregate with the microphone, its ceiling, clamp and
// auto-stop); active-crossover (routed) layouts play through the running graph (`AudioIOEngine+MeasurementTake`) with
// the microphone opened on its own. Control plane, main actor; nothing here runs on an audio callback.

/// The ring and rate the microphone arrives on when the playback owns the input (the level session).
struct MovingMicPlaybackInput {
    let ring: MonitorSampleRing
    let sampleRate: Double
}

/// Plays the take's noise. `play` starts it (silent at first) and re-levels it; `stop` removes it.
@MainActor
protocol MovingMicPlayback: AnyObject {
    /// The microphone input the playback opened, or nil when the caller opens the microphone itself.
    var input: MovingMicPlaybackInput? { get }
    /// Called once when the noise stopped by itself (the generator's own auto-stop or the session ended).
    var onEnded: ((String) -> Void)? { get set }
    func play(_ settings: SignalGeneratorSettings, lane: Int) throws
    /// Removes the noise (the level session ramps it out first). Returns false when the engine kept it.
    @discardableResult func stop() -> Bool
}

/// The monitor the take drains through: the SPL meter and the averager share its one drain.
@MainActor
protocol MovingMicMonitoring: AnyObject {
    var isRunning: Bool { get }
    var lastError: String? { get }
    var sampleRate: Double { get }
    var reading: SPLReading? { get }
    func start(microphone: AudioInputDevice, channel: Int)
    func attach(ring: MonitorSampleRing, sampleRate: Double)
    func stop()
    @discardableResult func setBlockSink(_ sink: MonitorBlockSink?) -> Bool
}

extension MeasurementInputMonitor: MovingMicMonitoring {}

/// How the take reaches the speaker.
enum MovingMicRoute {
    /// Unrouted layout: the level session plays the noise and opens the microphone in its aggregate.
    case levelSession(LevelSessionRequest)
    /// Active-crossover layout: the running graph plays the noise; the microphone is opened on its own.
    case liveGraph(microphone: AudioInputDevice, channel: Int, outputSampleRate: Double)
}

/// What the take needs from the app. The engine-backed one is `EngineMovingMicEnvironment`; tests inject fakes.
@MainActor
protocol MovingMicCaptureEnvironment: AnyObject {
    /// Why a take cannot start (no microphone, permission, wireless output, a sweep running), or nil.
    var readinessReason: String? { get }
    /// Lanes a take can play on, in program-role order.
    var laneChoices: [(index: Int, name: String, isLFE: Bool)] { get }
    var outputUID: String? { get }
    var microphoneName: String? { get }
    var microphoneCalibration: RoomCorrectionMicrophoneCalibration? { get }
    func route() throws -> MovingMicRoute
    /// The level-session path stops normal playback first and returns the notice to show.
    func stopPlaybackIfRunning() throws -> String?
    func makePlayback(for route: MovingMicRoute) -> MovingMicPlayback
    /// Calls `onChange` when the selected output changes; the take stops. The returned token keeps it alive.
    func observeOutputUID(_ onChange: @escaping @MainActor (String?) -> Void) -> AnyObject
    func beginDropoutWatch()
    /// Dropouts counted since `beginDropoutWatch`.
    func dropoutCount() -> UInt64
    func endDropoutWatch()
    /// E38 S3: output device and arrangement now, stamped on the records so a correction source can be judged stale.
    var captureStamp: RoomCaptureStamp? { get }
}

extension MovingMicCaptureEnvironment {
    var captureStamp: RoomCaptureStamp? { nil }
}

// MARK: - Playbacks

/// The level-session playback (unrouted layouts).
@MainActor
final class LevelSessionMovingMicPlayback: MovingMicPlayback {
    private let request: LevelSessionRequest
    private let session: MeasurementLevelSession
    private(set) var input: MovingMicPlaybackInput?
    var onEnded: ((String) -> Void)?

    init(request: LevelSessionRequest, transport: @escaping LevelSessionTransportFactory = LevelSessionHardware.transportFactory) {
        self.request = request
        session = MeasurementLevelSession(transport: transport)
        session.onEnded = { [weak self] _ in
            self?.input = nil
            self?.onEnded?("The noise stopped by itself at the take's time limit.")
        }
    }

    func play(_ settings: SignalGeneratorSettings, lane: Int) throws {
        if session.isRunning {
            try session.update(settings, selection: .lane(lane))
            return
        }
        try session.start(request, settings: settings, selection: .lane(lane))
        guard let ring = session.ring else {
            session.stop()
            throw MeasurementLevelSessionError.deviceFailure("no meter ring")
        }
        input = MovingMicPlaybackInput(ring: ring, sampleRate: session.sampleRate)
    }

    @discardableResult
    func stop() -> Bool {
        session.stop()
        input = nil
        return !session.isRunning
    }
}

/// The running-graph playback (active-crossover layouts): one lane, the others muted, correction and user EQ bypassed.
@MainActor
final class LiveGraphMovingMicPlayback: MovingMicPlayback {
    private let engine: AudioIOEngine
    private var playing = false
    private var stateObserver: ObservationSubscription?
    let input: MovingMicPlaybackInput? = nil
    var onEnded: ((String) -> Void)?

    init(engine: AudioIOEngine) { self.engine = engine }

    func play(_ settings: SignalGeneratorSettings, lane: Int) throws {
        try engine.playMeasurementTake(settings, lane: lane)
        if !playing {
            playing = true
            // A session stop tears the transport down, which clears the take in the engine; report it once.
            stateObserver = ObservationSubscription(
                value: { [engine] in engine.measurementTakeActive },
                onChange: { [weak self] active in
                    guard let self, self.playing, !active else { return }
                    self.playing = false
                    self.stateObserver = nil
                    self.onEnded?("The noise stopped because playback stopped.")
                })
        }
    }

    @discardableResult
    func stop() -> Bool {
        playing = false
        stateObserver = nil
        return engine.endMeasurementTake()
    }
}

// MARK: - The engine-backed environment

@MainActor
final class EngineMovingMicEnvironment: MovingMicCaptureEnvironment {
    private let engine: AudioIOEngine
    private let profiles: ProductProfileController
    private let calibration: RoomCorrectionCalibrationController
    private let levelEnvironment: EngineLevelSessionEnvironment
    private let transport: LevelSessionTransportFactory
    private var watch: MeasurementTakeWatch?

    init(engine: AudioIOEngine, profiles: ProductProfileController, calibration: RoomCorrectionCalibrationController,
         transport: @escaping LevelSessionTransportFactory = LevelSessionHardware.transportFactory) {
        self.engine = engine
        self.profiles = profiles
        self.calibration = calibration
        self.transport = transport
        levelEnvironment = EngineLevelSessionEnvironment(engine: engine, profiles: profiles, microphone: calibration)
    }

    var readinessReason: String? {
        let output = engine.selectedOutputDevice
        let busy: String? = switch calibration.state {
        case .arming, .measuring, .analyzing: "running"
        default: nil
        }
        return MeasurementReadiness.evaluate(.init(
            permission: calibration.permissionStatus,
            hasInputDevice: calibration.selectedInputDevice != nil,
            inputChannelIndex: calibration.selectedInputChannelIndex,
            inputChannelCount: calibration.selectedInputDevice?.inputChannelCount,
            hasOutputDevice: output != nil,
            outputIsWireless: WirelessOutputPolicy.applies(output?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)),
            busyDescription: busy)).reason
    }

    var laneChoices: [(index: Int, name: String, isLFE: Bool)] { levelEnvironment.laneChoices }
    var outputUID: String? { engine.routeConfiguration.selectedOutputUID }
    var microphoneName: String? { calibration.selectedInputDevice?.name }
    var microphoneCalibration: RoomCorrectionMicrophoneCalibration? { calibration.microphoneCalibration }
    /// The same facts the room model stamps on a retained sweep position (`RoomModelLiveWiring`).
    var captureStamp: RoomCaptureStamp? {
        RoomCaptureStamp(
            timingTier: nil, sessionID: nil, outputDeviceUID: engine.selectedOutputDevice?.uid,
            arrangementRevision: RoomModelArrangementRevision.revision(of: profiles.selectedSystemProfile?.state.systemArrangement))
    }

    func route() throws -> MovingMicRoute {
        if try levelEnvironment.isRoutedLayout() {
            guard let microphone = calibration.selectedInputDevice else { throw MeasurementLevelSessionError.microphoneRequired }
            guard calibration.permissionStatus == .authorized else {
                throw MeasurementLevelSessionError.microphonePermissionRequired
            }
            guard engine.lifecycleState != .idle else { throw MeasurementTakeError.engineIdle }
            guard let output = engine.selectedOutputDevice else { throw MeasurementLevelSessionError.outputRequired }
            return .liveGraph(
                microphone: microphone, channel: calibration.selectedInputChannelIndex,
                outputSampleRate: engine.nChannelTransportSession?.outputFormat.sampleRate ?? output.nominalSampleRate)
        }
        return .levelSession(try levelEnvironment.makeRequest())
    }

    func stopPlaybackIfRunning() throws -> String? {
        try MeasurementPlaybackPolicy.stopPlaybackIfRunning(calibration.playbackControl)
    }

    func makePlayback(for route: MovingMicRoute) -> MovingMicPlayback {
        switch route {
        case .levelSession(let request): LevelSessionMovingMicPlayback(request: request, transport: transport)
        case .liveGraph: LiveGraphMovingMicPlayback(engine: engine)
        }
    }

    func observeOutputUID(_ onChange: @escaping @MainActor (String?) -> Void) -> AnyObject {
        ObservationSubscription(value: { [engine] in engine.routeConfiguration.selectedOutputUID }, onChange: onChange)
    }

    func beginDropoutWatch() {
        endDropoutWatch()
        watch = calibration.dropoutWatcher.begin(ioDevice: nil)
    }

    func dropoutCount() -> UInt64 { watch.map { calibration.dropoutWatcher.count($0) } ?? 0 }

    func endDropoutWatch() {
        if let watch { _ = calibration.dropoutWatcher.finish(watch) }
        watch = nil
    }
}
