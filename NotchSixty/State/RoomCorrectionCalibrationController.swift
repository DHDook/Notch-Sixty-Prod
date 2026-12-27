import Combine
import CoreAudio
import Foundation

protocol RoomCorrectionCalibrationTransporting: AnyObject {
    func start() throws
    func snapshot() -> N60RoomMeasurementBridgeSnapshot?
    func finishAndMaterialize() throws -> RoomCorrectionCalibrationCapture
    func cancel()
    /// E24 S13: the device the measurement IOProc runs on (aggregate or single device), for the dropout watch; nil when
    /// unknown. E24 S13b (G7): known once the transport is built, because the watch begins before `start()`.
    var ioDeviceID: AudioObjectID? { get }
}

extension RoomCorrectionCalibrationTransporting {
    var ioDeviceID: AudioObjectID? { nil }
}

extension RoomCorrectionCalibrationTransport: RoomCorrectionCalibrationTransporting {}

typealias RoomCorrectionCalibrationTransportFactory = (
    AudioOutputDevice,
    AudioInputDevice,
    Int,
    RoomCorrectionMeasurementPlan
) throws -> any RoomCorrectionCalibrationTransporting

typealias RoomCorrectionMeasurementAnalysisOperation = @Sendable (
    RoomCorrectionCalibrationCapture,
    RoomCorrectionMeasurementPlan,
    RoomCorrectionMicrophoneCalibration?
) async throws -> RoomCorrectionMeasurementAnalysis

enum RoomCorrectionCalibrationControllerError: Error, Equatable, LocalizedError {
    case microphonePermissionRequired(MicrophonePermissionStatus)
    case noMeasurementInputSelected
    case noPlaybackOutputSelected
    case invalidInputChannel(Int)
    case measurementAlreadyActive
    case measurementNotActive

    var errorDescription: String? {
        switch self {
        case .microphonePermissionRequired(let status):
            switch status {
            case .notDetermined:
                return "Microphone access is required before room measurement can begin."
            case .restricted:
                return "Microphone access is restricted for this account or Mac."
            case .denied:
                return "Microphone access is denied. Enable microphone access for Notch Sixty in System Settings before measuring the room."
            case .authorized:
                return "Microphone access is authorized."
            }
        case .noMeasurementInputSelected:
            return "Select a measurement microphone before starting room calibration."
        case .noPlaybackOutputSelected:
            return "Select the Playback System output device before starting room calibration."
        case .invalidInputChannel(let index):
            return "Measurement microphone channel \(index + 1) is invalid."
        case .measurementAlreadyActive:
            return "A room measurement is already active."
        case .measurementNotActive:
            return "No room measurement is active."
        }
    }
}

@MainActor
final class RoomCorrectionCalibrationController: ObservableObject {
    let engine: AudioIOEngine

    private let inputCatalog: any InputDeviceCataloging
    private let permissionClient: any MicrophonePermissionRequesting
    private let transportFactory: RoomCorrectionCalibrationTransportFactory
    /// E39 S6b: the take that carries both passes through an output group. Replaced in tests.
    var groupTransportFactory: OutputGroupStereoMeasurementTransport.InnerFactory = OutputGroupStereoMeasurementTransport.hardware
    var groupLatencySeconds: (AudioOutputDevice) -> Double? = AudioIOEngine.reportedOutputLatencySeconds
    private let analysisOperation: RoomCorrectionMeasurementAnalysisOperation
    private let sweepGenerator = RoomCorrectionSweepGenerator()
    private var stateMachine = RoomCorrectionCalibrationStateMachine()
    private var activeTransport: (any RoomCorrectionCalibrationTransporting)?
    private var analysisGeneration: UInt64 = 0
    /// E24 S13: the take being watched for dropouts, which attempt it is (0 first, 1 the retake), what a retake needs, and
    /// the dropouts of a take kept with a warning (stamped on its analysis).
    private var activeWatch: MeasurementTakeWatch?
    private var takeAttempt = 0
    /// E39 S6c (G48): ends a take whose devices went away or stopped. `measurementClock` is replaced in tests.
    private var progressWatch: MeasurementSweepWatch?
    var measurementClock: () -> Double = MeasurementProgressWatch.uptime
    /// Makes the running measurement's transport again for a retake, on the route it started with.
    private var makeTake: (() throws -> any RoomCorrectionCalibrationTransporting)?
    private var keptTakeDropouts: UInt64 = 0

    @Published private(set) var state: RoomCorrectionCalibrationState = .idle
    @Published private(set) var permissionStatus: MicrophonePermissionStatus
    @Published private(set) var inputDevices: [AudioInputDevice] = []
    @Published private(set) var selectedInputUID: String?
    @Published private(set) var selectedInputChannelIndex = 0
    @Published private(set) var microphoneCalibration: RoomCorrectionMicrophoneCalibration?
    @Published private(set) var activePlan: RoomCorrectionMeasurementPlan?
    @Published private(set) var latestCapture: RoomCorrectionCalibrationCapture?
    @Published private(set) var latestAnalysis: RoomCorrectionMeasurementAnalysis?
    @Published private(set) var lastErrorDescription: String?
    /// Set when starting a measurement stopped normal playback (E24 S2).
    @Published private(set) var playbackNotice: String?
    /// How this controller sees and stops normal playback; replaced in tests.
    var playbackControl: MeasurementPlaybackControl
    /// E24 S13: dropout watch for every measurement take of the session (this controller, the multichannel campaign, the
    /// multi-microphone, way and BRIR passes all read it here). Production reads the engine; tests replace it.
    var dropoutWatcher: MeasurementDropoutWatcher

    @Published var sweepStartFrequencyHz = 20.0
    @Published var sweepEndFrequencyHz = 20_000.0
    @Published var sweepDurationSeconds = 5.0
    @Published var sweepLevelDBFS = -18.0
    @Published var sweepLeadInSeconds = 0.5
    @Published var sweepTailSeconds = 1.0
    @Published var sweepFadeSeconds = 0.02
    /// Sweeps averaged with rejection (E24 S4, owner decision: 3).
    @Published var sweepRepeatCount = 3
    @Published var interPassSettlingSeconds = 0.25

    init(
        engine: AudioIOEngine,
        inputCatalog: any InputDeviceCataloging = CoreAudioInputDeviceCatalog(),
        permissionClient: any MicrophonePermissionRequesting = AVFoundationMicrophonePermissionClient(),
        transportFactory: @escaping RoomCorrectionCalibrationTransportFactory = { output, input, channel, plan in
            try RoomCorrectionCalibrationTransport(
                output: output,
                input: input,
                inputChannelIndex: channel,
                plan: plan
            )
        },
        analysisOperation: RoomCorrectionMeasurementAnalysisOperation? = nil
    ) {
        self.engine = engine
        self.playbackControl = .engine(engine)
        self.dropoutWatcher = .engine(engine)
        self.inputCatalog = inputCatalog
        self.permissionClient = permissionClient
        self.transportFactory = transportFactory
        // E11: deconvolution runs in the portable core.
        self.analysisOperation = analysisOperation ?? { capture, plan, calibration in
            try await Task.detached(priority: .userInitiated) {
                try RoomCorrectionMeasurementAnalyzer().analyze(
                    capture: capture,
                    plan: plan,
                    microphoneCalibration: calibration
                )
            }.value
        }
        self.permissionStatus = permissionClient.currentStatus()
    }

    var selectedInputDevice: AudioInputDevice? {
        guard let selectedInputUID else { return nil }
        return inputDevices.first { $0.uid == selectedInputUID }
    }

    var selectedOutputDevice: AudioOutputDevice? { engine.selectedOutputDevice }

    /// E12 S22 (G25): the chosen microphone that went away, until the same one returns or the user chooses another.
    /// The choice is kept (not swapped for another device), so the same microphone resumes by its UID.
    @Published private(set) var lostInput: (uid: String, name: String)?

    enum InputPresenceChange: Equatable { case lost(name: String), returned(name: String) }

    /// Looks at the live device list without changing the choice. Control plane; called about once a second by the
    /// microphone watch. Returns a change only when the chosen microphone appears or disappears.
    func checkInputPresence() -> InputPresenceChange? {
        guard permissionStatus == .authorized, let devices = try? inputCatalog.inputDevices() else { return nil }
        let previousName = inputDevices.first { $0.uid == selectedInputUID }?.name
        if devices != inputDevices { inputDevices = devices }
        if let lost = lostInput, selectedInputUID != lost.uid { lostInput = nil }
        guard let uid = selectedInputUID else { return nil }
        let present = devices.contains { $0.uid == uid }
        if !present, lostInput == nil {
            let name = previousName ?? "Your microphone"
            lostInput = (uid, name)
            return .lost(name: name)
        }
        if present, let lost = lostInput, lost.uid == uid {
            lostInput = nil
            return .returned(name: lost.name)
        }
        return nil
    }

    /// Why a measurement cannot start now, or `.ready` (E24 S2). Playback is not a blocker:
    /// `beginMeasurement` stops it and sets `playbackNotice`.
    var readiness: MeasurementReadiness {
        MeasurementReadiness.evaluate(.init(
            permission: permissionStatus,
            hasInputDevice: selectedInputDevice != nil,
            inputChannelIndex: selectedInputChannelIndex,
            inputChannelCount: selectedInputDevice?.inputChannelCount,
            hasOutputDevice: selectedOutputDevice != nil,
            outputIsWireless: WirelessOutputPolicy.applies(selectedOutputDevice?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)),
            transportActive: activeTransport != nil,
            stateAllowsStart: state == .ready || state == .reviewing,
            timelineBytes: selectedOutputDevice.map { MeasurementReadiness.timelineBytes(for: sweepSettings(sampleRate: $0.nominalSampleRate)) }))
    }

    var canBeginMeasurement: Bool { readiness.isReady }

    /// The sweep these controls describe at `sampleRate`; the one place the settings are assembled.
    func sweepSettings(sampleRate: Double, levelDBFS: Double? = nil) -> RoomCorrectionSweepSettings {
        RoomCorrectionSweepSettings(
            sampleRate: sampleRate,
            startFrequencyHz: sweepStartFrequencyHz,
            endFrequencyHz: sweepEndFrequencyHz,
            durationSeconds: sweepDurationSeconds,
            levelDBFS: levelDBFS ?? sweepLevelDBFS,
            leadInSeconds: sweepLeadInSeconds,
            tailSeconds: sweepTailSeconds,
            fadeSeconds: sweepFadeSeconds,
            repeatCount: sweepRepeatCount)
    }

    static func canClaimHardware(audioLifecycle: AudioLifecycleState) -> Bool {
        audioLifecycle == .idle
    }

    func prepareForUse() {
        permissionStatus = permissionClient.currentStatus()
        guard permissionStatus == .authorized else { return }
        do {
            try refreshInputDevices()
            lastErrorDescription = nil
        } catch {
            recordFailure(error)
        }
    }

    func requestMicrophonePermission() async {
        if state == .failed {
            stateMachine.cancelToIdle()
            publishState()
        }
        guard state == .idle else { return }

        do {
            try stateMachine.transition(to: .requestingPermission)
            publishState()
            permissionStatus = await permissionClient.requestAccess()
            guard permissionStatus == .authorized else {
                let error = RoomCorrectionCalibrationControllerError
                    .microphonePermissionRequired(permissionStatus)
                stateMachine.fail()
                publishState()
                lastErrorDescription = error.localizedDescription
                return
            }

            try stateMachine.transition(to: .enumeratingInputs)
            publishState()
            _ = try discoverInputs()
            try stateMachine.transition(to: .ready)
            publishState()
            lastErrorDescription = nil
        } catch {
            recordFailure(error)
        }
    }

    @discardableResult
    func refreshInputDevices() throws -> [AudioInputDevice] {
        permissionStatus = permissionClient.currentStatus()
        guard permissionStatus == .authorized else {
            throw RoomCorrectionCalibrationControllerError
                .microphonePermissionRequired(permissionStatus)
        }

        if state == .failed {
            stateMachine.cancelToIdle()
            publishState()
        }
        if state == .idle {
            try stateMachine.transition(to: .enumeratingInputs)
            publishState()
        }

        let devices = try discoverInputs()
        if state == .enumeratingInputs {
            try stateMachine.transition(to: .ready)
            publishState()
        }
        lastErrorDescription = nil
        return devices
    }

    func selectInput(uid: String?) {
        guard activeTransport == nil else { return }
        guard let uid else {
            if selectedInputUID != nil { microphoneCalibration = nil }
            selectedInputUID = nil
            selectedInputChannelIndex = 0
            return
        }
        guard inputDevices.contains(where: { $0.uid == uid }) else { return }
        if selectedInputUID != uid { microphoneCalibration = nil }
        selectedInputUID = uid
        selectedInputChannelIndex = 0
        lastErrorDescription = nil
    }

    func selectInputChannel(index: Int) throws {
        guard activeTransport == nil else {
            throw RoomCorrectionCalibrationControllerError.measurementAlreadyActive
        }
        guard index >= 0 else {
            throw RoomCorrectionCalibrationControllerError.invalidInputChannel(index)
        }
        if selectedInputChannelIndex != index { microphoneCalibration = nil }
        selectedInputChannelIndex = index
        lastErrorDescription = nil
    }

    @discardableResult
    func importMicrophoneCalibration(
        text: String,
        sourceName: String? = nil
    ) throws -> RoomCorrectionMicrophoneCalibration {
        let parsed = try RoomCorrectionMicrophoneCalibrationParser().parse(
            text,
            sourceName: sourceName
        )
        microphoneCalibration = parsed
        lastErrorDescription = nil
        return parsed
    }

    func setMicrophoneCalibration(_ calibration: RoomCorrectionMicrophoneCalibration?) throws {
        if let calibration {
            _ = try calibration.gainDB(at: 1.0)
        }
        microphoneCalibration = calibration
        lastErrorDescription = nil
    }

    func clearMicrophoneCalibration() {
        microphoneCalibration = nil
        lastErrorDescription = nil
    }

    /// Claims the physical output. Normal DSP playback is stopped first and `playbackNotice`
    /// says so; it is not resumed on the user's behalf (E24 S2).
    func beginMeasurement() throws {
        guard activeTransport == nil else {
            throw RoomCorrectionCalibrationControllerError.measurementAlreadyActive
        }
        permissionStatus = permissionClient.currentStatus()
        guard permissionStatus == .authorized else {
            throw RoomCorrectionCalibrationControllerError
                .microphonePermissionRequired(permissionStatus)
        }
        guard let output = engine.measurementOutputDevice else {
            throw RoomCorrectionCalibrationControllerError.noPlaybackOutputSelected
        }
        guard let input = selectedInputDevice else {
            throw RoomCorrectionCalibrationControllerError.noMeasurementInputSelected
        }
        guard selectedInputChannelIndex >= 0 else {
            throw RoomCorrectionCalibrationControllerError.invalidInputChannel(selectedInputChannelIndex)
        }

        // A group that cannot be measured is refused before playback stops.
        let route = try engine.measurementRoutePlan()
        try playbackControl.requireCrossover()  // E39 S6f (G56): also while playback is about to start again
        // E39 S8 (G143): with one device the two sweeps go straight to its first two channels.
        if route == nil, let refusal = DriverSweepRule.refusal(
            behind: (0...1).map { PhysicalOutputEndpoint(deviceUID: output.uid, channelIndex: $0) },
            routing: engine.speakerRoutingConfiguration) {
            throw refusal
        }

        do {
            if state == .idle {
                try stateMachine.transition(to: .ready)
                publishState()
            }
            guard state == .ready || state == .reviewing else {
                throw RoomCorrectionCalibrationSessionError.invalidTransition(
                    from: state,
                    to: .arming
                )
            }

            analysisGeneration &+= 1
            latestCapture = nil
            latestAnalysis = nil
            takeAttempt = 0
            keptTakeDropouts = 0
            dropoutWatcher.clearNotice()

            playbackNotice = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(playbackControl)
            try stateMachine.transition(to: .arming)
            publishState()

            let settings = sweepSettings(sampleRate: output.nominalSampleRate)
            let program = try sweepGenerator.makeProgram(settings: settings)
            let plan = try RoomCorrectionMeasurementPlan(
                program: program,
                settlingSeconds: interPassSettlingSeconds
            )
            let make = transportMaker(route, output, input, selectedInputChannelIndex, plan)
            let transport = try make()
            activePlan = plan
            activeTransport = transport
            makeTake = make
            // E24 S13b (G7): the watch begins before the IOProc starts, so start-up dropouts count.
            activeWatch = dropoutWatcher.begin(ioDevice: transport.ioDeviceID)
            try transport.start()
            progressWatch = watchSweep(route: route, output: output, inputs: [input])

            try stateMachine.transition(to: .measuring)
            publishState()
            lastErrorDescription = nil
        } catch {
            activeWatch = nil
            activeTransport?.cancel()
            activeTransport = nil
            activePlan = nil
            recordFailure(error)
            throw error
        }
    }

    func measurementSnapshot() -> N60RoomMeasurementBridgeSnapshot? {
        activeTransport?.snapshot()
    }

    var measurementProgress: Double {
        guard let snapshot = measurementSnapshot(), snapshot.totalFrameCount > 0 else { return 0 }
        return min(max(Double(snapshot.frameCursor) / Double(snapshot.totalFrameCount), 0), 1)
    }

    /// Polls the atomic realtime snapshot and materializes capture data only after
    /// the dedicated IOProc timeline is complete. Returns true exactly when this
    /// call completed the active measurement.
    /// E24 S13: a take that counted dropouts is retaken once (this call then returns false and the measurement keeps
    /// running); a retake that counted dropouts too is kept and its analysis carries the warning.
    @discardableResult
    func finishMeasurementIfComplete() throws -> Bool {
        guard state == .measuring, let transport = activeTransport else { return false }
        guard let snapshot = transport.snapshot(), snapshot.complete else {
            if let interruption = progressWatch?.interruption(cursor: UInt64(transport.snapshot()?.frameCursor ?? 0)) {
                recordFailure(interruption)
                throw interruption
            }
            return false
        }
        let dropouts = activeWatch.map { dropoutWatcher.finish($0) } ?? 0
        activeWatch = nil
        switch dropoutWatcher.decide(attempt: takeAttempt, dropouts: dropouts) {
        case .retake:
            try retake(replacing: transport)
            return false
        case .keepWithWarning(let count):
            keptTakeDropouts = count
        case .keep:
            break
        }
        _ = try finishMeasurement()
        return true
    }

    /// The microphones connected now; nil when the list cannot be read.
    func connectedInputUIDs() -> Set<String>? { (try? inputCatalog.inputDevices()).map { Set($0.map(\.uid)) } }

    /// Left and right through the output group's speakers when one is active (E39 S6b), else today's stereo transport.
    private func transportMaker(
        _ route: LiveNChannelOutputRoutePlan?, _ output: AudioOutputDevice, _ input: AudioInputDevice, _ channel: Int,
        _ plan: RoomCorrectionMeasurementPlan
    ) -> () throws -> any RoomCorrectionCalibrationTransporting {
        guard let route else { return { [transportFactory] in try transportFactory(output, input, channel, plan) } }
        let outputs = engine.outputDevices
        return { [engine, groupLatencySeconds, groupTransportFactory] in
            try OutputGroupStereoMeasurementTransport(
                routePlan: route, outputs: outputs, input: input, inputChannelIndex: channel, plan: plan,
                offset: { physical in
                    engine.measurementOffset(
                        ofPhysicalChannel: physical, routePlan: route, sampleRate: plan.program.sampleRate,
                        latencySeconds: groupLatencySeconds, forDesign: true)
                },
                factory: groupTransportFactory)
        }
    }

    /// Discards the finished take and plays the same plan again on a fresh transport.
    private func retake(replacing transport: any RoomCorrectionCalibrationTransporting) throws {
        transport.cancel()
        activeTransport = nil
        do {
            guard let makeTake else {
                throw RoomCorrectionCalibrationControllerError.measurementNotActive
            }
            let next = try makeTake()
            activeTransport = next
            takeAttempt += 1
            // E24 S13b (G7): the watch begins before the IOProc starts, so start-up dropouts count.
            activeWatch = dropoutWatcher.begin(ioDevice: next.ioDeviceID)
            try next.start()
            progressWatch?.restart()
        } catch {
            activeWatch = nil
            activeTransport?.cancel()
            activeTransport = nil
            activePlan = nil
            recordFailure(error)
            throw error
        }
    }

    /// Called after the realtime transport reports completion. The materialized
    /// samples are then owned by the offline Slice-D analyzer.
    @discardableResult
    func finishMeasurement() throws -> RoomCorrectionCalibrationCapture {
        guard state == .measuring, let transport = activeTransport else {
            throw RoomCorrectionCalibrationControllerError.measurementNotActive
        }
        // E24 S13: a direct finish still removes the take's overload listener before the transport closes its device.
        activeWatch = nil
        do {
            let capture = try transport.finishAndMaterialize()
            activeTransport = nil
            analysisGeneration &+= 1
            latestCapture = capture
            latestAnalysis = nil
            try stateMachine.transition(to: .analyzing)
            publishState()
            lastErrorDescription = nil
            return capture
        } catch {
            activeTransport?.cancel()
            activeTransport = nil
            recordFailure(error)
            throw error
        }
    }

    /// Runs the immutable measurement analyzer outside the main actor and only
    /// publishes its result if this is still the same capture generation. A
    /// cancel/reset/new measurement therefore cannot be overwritten by a stale
    /// asynchronous completion.
    @discardableResult
    func analyzeLatestCapture(
        microphoneCalibration: RoomCorrectionMicrophoneCalibration? = nil
    ) async -> Bool {
        guard state == .analyzing,
              let capture = latestCapture,
              let plan = activePlan else {
            return false
        }

        let generation = analysisGeneration
        let activeMicrophoneCalibration = microphoneCalibration ?? self.microphoneCalibration
        do {
            let aligned = capture.pendingOffsets == nil ? capture : try await Task.detached(priority: .userInitiated) {
                try capture.offsetCorrected()
            }.value
            guard generation == analysisGeneration, state == .analyzing else { return false }
            latestCapture = aligned
            var analysis = try await analysisOperation(aligned, plan, activeMicrophoneCalibration)
            guard generation == analysisGeneration, state == .analyzing else { return false }
            if let warning = capture.pendingOffsets?.warning {
                analysis.left.quality.warnings.append(warning)
                analysis.right.quality.warnings.append(warning)
            }
            if keptTakeDropouts > 0 {
                let warning = MeasurementTakePolicy.warning(dropouts: keptTakeDropouts)
                analysis.left.quality.warnings.append(warning)
                analysis.right.quality.warnings.append(warning)
            }
            latestAnalysis = analysis
            try stateMachine.transition(to: .reviewing)
            publishState()
            lastErrorDescription = nil
            return true
        } catch {
            guard generation == analysisGeneration, state == .analyzing else { return false }
            recordFailure(error)
            return false
        }
    }

    func cancelMeasurement() {
        analysisGeneration &+= 1
        activeWatch = nil
        dropoutWatcher.clearNotice()
        activeTransport?.cancel()
        activeTransport = nil
        activePlan = nil
        latestCapture = nil
        latestAnalysis = nil
        stateMachine.cancelToIdle()
        publishState()
        lastErrorDescription = nil
    }

    func resetAfterFailure() {
        analysisGeneration &+= 1
        activeWatch = nil
        dropoutWatcher.clearNotice()
        activeTransport?.cancel()
        activeTransport = nil
        activePlan = nil
        latestCapture = nil
        latestAnalysis = nil
        stateMachine.cancelToIdle()
        publishState()
        lastErrorDescription = nil
    }

    private func discoverInputs() throws -> [AudioInputDevice] {
        let devices = try inputCatalog.inputDevices()
        inputDevices = devices
        if let selectedInputUID, devices.contains(where: { $0.uid == selectedInputUID }) {
            return devices
        }
        let replacementUID = devices.first?.uid
        lostInput = nil
        if selectedInputUID != replacementUID {
            microphoneCalibration = nil
        }
        selectedInputUID = replacementUID
        selectedInputChannelIndex = 0
        return devices
    }

    private func publishState() {
        state = stateMachine.state
    }

    private func recordFailure(_ error: Error) {
        activeWatch = nil
        activeTransport?.cancel()
        activeTransport = nil
        if state != .idle && state != .failed {
            stateMachine.fail()
        }
        publishState()
        lastErrorDescription = error.localizedDescription
    }
}
