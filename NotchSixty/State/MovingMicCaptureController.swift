import Combine
import Foundation

/// E38 S2 (design note 7): runs a moving-mic take (or a left-then-right pair) from the sheet. It picks the playback
/// path, opens the microphone, posts the fade staircase the sink reports, stops the noise when the sink finishes, and
/// keeps the finished takes until the user saves or retakes. Every exit (finish, cancel, failure, auto-stop, output
/// change, the noise ending by itself) removes the noise and the microphone and saves nothing.
///
/// Control plane, main actor. The sink runs on the monitor's drain queue and reaches the controller through `hop`.
@MainActor
final class MovingMicCaptureController: ObservableObject {
    enum Mode: Equatable { case single, pair }

    enum Phase: Equatable {
        case setup
        /// Noise floor, fade-in and settling; `progress` is 0...1 through the fade.
        case preparing(progress: Double)
        case capturing
        case finishing
        /// The pair's first take is done: "Move to the same area, then Continue".
        case betweenTakes
        case result
        case failed(String)
    }

    struct Take: Equatable {
        var lane: Int
        var laneName: String
        var sampleRate: Double
        var timeline: MovingMicTimeline
        var result: MovingMicAverager.Result
    }

    static let betweenTakesPrompt = "Move to the same area, then Continue."

    let mode: Mode
    @Published private(set) var phase = Phase.setup
    @Published var lane: Int
    @Published var captureSeconds = MovingMicTimeline.defaultCaptureSeconds
    @Published var levelDB = MovingMicTimeline.defaultLevelDB
    @Published var areaLabel = ""
    @Published private(set) var live: MovingMicLiveFrame?
    @Published private(set) var splDB: Double?
    @Published private(set) var takes: [Take] = []
    /// What stopped normal playback, or another one-line notice.
    @Published private(set) var notice: String?
    /// The timeline of the take running or last run.
    @Published private(set) var timeline: MovingMicTimeline?
    /// The lane the running take plays on.
    @Published private(set) var activeLane: Int?

    private let environment: MovingMicCaptureEnvironment
    private let monitor: MovingMicMonitoring
    /// Called on the monitor's drain queue: brings the sink's events to the main actor.
    private let hop: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
    private let schedule: (Double, @escaping @MainActor @Sendable () -> Void) -> Void
    private var sink: MovingMicCaptureSink?
    private var playback: MovingMicPlayback?
    private var outputToken: AnyObject?
    private var run = 0
    private var lastDropouts: UInt64 = 0
    private var pendingOutcome: Result<MovingMicAverager.Result, MovingMicTakeFailure>?
    private var plannedLanes: [Int] = []

    init(mode: Mode, environment: MovingMicCaptureEnvironment, monitor: MovingMicMonitoring,
         hop: @escaping @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { @Sendable work in
             DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
         },
         schedule: @escaping (Double, @escaping @MainActor @Sendable () -> Void) -> Void = { seconds, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { work() } }
         }) {
        self.mode = mode
        self.environment = environment
        self.monitor = monitor
        self.hop = hop
        self.schedule = schedule
        lane = environment.laneChoices.first?.index ?? 0
    }

    /// Lanes the setup offers: every lane for a single take, none for a pair (left then right).
    var laneChoices: [(index: Int, name: String, isLFE: Bool)] { environment.laneChoices }

    /// The lanes a pair plays: the first two non-LFE lanes (left and right).
    var pairLanes: [Int] { Array(environment.laneChoices.filter { !$0.isLFE }.prefix(2).map(\.index)) }

    /// Why Start is unavailable, or nil.
    var startRefusal: String? {
        if let reason = environment.readinessReason { return reason }
        if mode == .pair, pairLanes.count < 2 { return "The output has no left and right lanes to measure as a pair." }
        if mode == .single, !environment.laneChoices.contains(where: { $0.index == lane }) {
            return "Choose a lane to measure."
        }
        return nil
    }

    var isRunning: Bool {
        switch phase {
        case .preparing, .capturing, .finishing: true
        default: false
        }
    }

    func laneName(_ index: Int) -> String {
        environment.laneChoices.first { $0.index == index }?.name ?? "Lane \(index + 1)"
    }

    // MARK: - Flow

    /// Starts the first take (Left for a pair, the chosen lane otherwise).
    func start() {
        guard !isRunning else { return }
        if let refusal = startRefusal { phase = .failed(refusal); return }
        takes = []
        notice = nil
        plannedLanes = mode == .pair ? pairLanes : [lane]
        beginTake(lane: plannedLanes[0])
    }

    /// The pair's second take, after the user moved back to the same area.
    func continuePair() {
        guard phase == .betweenTakes, takes.count < plannedLanes.count else { return }
        beginTake(lane: plannedLanes[takes.count])
    }

    /// Stops the noise and the microphone and drops every take of this run; nothing is saved.
    func cancel() {
        endRun()
        takes = []
        live = nil
        phase = .setup
    }

    /// Back to setup for a new take; the finished takes are dropped.
    func retake() { cancel() }

    // MARK: - One take

    private func beginTake(lane: Int) {
        run += 1
        let thisRun = run
        live = nil
        splDB = nil
        pendingOutcome = nil
        activeLane = lane
        do {
            let route = try environment.route()
            let rate: Double
            switch route {
            case .levelSession(let request):
                if let stopped = try environment.stopPlaybackIfRunning() { notice = stopped }
                rate = request.sampleRate
            case .liveGraph(let microphone, let channel, let outputRate):
                monitor.stop()
                monitor.start(microphone: microphone, channel: channel)
                if let error = monitor.lastError { throw MovingMicTakeFailure.failed(error) }
                guard monitor.isRunning else { throw MovingMicTakeFailure.failed("The microphone did not open.") }
                guard monitor.sampleRate == outputRate else {
                    throw MovingMicTakeFailure.failed(
                        "The microphone runs at \(Self.rateText(monitor.sampleRate)) and the output at \(Self.rateText(outputRate)). Set both to the same rate, then measure.")
                }
                rate = outputRate
            }
            let timeline = MovingMicTimeline(sampleRate: rate, captureSeconds: captureSeconds, levelDB: levelDB)
            self.timeline = timeline
            let sink = try MovingMicCaptureSink(timeline: timeline, calibration: environment.microphoneCalibration) {
                @Sendable [weak self, hop] event in  // runs on the monitor's drain queue
                hop { [weak self] in self?.handle(event, run: thisRun) }
            }
            self.sink = sink
            let playback = environment.makePlayback(for: route)
            self.playback = playback
            playback.onEnded = { [weak self] why in
                guard let self, self.run == thisRun, self.isRunning else { return }
                self.fail(.stopped(why))
            }
            environment.beginDropoutWatch()
            lastDropouts = 0
            phase = .preparing(progress: 0)
            if case .levelSession = route {
                monitor.stop()
                try playback.play(timeline.settings(levelDB: MovingMicTimeline.silentDB), lane: lane)
                guard let input = playback.input else { throw MovingMicTakeFailure.failed("The microphone did not open.") }
                guard input.sampleRate == rate else {
                    throw MovingMicTakeFailure.failed("The device rate changed while the take started. Try again.")
                }
                monitor.attach(ring: input.ring, sampleRate: input.sampleRate)
                guard monitor.isRunning else {
                    throw MovingMicTakeFailure.failed(monitor.lastError ?? "The microphone did not open.")
                }
                monitor.setBlockSink(sink)
            } else {
                monitor.setBlockSink(sink)
                try playback.play(timeline.settings(levelDB: MovingMicTimeline.silentDB), lane: lane)
            }
            let startedOn = environment.outputUID
            outputToken = environment.observeOutputUID { [weak self] uid in
                guard let self, self.run == thisRun, self.isRunning, uid != startedOn else { return }
                self.fail(.stopped("The take stopped because the output device changed."))
            }
            // The controller's own watchdog, just after the generator's auto-stop: a stalled microphone cannot hang.
            schedule(timeline.autoStopSeconds + 1) { [weak self] in
                guard let self, self.run == thisRun, self.isRunning else { return }
                self.fail(.stopped("The take did not finish in time, so it stopped. Check the microphone, then retake."))
            }
        } catch {
            fail(error as? MovingMicTakeFailure ?? .failed(Self.message(error)))
        }
    }

    private func handle(_ event: MovingMicCaptureSink.Event, run thisRun: Int) {
        guard thisRun == run, let timeline, isRunning || phase == .finishing else { return }
        switch event {
        case .fadeStep(let step):
            phase = .preparing(progress: Double(step) / Double(MovingMicTimeline.fadeSteps))
            post(timeline.fadeLevel(step: step))
        case .captureStarted:
            phase = .capturing
        case .frame(let frame):
            live = frame
            splDB = monitor.reading?.slowDB
            // G8 (E38 S3, recorded lag): the device dropout count is read here, on the main actor, when a frame's event
            // arrives, so a dropout that hit frame k is charged to frame k + 1 (the frame the next block lands in):
            // frame k may be kept and k + 1 is rejected. `testADeviceDropoutIsChargedToTheNextFrame` holds the lag. A
            // device dropout is a gap of at most one device buffer in one of the take's 15 to 60 s of periods, and the
            // power average dilutes it; ring overruns, which lose samples in this app, are charged on the drain queue to
            // the right frame.
            let dropouts = environment.dropoutCount()
            if dropouts > lastDropouts {
                lastDropouts = dropouts
                sink?.markDropout()
            }
        case .captureDone(let outcome):
            pendingOutcome = outcome
            phase = .finishing
        case .fadeOutStep(let step):
            post(timeline.fadeOutLevel(step: step))
        case .finished:
            let outcome = pendingOutcome
            let lane = activeLane ?? 0
            endRun()
            switch outcome {
            case .success(let result)?:
                takes.append(Take(lane: lane, laneName: laneName(lane), sampleRate: timeline.sampleRate,
                                  timeline: timeline, result: result))
                phase = takes.count < plannedLanes.count ? .betweenTakes : .result
            case .failure(let failure)?:
                takes = []
                phase = .failed(failure.errorDescription ?? "The take failed.")
            case nil:
                takes = []
                phase = .failed("The take ended without a result.")
            }
        }
    }

    private func post(_ levelDB: Double) {
        guard let playback, let timeline, let activeLane else { return }
        do { try playback.play(timeline.settings(levelDB: levelDB), lane: activeLane) } catch {
            fail(.failed(Self.message(error)))
        }
    }

    private func fail(_ failure: MovingMicTakeFailure) {
        endRun()
        takes = []
        phase = .failed(failure.errorDescription ?? "The take failed.")
    }

    /// Removes the noise, the sink and the microphone. Safe to call more than once.
    private func endRun() {
        run += 1
        sink?.cancel()
        monitor.setBlockSink(nil)
        monitor.stop()
        if let playback, !playback.stop() {
            notice = "The engine kept the measurement noise. Stop playback in the main window."
        }
        playback = nil
        sink = nil
        outputToken = nil
        activeLane = nil
        pendingOutcome = nil
        environment.endDropoutWatch()
    }

    // MARK: - Save

    /// The records the finished takes save as: magnitude only, no impulse response, no phase; a pair shares one id.
    func records(createdAt: Date = Date()) -> [MeasurementRecord] {
        let pairID: UUID? = takes.count > 1 ? UUID() : nil
        let dateText = createdAt.formatted(date: .abbreviated, time: .shortened)
        let stamp = environment.captureStamp
        return takes.map { take in
            let status = take.result.status
            var record = MeasurementRecord(
                name: "Moving-mic average · \(take.laneName) · \(dateText)", group: "Moving mic", tags: ["moving-mic"],
                createdAt: createdAt, sampleRate: take.sampleRate)
            record.channel = take.laneName
            record.notes = areaLabel
            record.microphone = environment.microphoneName
            record.calibrationName = environment.microphoneCalibration?.sourceName
            record.timingTier = "none"
            record.method = .movingMicrophone
            record.responseKind = .magnitudeOnly
            record.response = RoomCorrectionFrequencyResponse(
                frequenciesHz: take.result.frequenciesHz, magnitudeDB: take.result.magnitudeDB, phaseRadians: nil)
            record.quality.estimatedSNRDB = take.result.snrDB.max()
            let params = take.timeline.averagerParams()
            record.movingMic = MovingMicCaptureSummary(
                periodFrames: take.timeline.periodFrames, acceptedFrames: status.acceptedFrames,
                rejectedFrames: status.rejectedFrames,
                durationSeconds: Double(status.acceptedFrames * take.timeline.periodFrames) / take.sampleRate,
                levelDBFS: params.level_dbfs, bandLowHz: params.low_hz, bandHighHz: params.high_hz,
                usableLowHz: status.usableLowHz, usableHighHz: status.usableHighHz, frameSpreadDB: status.frameSpreadDB,
                areaLabel: areaLabel, pairID: pairID, captureStamp: stamp)
            return record
        }
    }

    /// Saves the finished takes to `library` and returns them. Nothing is written when a record is refused.
    @discardableResult
    func save(to library: MeasurementLibrary, createdAt: Date = Date()) throws -> [MeasurementRecord] {
        guard phase == .result, !takes.isEmpty else { return [] }
        var saved: [MeasurementRecord] = []
        do {
            for record in records(createdAt: createdAt) { saved.append(try library.save(record, impulseResponse: nil)) }
        } catch {
            for record in saved { try? library.delete(id: record.id) }
            throw error
        }
        notice = saved.count > 1 ? "Saved the pair to the library." : "Saved to the library."
        return saved
    }

    private static func rateText(_ rate: Double) -> String {
        rate.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(rate / 1000)) kHz" : String(format: "%.1f kHz", rate / 1000)
    }

    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}
