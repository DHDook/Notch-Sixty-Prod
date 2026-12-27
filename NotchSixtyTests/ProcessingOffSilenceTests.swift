import AppKit
import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 I6: "Silence the Mac when processing is off", as fixed after the owner's bench of 7 Dec 2026. Processing off
/// keeps the session running and silent (no second tap); Start resumes it. Driven through the production engine
/// (`switchProcessingOff`, `start`, the hold), the coordinator and `ProductController`, on a hardware-free stereo
/// session whose bridge IO procs are called by hand, at the eight standard rates. What these cannot show is what a
/// real DAC plays; that is the bench list in `docs/epics/E38.md`.
@MainActor
final class ProcessingOffSilenceTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    final class FakeMonitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
        /// -1: free. A live foreign pid (the test runner's parent) holds the device exclusively.
        var hogOwner: pid_t? = -1
        func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? { hogOwner }
    }

    private var defaults: UserDefaults!
    private var suiteName = testSuiteName("")

    override func setUp() async throws {
        suiteName = testSuiteName("ProcessingOffSilenceTests.\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        ProductProcessEnvironment.preferences.removeObject(forKey: FeatureFlags.key(for: .silenceWhenOff))
    }

    // MARK: Fixture

    private static func device(uid: String = "dac", rate: Double = 48_000) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: uid == "dac" ? 41 : 43, uid: uid, name: "DAC \(uid)", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 2)
    }

    private func makeEngine(rate: Double = 48_000, monitor: FakeMonitor = FakeMonitor()) throws -> AudioIOEngine {
        let engine = AudioIOEngine(
            deviceCatalog: Catalog([Self.device(rate: rate), Self.device(uid: "dac2", rate: rate)]), eventMonitor: monitor)
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        return engine
    }

    private func makeSilence(_ engine: AudioIOEngine, flag: Bool = true) -> ProcessingOffSilenceCoordinator {
        let coordinator = ProcessingOffSilenceCoordinator(flagEnabled: flag, defaults: defaults)
        coordinator.attach(to: engine)
        return coordinator
    }

    /// A hardware-free stereo session with a unity graph, its bridge ready to be driven by hand.
    private func makeSession(rate: Double, uid: String = "dac") throws -> CoreAudioTransportSession {
        let session = try CoreAudioTransportSession(testingSelectedOutput: Self.device(uid: uid, rate: rate), sampleRate: rate)
        XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)), "graph at \(rate)")
        let bridge = try XCTUnwrap(session.bridgeForTesting)
        N60RealtimeAudioBridgeSetOutputGain(bridge, 1)
        N60RealtimeAudioBridgeConfigureOutputGate(bridge, 0, 0)
        return session
    }

    /// Runs `blocks` capture and output callbacks of a 0.4 1 kHz tone through the session's bridge; returns the largest
    /// absolute left output sample of the last `measure` blocks.
    private func render(_ session: CoreAudioTransportSession, rate: Double, blocks: Int, measure: Int = 4) throws -> Float {
        let bridge = try XCTUnwrap(session.bridgeForTesting)
        let frames = 256
        var input = [Float](repeating: 0, count: frames * 2)
        var output = [Float](repeating: 0, count: frames * 2)
        var peak: Float = 0
        for block in 0..<blocks {
            for i in 0..<frames {
                let v = Float(0.4 * sin(2.0 * .pi * 1_000.0 * Double(position + i) / rate))
                input[i * 2] = v
                input[i * 2 + 1] = v
            }
            position += frames
            input.withUnsafeMutableBytes { inBytes in
                output.withUnsafeMutableBytes { outBytes in
                    var inList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(inBytes.count), mData: inBytes.baseAddress))
                    var outList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
                    var stamp = AudioTimeStamp()
                    _ = N60CaptureIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
                    _ = N60OutputIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
                }
            }
            if block >= blocks - measure { peak = max(peak, output.map(abs).max() ?? 0) }
        }
        return peak
    }

    private var position = 0

    /// Blocks enough for the graph's attach ramp to settle at `rate` (about 0.2 s).
    private static func settle(_ rate: Double) -> Int { Int(rate * 0.2 / 256) + 8 }

    /// The normal start path's lifecycle (`start(resetProcessingSessionCounters:)`), without Core Audio.
    private func runStartStates(_ engine: AudioIOEngine, through last: AudioLifecycleState = .running,
                                each: (AudioLifecycleState) -> Void = { _ in }) throws {
        for state in [AudioLifecycleState.requestingPermission, .creatingTap, .creatingAggregate, .openingOutput,
                      .starting, .running] {
            try engine.setLifecycle(state)
            each(state)
            if state == last { return }
        }
    }

    // MARK: Processing off keeps the session running, silent; Start resumes it

    func testProcessingOffKeepsTheSessionAndRendersSilenceThenStartResumesItAtEveryRate() throws {
        for rate in Self.rates {
            position = 0
            let engine = try makeEngine(rate: rate)
            let silence = makeSilence(engine)
            let session = try makeSession(rate: rate)
            try engine.installTestingStereoSession(session)
            XCTAssertEqual(engine.lifecycleState, .running)
            XCTAssertEqual(try render(session, rate: rate, blocks: Self.settle(rate)), 0.4, accuracy: 0.02, "on at \(rate)")

            engine.switchProcessingOff()
            XCTAssertEqual(engine.lifecycleState, .idle, "processing reads off at \(rate)")
            XCTAssertTrue(engine.transportSession === session, "the session (and its muting tap) stays at \(rate)")
            XCTAssertTrue(silence.isSilencing)
            XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
            XCTAssertEqual(try render(session, rate: rate, blocks: 8), 0, "off renders silence at \(rate)")

            try engine.start()
            XCTAssertEqual(engine.lifecycleState, .running, "resumed at \(rate)")
            XCTAssertTrue(engine.transportSession === session, "no rebuild at \(rate)")
            XCTAssertFalse(silence.isSilencing)
            XCTAssertEqual(silence.status, .inactive)
            XCTAssertEqual(try render(session, rate: rate, blocks: 8), 0.4, accuracy: 0.02, "on again, first time, at \(rate)")
            engine.stop()
        }
    }

    func testARepeatedOffIsHarmlessAndAFailureAlwaysShows() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        let session = try makeSession(rate: 48_000)
        try engine.installTestingStereoSession(session)
        engine.switchProcessingOff()
        engine.switchProcessingOff()
        XCTAssertTrue(engine.transportSession === session)
        XCTAssertTrue(silence.isSilencing)
        try engine.setLifecycle(.failed)
        XCTAssertEqual(engine.lifecycleState, .failed, "a failure is never hidden by the hold")
        XCTAssertFalse(engine.transport.processingOffHold)
        engine.stop()
    }

    // MARK: Flag off, switch off, permission not known: Stop tears down exactly as before

    func testFlagOffStopTearsTheSessionDownAsBefore() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine, flag: false)
        XCTAssertNil(engine.transport.lifecycleObserver)
        XCTAssertNil(engine.transport.processingOffRestart)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertNil(engine.transportSession)
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertFalse(engine.transport.processingOffHold)
        silence.setSettingOn(true)
        silence.startSilentIfOff()
        XCTAssertEqual(silence.status, .inactive)
        XCTAssertNil(ProcessingOffPresentation.headline(silence.status))
        XCTAssertTrue(ProcessingOffPresentation.volumeControlsLive(flagEnabled: false, lifecycle: .idle))
    }

    func testTheSwitchOffStopsAsBeforeAndTurningItOffWhileHeldEndsTheSession() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        silence.setSettingOn(false)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertNil(engine.transportSession, "switch off: Stop tears down")
        XCTAssertEqual(silence.status, .passThrough)

        silence.setSettingOn(true)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertTrue(silence.isSilencing)
        silence.setSettingOn(false)
        XCTAssertNil(engine.transportSession, "macOS plays other apps directly again")
        XCTAssertFalse(engine.transport.processingOffHold)
        XCTAssertEqual(silence.status, .passThrough)
    }

    func testBeforeProcessingHasEverRunNoSilentSessionStarts() {
        defaults.set(false, forKey: PreferenceKeys.Application.systemAudioHasRun)
        let engine = AudioIOEngine(deviceCatalog: Catalog([Self.device()]), eventMonitor: FakeMonitor())
        _ = try? engine.refreshOutputDevices()
        try? engine.selectOutput(uid: "dac")
        let silence = makeSilence(engine)
        var starts = 0
        silence.startSilent = { starts += 1 }
        silence.startSilentIfOff()
        XCTAssertEqual(starts, 0, "it would ask for permission before the user pressed Start")
        XCTAssertFalse(silence.holdAllowed)
        XCTAssertEqual(silence.status, .notYetRun)
    }

    // MARK: Launch while off, refusals

    func testOffAtLaunchStartsTheSessionSilentAndTheFirstStartIsHeard() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        let session = try makeSession(rate: 48_000)
        var starts = 0
        // What `ProductController.startProcessing(silentWhileOff:)` ends in, minus Core Audio.
        silence.startSilent = { [unowned engine] in
            starts += 1
            engine.transport.setProcessingOffHold(true)
            try engine.installTestingStereoSession(session)
        }
        silence.startSilentIfOff()
        XCTAssertEqual(silence.status, .starting(outputName: "DAC dac"))
        silence.startSilentIfOff()
        await silence.silentStartTask?.value
        XCTAssertEqual(starts, 1, "one silent start")
        XCTAssertEqual(engine.lifecycleState, .idle, "processing still reads off")
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        XCTAssertEqual(try render(session, rate: 48_000, blocks: Self.settle(48_000)), 0, "silent from the first block")
        silence.startSilentIfOff()
        XCTAssertNil(silence.silentStartTask, "already running: nothing to start")

        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .running)
        XCTAssertEqual(try render(session, rate: 48_000, blocks: 8), 0.4, accuracy: 0.02)
        engine.stop()
    }

    func testARefusedSilentStartOnlyReportsAndLeavesTheEngineIdle() async throws {
        struct Refused: LocalizedError { var errorDescription: String? { "the output is busy." } }
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        silence.startSilent = { throw Refused() }
        silence.startSilentIfOff()
        await silence.silentStartTask?.value
        XCTAssertEqual(silence.status, .unavailable("the output is busy."))
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertEqual(ProcessingOffPresentation.headline(silence.status), "Processing off: audio plays unprocessed")
    }

    func testASilentStartIsRefusedByTheEngineWhenTheHoldIsNotAllowed() throws {
        let engine = try makeEngine()
        _ = makeSilence(engine)
        engine.transport.processingOffHoldAllowed = false
        try engine.startSilentWhileOff()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertFalse(engine.transport.processingOffHold)
    }

    // MARK: Output change while off, measurement

    func testAnOutputChangeWhileOffRebuildsAndStartsSilentAgain() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        let first = try makeSession(rate: 48_000)
        let second = try makeSession(rate: 48_000, uid: "dac2")
        var starts = 0
        silence.startSilent = { [unowned engine] in
            starts += 1
            try engine.installTestingStereoSession(second)  // the hold is still set: it starts silent
        }
        try engine.installTestingStereoSession(first)
        engine.switchProcessingOff()
        var published: [AudioLifecycleState] = []
        let previous = engine.transport.lifecycleObserver
        engine.transport.lifecycleObserver = { [unowned engine] state in
            previous?(state)
            published.append(engine.lifecycleState)
        }

        try engine.selectOutput(uid: "dac2")
        XCTAssertNil(engine.transportSession, "the old session is torn down")
        XCTAssertTrue(engine.transport.processingOffHold, "processing stays off")
        await silence.silentStartTask?.value
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(engine.transportSession === second)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac2"))
        XCTAssertTrue(published.allSatisfy { $0 == .idle }, "processing never reads on: \(published)")
        XCTAssertEqual(try render(second, rate: 48_000, blocks: Self.settle(48_000)), 0)
        engine.stop()
    }

    func testAMeasurementEndsTheSilentSessionAndTheStatusSaysSo() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertTrue(engine.transportActive)
        engine.endProcessingOffHold()
        XCTAssertFalse(engine.transportActive, "the measurement gets the device")
        XCTAssertNil(engine.transportSession)
        guard case .unavailable = silence.status else { return XCTFail("\(silence.status)") }
    }

    func testARoomCorrectionTrialEndsBackInTheSilentSession() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        let session = try makeSession(rate: 48_000)
        try engine.installTestingStereoSession(session)
        engine.switchProcessingOff()
        let trial = EngineTrialPlaybackControl(engine: engine)
        XCTAssertTrue(trial.isIdle, "processing reads off, so the trial may start it")
        try trial.start()
        XCTAssertEqual(engine.lifecycleState, .running)
        trial.stop()
        XCTAssertTrue(engine.transportSession === session, "back to processing off, still silent")
        XCTAssertTrue(silence.isSilencing)
        engine.stop()
    }

    func testAnInputSwitchWhileOffNeverTurnsProcessingOnEvenAfterARefusal() throws {
        let engine = try makeEngine()
        _ = makeSilence(engine)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertTrue(engine.isRunningForInputSwitch, "the silent session restarts on the new input")
        engine.stopForInputSwitch()
        XCTAssertNil(engine.transportSession)
        // A refused silent restart clears the hold; the retry must still not start audibly. With the hold no longer
        // allowed, the silent start refuses before Core Audio, and the engine stays idle (a plain start would not).
        engine.transport.setProcessingOffHold(false)
        engine.transport.processingOffHoldAllowed = false
        try engine.startForInputSwitch()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertNil(engine.transportSession)
    }

    // MARK: Quit while off

    func testQuitWhileOffTearsTheSessionDownSoMacAudioPlaysAgain() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        silence.shutdownForTermination()
        engine.shutdownForTermination()
        XCTAssertNil(engine.transportSession, "the session's muting tap is gone")
        XCTAssertFalse(engine.transport.processingOffHold)
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertEqual(silence.status, .inactive)
        silence.requestSilentStart()
        XCTAssertNil(silence.silentStartTask, "nothing restarts while quitting")
    }

    func testQuitWhileOffThroughTheProductController() throws {
        try requireGraduated(.silenceWhenOff)
        FeatureFlags().setEnabled(true, for: .silenceWhenOff)
        let engine = try makeEngine()
        let product = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        let silence = try XCTUnwrap(product.processingOffSilence)
        XCTAssertNotNil(silence.startSilent, "production wiring starts silent through the product")
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        product.shutdownForTermination()
        XCTAssertNil(engine.transportSession)
        XCTAssertEqual(engine.lifecycleState, .idle)
    }

    func testTheStoredSettingIsReadBackAndRestoreDefaultsTurnsItOn() {
        defaults.set(false, forKey: PreferenceKeys.Application.silenceWhenProcessingOff)
        XCTAssertFalse(ProcessingOffSilenceCoordinator.storedSetting(defaults))
        XCTAssertTrue(SettingsPreferenceKeys.keys.contains(PreferenceKeys.Application.silenceWhenProcessingOff))
        for key in SettingsPreferenceKeys.keys { defaults.removeObject(forKey: key) }
        XCTAssertTrue(ProcessingOffSilenceCoordinator.storedSetting(defaults), "first-launch value is on")
    }

    // MARK: Volume controls

    func testVolumeMenuCommandsAreDisabledWhileProcessingIsOff() throws {
        let engine = try makeEngine()
        var flag = true
        let actions = PlaybackMenuActions(
            engine: engine, startProcessing: {},
            volumeControlsLive: {
                ProcessingOffPresentation.volumeControlsLive(flagEnabled: flag, lifecycle: engine.lifecycleState)
            })
        for command in [PlaybackMenuCommand.volumeUp, .volumeDown, .toggleMute] {
            XCTAssertFalse(actions.isEnabled(command), "\(command) while off")
        }
        try runStartStates(engine)
        for command in [PlaybackMenuCommand.volumeUp, .volumeDown, .toggleMute] {
            XCTAssertTrue(actions.isEnabled(command), "\(command) while running")
        }
        engine.stop()
        flag = false
        XCTAssertTrue(actions.isEnabled(.volumeUp), "flag off: as today")
    }

    func testDashboardShowsTheProcessingOffLine() {
        var inputs = DashboardInputs()
        inputs.processingOff = ProcessingOffPresentation.headline(.silenced(outputName: "DAC"))
        XCTAssertEqual(DashboardModel.make(inputs).nowPlaying.processingOff, "Processing off: output silenced")
        inputs.processingOff = ProcessingOffPresentation.headline(.starting(outputName: "DAC"))
        XCTAssertEqual(DashboardModel.make(inputs).nowPlaying.processingOff, "Processing off: silencing the output")
        inputs.processingOff = nil
        XCTAssertNil(DashboardModel.make(inputs).nowPlaying.processingOff)
    }

    // MARK: Exclusive (hog) hold: never silence an output another app owns

    func testAnOutputHeldExclusivelyIsNeverReportedSilenced() throws {
        let monitor = FakeMonitor()
        let engine = try makeEngine(monitor: monitor)
        let silence = makeSilence(engine)
        monitor.hogOwner = getppid()
        try engine.setLifecycle(.outputHeldByAnotherApp)
        guard case .heldByAnotherApp = silence.status else { return XCTFail("\(silence.status)") }
        try engine.setLifecycle(.stopping)
        try engine.setLifecycle(.idle)
        guard case .heldByAnotherApp = silence.status else { return XCTFail("\(silence.status)") }
        monitor.hogOwner = -1
        silence.lifecycleDidChange(.idle)
        XCTAssertNotEqual(silence.status, .heldByAnotherApp("Another app"))
    }

    // MARK: The device the session taps

    func testTheTargetIsTheFoldOrSpatialSourceWhenOneIsConfigured() {
        let dac = Self.device(uid: "dac")
        let source = AudioOutputDevice(
            deviceID: 42, uid: "src", name: "Surround Source", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 8)
        let devices = [dac, source]
        XCTAssertEqual(ProcessingOffSilenceTarget.resolve(
            selected: dac, foldSourceUID: nil, spatialSourceUID: nil, devices: devices), .init(uid: "dac", name: "DAC dac"))
        XCTAssertEqual(ProcessingOffSilenceTarget.resolve(
            selected: dac, foldSourceUID: "src", spatialSourceUID: nil, devices: devices),
            .init(uid: "src", name: "Surround Source"), "other apps play to the fold source")
        XCTAssertEqual(ProcessingOffSilenceTarget.resolve(
            selected: dac, foldSourceUID: nil, spatialSourceUID: "src", devices: devices),
            .init(uid: "src", name: "Surround Source"), "Virtual Speakers program source")
        XCTAssertNil(ProcessingOffSilenceTarget.resolve(
            selected: nil, foldSourceUID: "src", spatialSourceUID: nil, devices: devices))
    }

    func testTheEngineTargetWithNoSourceIsTheSelectedOutput() throws {
        let engine = try makeEngine()
        XCTAssertEqual(engine.processingOffSilenceTarget, .init(uid: "dac", name: "DAC dac"))
    }

    // MARK: One policy for every input path (owner, 6 Dec 2026)

    final class FakeInputPath: ProcessingOffHonouring {
        var actions: [ProcessingOffOutputAction] = []
        func applyProcessingOff(_ action: ProcessingOffOutputAction) { actions.append(action) }
    }

    func testThePolicyIsTheSameForEveryPathAndNeverForwardsAtFullLevel() {
        for state in [AudioLifecycleState.idle, .failed, .stopping] {
            XCTAssertEqual(ProcessingOffPolicy.decide(
                flagEnabled: true, lifecycle: state, settingOn: true, appVolumeGain: 0.25), .silence)
            XCTAssertEqual(ProcessingOffPolicy.decide(
                flagEnabled: true, lifecycle: state, settingOn: false, appVolumeGain: 0.25), .forward(gain: 0.25))
        }
        XCTAssertEqual(ProcessingOffPolicy.decide(
            flagEnabled: true, lifecycle: .idle, settingOn: false, appVolumeGain: 4), .forward(gain: 1), "clamped")
        XCTAssertEqual(ProcessingOffPolicy.decide(
            flagEnabled: true, lifecycle: .running, settingOn: true, appVolumeGain: 1), .asBefore)
        XCTAssertNil(ProcessingOffPolicy.decide(
            flagEnabled: true, lifecycle: .creatingTap, settingOn: true, appVolumeGain: 1), "keep through start")
        XCTAssertEqual(ProcessingOffPolicy.decide(
            flagEnabled: false, lifecycle: .idle, settingOn: true, appVolumeGain: 1), .asBefore)
    }

    func testADriverStyleInputPathFollowsTheSameDecisionAtTheAppVolume() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        var gain = 0.5
        silence.appVolumeGain = { gain }
        let driver = FakeInputPath()
        silence.addPath(driver)
        XCTAssertEqual(driver.actions, [.silence], "the same decision as the tap path, at once")

        silence.setSettingOn(false)
        XCTAssertEqual(driver.actions.last, .forward(gain: 0.5), "unprocessed at the app's volume, not full level")
        gain = 0
        silence.lifecycleDidChange(.idle)
        XCTAssertEqual(driver.actions.last, .forward(gain: 0), "muted app volume forwards silence")

        try runStartStates(engine)
        XCTAssertEqual(driver.actions.last, .asBefore)
        engine.stop()
        XCTAssertEqual(driver.actions.last, .forward(gain: 0))
        silence.shutdownForTermination()
        XCTAssertEqual(driver.actions.last, .asBefore)
    }

    // MARK: Menu bar icon (owner, 6 Dec 2026)

    func testTheMenuBarIconShowsProcessingOffFromThePolicyOnEveryPath() throws {
        XCTAssertEqual(MenuBarProcessingIcon.state(for: nil), .normal, "flag off: no coordinator")
        XCTAssertEqual(MenuBarProcessingIcon.state(for: .asBefore), .normal)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: .silence), .processingOff)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: .forward(gain: 0.5)), .processingOff, "switch off: still off")
        XCTAssertEqual(MenuBarProcessingIcon.offAccessibilityLabel, "Processing off")
        XCTAssertNotEqual(MenuBarProcessingIcon.offSymbol, "speaker.slash.fill", "not the mute glyph")

        let engine = try makeEngine()
        let silence = makeSilence(engine)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .processingOff)
        try runStartStates(engine, through: .starting)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .processingOff, "until running")
        try engine.setLifecycle(.running)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .normal, "back to normal when on")
        silence.setSettingOn(false)
        engine.stop()
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .processingOff)
        let flagOff = makeSilence(try makeEngine(), flag: false)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: flagOff.action), .normal)
    }
    // MARK: Ship slice (S9): volume lock, retry, exclusive-owner watch, re-silence, live treatment

    /// G11: Local API, global hotkeys and Shortcuts all end in `ControlService`; its host reads the production lock.
    func testVolumeCommandsOfTheControlServiceAreRefusedWhileProcessingIsOff() async throws {
        try requireGraduated(.silenceWhenOff)
        FeatureFlags().setEnabled(true, for: .silenceWhenOff)
        let engine = try makeEngine()
        let product = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        let service = ControlService(host: ProductControlHost(product: product), isEnabled: { true })
        XCTAssertFalse(product.volumeControlsLive)
        let before = engine.masterVolumeConfiguration
        for command in [ControlCommand.setVolume(0.3), .stepVolume(0.1), .setMuted(true), .toggleMute] {
            let result = await service.perform(command)
            XCTAssertEqual(result, .refused(ControlRefusal.volumeLocked), "\(command) while off")
        }
        XCTAssertEqual(engine.masterVolumeConfiguration, before, "nothing moved")

        try runStartStates(engine)
        XCTAssertTrue(product.volumeControlsLive)
        let result = await service.perform(.setVolume(0.3))
        XCTAssertEqual(result, .done)
        engine.stop()
    }

    func testTheVolumeLockIsOffWithTheFlagOff() async throws {
        FeatureFlags().setEnabled(false, for: .silenceWhenOff)
        let engine = try makeEngine()
        let product = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        XCTAssertTrue(product.volumeControlsLive)
        let service = ControlService(host: ProductControlHost(product: product), isEnabled: { true })
        let result = await service.perform(.setVolume(0.3))
        XCTAssertEqual(result, .done, "as before I6")
    }

    /// G15: the refusal that left pass-through is tried again when the device list changes.
    func testARefusedSilentStartIsTriedAgainOnTheNextDeviceListChange() async throws {
        struct Refused: LocalizedError { var errorDescription: String? { "the output is busy." } }
        let catalog = Catalog([Self.device()])
        let engine = AudioIOEngine(deviceCatalog: catalog, eventMonitor: FakeMonitor())
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        let silence = makeSilence(engine)
        let session = try makeSession(rate: 48_000)
        var attempts = 0
        silence.startSilent = { [unowned engine] in
            attempts += 1
            if attempts == 1 { throw Refused() }
            engine.transport.setProcessingOffHold(true)
            try engine.installTestingStereoSession(session)
        }
        silence.startSilentIfOff()
        await silence.silentStartTask?.value
        XCTAssertEqual(silence.status, .unavailable("the output is busy."))

        catalog.devices = [Self.device(), Self.device(uid: "dac2")]
        _ = try engine.refreshOutputDevices()
        try await Self.until { attempts == 2 }
        await silence.silentStartTask?.value
        XCTAssertEqual(attempts, 2, "retried on the device-list change")
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        engine.stop()
    }

    /// G18: the exclusive owner is re-read while silent, so the status never goes stale.
    func testTheExclusiveOwnerIsWatchedWhileTheSilentSessionRuns() async throws {
        let monitor = FakeMonitor()
        let engine = try makeEngine(monitor: monitor)
        let silence = ProcessingOffSilenceCoordinator(flagEnabled: true, defaults: defaults)
        silence.holderPollInterval = .milliseconds(20)
        silence.attach(to: engine)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))

        monitor.hogOwner = getppid()
        try await Self.until { if case .heldByAnotherApp = silence.status { return true } else { return false } }
        monitor.hogOwner = -1
        try await Self.until { silence.status == .silenced(outputName: "DAC dac") }
        engine.stop()
    }

    private static func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "condition not reached")
    }

    /// G32: a task takes the device, its own session runs and ends, and the output is silenced again.
    func testTheOutputIsSilencedAgainAfterATaskThatTookTheDeviceEnds() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        silence.takeSettle = .milliseconds(30)
        let second = try makeSession(rate: 48_000)
        var starts = 0
        silence.startSilent = { [unowned engine] in
            starts += 1
            engine.transport.setProcessingOffHold(true)
            try engine.installTestingStereoSession(second)
        }
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()

        engine.takeDeviceFromProcessingOffHold()
        XCTAssertFalse(engine.transportActive, "the task gets the device")
        XCTAssertNil(silence.silentStartTask, "not silenced again while the task is about to start")
        XCTAssertEqual(starts, 0)

        try runStartStates(engine)  // the task's own session
        XCTAssertEqual(engine.lifecycleState, .running)
        engine.stop()  // the task ends
        XCTAssertEqual(starts, 0, "a stop between two sessions of one task does not silence at once")
        try await Self.until { silence.silentStartTask != nil || starts == 1 }
        await silence.silentStartTask?.value
        XCTAssertEqual(starts, 1, "silenced again once the task ended")
        XCTAssertTrue(engine.transportSession === second)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        engine.stop()
    }

    /// G32 race: a take that arrives while a silent start is paused after its checks (the rack awaits) must win. The
    /// resumed start installs nothing, and the task's own session runs undisturbed.
    func testATakeWhileASilentStartIsPausedAfterItsChecksInstallsNoSilentSession() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        var installed: Bool?
        var resume: CheckedContinuation<Void, Never>?
        var paused = false
        silence.startSilent = { [unowned engine] in
            let generation = engine.transport.processingOffTakeGeneration  // as ProductController does
            paused = true
            await withCheckedContinuation { resume = $0 }  // the rack awaits
            installed = try engine.startSilentWhileOff(ifTakeGeneration: generation)
        }
        silence.startSilentIfOff()
        try await Self.until { paused && resume != nil }
        XCTAssertNotNil(silence.silentStartTask)

        engine.takeDeviceFromProcessingOffHold()  // the task takes the device mid-start
        try runStartStates(engine)  // the task's own session
        XCTAssertEqual(engine.lifecycleState, .running)

        resume?.resume()
        await silence.silentStartTask?.value
        XCTAssertEqual(installed, false, "the resumed start installed nothing")
        XCTAssertFalse(engine.transport.processingOffHold, "no hold was set by the overtaken start")
        XCTAssertEqual(engine.lifecycleState, .running, "the task keeps the device")
        engine.stop()
    }

    /// G32 race, recovery: the take overtakes a paused silent start, the task's session ends and releases the claim
    /// while the old start is still parked, then the start resumes and bails. The output must be silenced again.
    func testTheOutputIsSilencedAgainWhenAnOvertakenStartBailsAfterTheClaimWasReleased() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        silence.takeSettle = .milliseconds(30)
        let second = try makeSession(rate: 48_000)
        var attempts = 0
        var resume: CheckedContinuation<Void, Never>?
        weak var droppedRack: AudioUnitLiveRackRuntime?
        silence.startSilent = { [unowned engine] in
            attempts += 1
            if attempts == 1 {
                let generation = engine.transport.processingOffTakeGeneration
                await withCheckedContinuation { resume = $0 }
                // The rack this overtaken start built is dropped when it bails.
                let rack = try AudioUnitLiveRackRuntime(
                    format: AudioUnitRackProcessingFormat(sampleRate: 48_000, channelCount: 2, maximumFramesPerSlice: 512),
                    totalLatencyFrames: 0,
                    stages: [AudioUnitLiveBypassStage(slotIndex: 0, component: nil, channelCount: 2, latencyFrames: 0)],
                    componentsBySlot: [nil])
                droppedRack = rack
                _ = try engine.startSilentWhileOff(ifTakeGeneration: generation)
                return
            }
            engine.transport.setProcessingOffHold(true)
            try engine.installTestingStereoSession(second)
        }
        silence.startSilentIfOff()
        try await Self.until { resume != nil }

        engine.takeDeviceFromProcessingOffHold()
        try runStartStates(engine)  // the task's own session
        engine.stop()  // the task ends; the claim is released after the settle delay
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(attempts, 1, "the parked start still blocks a second one until it ends")

        resume?.resume()
        try await Self.until { attempts == 2 }
        await silence.silentStartTask?.value
        XCTAssertTrue(engine.transportSession === second, "silenced again after the overtaken start bailed")
        XCTAssertNil(droppedRack, "the rack of the overtaken start is released")
        engine.stop()
    }

    func testATaskThatNeverStartsASessionStillGetsTheOutputSilencedAgain() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        silence.takeGrace = .milliseconds(30)
        var starts = 0
        silence.startSilent = { starts += 1 }
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        engine.takeDeviceFromProcessingOffHold()
        try await Self.until { starts == 1 }
        XCTAssertEqual(starts, 1)
    }

    func testTheMeasurementReadinessQueryHasNoSideEffectAndTheTakeIsExplicit() throws {
        let engine = try makeEngine()
        _ = makeSilence(engine)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        let control = MeasurementPlaybackControl.engine(engine)
        XCTAssertFalse(control.isRunning(), "processing reads off")
        XCTAssertTrue(engine.transportActive, "asking changed nothing")
        XCTAssertNil(try MeasurementPlaybackPolicy.stopPlaybackIfRunning(control))
        XCTAssertFalse(engine.transportActive, "the explicit take ended the silent session")
    }

    /// G34: processing off disarms live treatment like a Stop; Start does not re-engage it.
    func testProcessingOffDisarmsLiveTreatmentAndStartDoesNotRearmIt() throws {
        let engine = try makeEngine()
        _ = makeSilence(engine)
        var causes: [TransportTeardownCause] = []
        engine.addTransportTeardownObserver { causes.append($0) }
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        let generation = engine.liveTreatmentGeneration
        engine.switchProcessingOff()
        XCTAssertEqual(causes, [.stop], "features that follow a Stop see one")
        XCTAssertNotEqual(engine.liveTreatmentGeneration, generation, "targets built under the old arm are revoked")
        let revoked = engine.liveTreatmentGeneration
        try engine.start()
        XCTAssertEqual(engine.liveTreatmentGeneration, revoked, "resume arms nothing")
        XCTAssertEqual(causes, [.stop])
        engine.stop()
    }

    /// G35: the bypass toggle is disabled while processing reads off and keeps its state through resume.
    func testTheBypassToggleIsDisabledWhileOffAndKeepsItsStateThroughResume() throws {
        let engine = try makeEngine()
        _ = makeSilence(engine)
        let actions = PlaybackMenuActions(engine: engine, startProcessing: {})
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        try? engine.setGlobalDSPBypassed(true)  // refused without a live IO proc; the state is what is compared
        let bypass = engine.playbackControlConfiguration.globalBypassed
        XCTAssertTrue(actions.isEnabled(.toggleBypass))
        engine.switchProcessingOff()
        XCTAssertFalse(actions.isEnabled(.toggleBypass), "disabled while processing reads off")
        XCTAssertEqual(engine.playbackControlConfiguration.globalBypassed, bypass)
        try engine.start()
        XCTAssertEqual(engine.playbackControlConfiguration.globalBypassed, bypass, "resume keeps it")
        XCTAssertTrue(actions.isEnabled(.toggleBypass))
        engine.stop()
    }
    /// The whole path through production wiring: the Local API / Shortcuts Stop, the lock, the legacy Dashboard line,
    /// a measurement taking the device and the output being silenced again, and Start resuming.
    func testProcessingOffEndToEndThroughProductionWiring() async throws {
        try requireGraduated(.silenceWhenOff)
        FeatureFlags().setEnabled(true, for: .silenceWhenOff)
        let engine = try makeEngine()
        let product = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        let silence = try XCTUnwrap(product.processingOffSilence)
        let host = ProductControlHost(product: product)
        let service = ControlService(host: host, isEnabled: { true })
        let session = try makeSession(rate: 48_000)
        try engine.installTestingStereoSession(session)
        let firstPass = try render(session, rate: 48_000, blocks: Self.settle(48_000))
        XCTAssertEqual(firstPass, 0.4, accuracy: 0.02)

        let stopped = await service.perform(.setProcessing(false))
        XCTAssertEqual(stopped, .done)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        XCTAssertEqual(try render(session, rate: 48_000, blocks: 8), 0, "silent")
        let locked = await service.perform(.setVolume(0.2))
        XCTAssertEqual(locked, .refused(ControlRefusal.volumeLocked))

        // The legacy Dashboard (e12.dashboard-remote off) gains the line: its content is taller than without it.
        let size = CGSize(width: 1_280, height: 2_400)
        let withLine = HostedPage(ProductionDashboardView(engine: engine, processingOff: silence), size: size)
        let without = HostedPage(ProductionDashboardView(engine: engine), size: size)
        XCTAssertGreaterThan(withLine.hosting.fittingSize.height, without.hosting.fittingSize.height,
                             "the legacy Dashboard shows the processing-off line")

        try engine.start()
        XCTAssertEqual(try render(session, rate: 48_000, blocks: 8), 0.4, accuracy: 0.02, "Start resumes, no rebuild")
        let unlocked = await service.perform(.setVolume(0.2))
        XCTAssertNotEqual(unlocked, .refused(ControlRefusal.volumeLocked), "the lock is off while running")
        engine.stop()
    }

    // MARK: E36 S8: the virtual driver input path

    /// With the driver path the session is kept whichever way the switch is set: silent when on, forwarding when off.
    func testTheDriverPathKeepsItsSessionWithTheSwitchOffAndForwardsAtTheAppsGain() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        silence.driverPathActive = { true }
        var gain = 0.5
        silence.appVolumeGain = { gain }
        var forwarded: [Double?] = []
        silence.addPath(DriverProcessingOffPath { forwarded.append($0) })
        XCTAssertEqual(forwarded.last, .some(nil), "silence at once")

        silence.setSettingOn(false)
        silence.inputPathDidChange()
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertNotNil(engine.transportSession, "the driver path keeps the session so the ring is still read")
        XCTAssertTrue(engine.transport.processingOffHold)
        XCTAssertEqual(engine.lifecycleState, .idle, "processing off shows")
        XCTAssertEqual(forwarded.last, 0.5, "unprocessed at the app's gain, not full level")
        guard case .forwarded = silence.status else { return XCTFail("\(silence.status)") }
        XCTAssertEqual(ProcessingOffPresentation.headline(silence.status), "Processing off: audio plays unprocessed")
        XCTAssertFalse(ProcessingOffPresentation.volumeControlsLive(flagEnabled: true, lifecycle: engine.lifecycleState))

        gain = 0
        silence.lifecycleDidChange(.running)
        XCTAssertEqual(forwarded.last, 0, "muted forwards silence")

        silence.setSettingOn(true)
        XCTAssertEqual(forwarded.last, .some(nil), "the switch on silences: the hold renders zeros")
        guard case .silenced = silence.status else { return XCTFail("\(silence.status)") }

        silence.setSettingOn(false)
        gain = 0.25
        XCTAssertTrue(try engine.resumeFromProcessingOffHold())
        XCTAssertEqual(forwarded.last, .some(nil), "Start ends the forward; the bridge fades back in")
        engine.stop()
    }

    /// Leaving the driver path with the switch off ends the hold, so macOS plays directly again (the tap path).
    func testLeavingTheDriverPathWithTheSwitchOffEndsTheHoldAndEnteringItStartsASilentSession() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        var driver = true
        silence.driverPathActive = { driver }
        silence.setSettingOn(false)
        silence.inputPathDidChange()
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertTrue(engine.transport.processingOffHold)

        driver = false
        silence.inputPathDidChange()
        XCTAssertFalse(engine.transport.processingOffHold)
        XCTAssertNil(engine.transportSession, "the tap path with the switch off tears down as before")
        XCTAssertEqual(silence.status, .passThrough)

        // Back to the driver with processing off: a silent session starts so the forward is in place.
        var starts = 0
        silence.startSilent = { starts += 1 }
        driver = true
        silence.inputPathDidChange()
        try await Self.until { starts == 1 }
    }

    /// The forward follows a later volume change (hardware key in device mode, a restored level): G19.
    func testTheForwardFollowsLaterVolumeChanges() async throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        silence.driverPathActive = { true }
        var forwarded: [Double?] = []
        silence.addPath(DriverProcessingOffPath { forwarded.append($0) })
        silence.setSettingOn(false)
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        engine.masterVolume.setCapabilities(.softwareOnly)
        silence.lifecycleDidChange(.running)
        XCTAssertEqual(forwarded.last, 1.0)
        engine.masterVolume.setConfiguration(MasterVolumeConfiguration(level: 0.5, muted: false))
        let expected = Double(MasterVolumeConfiguration.softwareTaperGain(forLevel: 0.5))
        try await Self.until { abs((forwarded.last ?? nil) .map { $0 - expected } ?? 1) < 1e-6 }
        XCTAssertLessThan(expected, 1)
        engine.masterVolume.setConfiguration(MasterVolumeConfiguration(level: 0.5, muted: true))
        try await Self.until { forwarded.last == .some(0.0) }
        silence.shutdownForTermination()
        XCTAssertEqual(forwarded.last, .some(nil), "Quit ends the forward before the teardown")
    }

    func testTheDriverPathNeedsNoSystemAudioPermissionAndTheTapPathStillDoes() throws {
        defaults.removeObject(forKey: PreferenceKeys.Application.systemAudioHasRun)
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        XCTAssertFalse(silence.holdAllowed, "tap path: permission not known yet")
        silence.driverPathActive = { true }
        XCTAssertTrue(silence.holdAllowed, "a ring read asks for no permission")
    }

    // MARK: G123: the crossover warning (owner, 13 Dec 2026)

    /// One two-way speaker on `uid`: woofer on output 1, tweeter on output 2, split at 2 kHz.
    private static func twoWayRouting(uid: String = "dac") -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0),
                                                             PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 1)])],
            crossoverHz: [2_000])!
    }

    /// Two full-range mains on `uid`, no sub: no crossover way.
    private static func fullRangeRouting(uid: String = "dac") -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.mainsPlusSub.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 1)])])!
    }

    func testTheCrossoverRuleCoversBiAmpTriAmpAndMultiWayRoutingOnTheTargetOnly() {
        typealias Rule = ProcessingOffCrossoverWarning
        XCTAssertTrue(Rule.isActiveCrossoverMap(outputUID: "dac", stereoBusRoutingActive: true, stereoMode: .biAmp, speakerRouting: nil))
        XCTAssertTrue(Rule.isActiveCrossoverMap(outputUID: "dac", stereoBusRoutingActive: true, stereoMode: .triAmp, speakerRouting: nil))
        XCTAssertFalse(Rule.isActiveCrossoverMap(outputUID: "dac", stereoBusRoutingActive: true, stereoMode: .mainsSub, speakerRouting: nil),
                       "mains plus a sub: each main is a full-range speaker")
        XCTAssertFalse(Rule.isActiveCrossoverMap(outputUID: "dac", stereoBusRoutingActive: false, stereoMode: .biAmp, speakerRouting: nil),
                       "a stored mode with the bus routing off maps nothing")
        XCTAssertFalse(Rule.isActiveCrossoverMap(outputUID: nil, stereoBusRoutingActive: true, stereoMode: .biAmp, speakerRouting: nil))
        XCTAssertTrue(Rule.isActiveCrossoverMap(outputUID: "dac", stereoBusRoutingActive: false, stereoMode: nil,
                                                speakerRouting: Self.twoWayRouting()))
        XCTAssertFalse(Rule.isActiveCrossoverMap(outputUID: "dac2", stereoBusRoutingActive: false, stereoMode: nil,
                                                 speakerRouting: Self.twoWayRouting()), "the ways are on another device")
        var disabled = Self.twoWayRouting()
        disabled.enabled = false
        XCTAssertFalse(Rule.isActiveCrossoverMap(outputUID: "dac", stereoBusRoutingActive: false, stereoMode: nil,
                                                 speakerRouting: disabled))
        XCTAssertFalse(Rule.isActiveCrossoverMap(outputUID: "dac", stereoBusRoutingActive: false, stereoMode: nil,
                                                 speakerRouting: Self.fullRangeRouting()))
    }

    /// Turning the switch off with an active crossover asks first: nothing changes until the user confirms; Keep
    /// Silencing leaves the silent session running. Turning it on, the driver path, no crossover and the flag off never ask.
    func testTurningTheSwitchOffWithACrossoverAsksFirstAndOnlyOnTheTapPath() throws {
        let engine = try makeEngine()
        let silence = makeSilence(engine)
        var crossover = true
        silence.activeCrossoverMap = { crossover }
        try engine.installTestingStereoSession(try makeSession(rate: 48_000))
        engine.switchProcessingOff()
        XCTAssertTrue(silence.isSilencing)
        XCTAssertTrue(silence.crossoverWarningApplies)

        silence.requestSettingOn(false)
        XCTAssertTrue(silence.crossoverWarningPending, "the Settings alert is up")
        XCTAssertTrue(silence.settingOn, "nothing changes until the user answers")
        XCTAssertNil(defaults.object(forKey: PreferenceKeys.Application.silenceWhenProcessingOff))
        XCTAssertTrue(silence.isSilencing)
        silence.resolveCrossoverWarning(turnOff: false)
        XCTAssertFalse(silence.crossoverWarningPending)
        XCTAssertTrue(silence.settingOn, "Keep Silencing")
        XCTAssertTrue(silence.isSilencing)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))

        silence.requestSettingOn(false)
        silence.resolveCrossoverWarning(turnOff: true)
        XCTAssertFalse(silence.crossoverWarningPending)
        XCTAssertFalse(silence.settingOn, "Turn Off Silencing")
        XCTAssertEqual(defaults.object(forKey: PreferenceKeys.Application.silenceWhenProcessingOff) as? Bool, false)
        XCTAssertNil(engine.transportSession, "confirmed: macOS plays other apps directly, as the user chose")
        XCTAssertEqual(silence.status, .passThrough)
        silence.resolveCrossoverWarning(turnOff: true)
        XCTAssertFalse(silence.settingOn, "no warning pending: a stray answer changes nothing")

        silence.requestSettingOn(true)
        XCTAssertTrue(silence.settingOn, "turning silencing on never asks")
        XCTAssertFalse(silence.crossoverWarningPending)

        silence.driverPathActive = { true }
        XCTAssertFalse(silence.crossoverWarningApplies, "the driver path forwards nothing to a crossover way")
        silence.requestSettingOn(false)
        XCTAssertFalse(silence.settingOn)
        XCTAssertFalse(silence.crossoverWarningPending)
        silence.driverPathActive = { false }
        silence.requestSettingOn(true)

        crossover = false
        silence.requestSettingOn(false)
        XCTAssertFalse(silence.settingOn, "no crossover: off at once")
        XCTAssertFalse(silence.crossoverWarningPending)

        let flagOff = makeSilence(try makeEngine(), flag: false)
        flagOff.activeCrossoverMap = { true }
        XCTAssertFalse(flagOff.crossoverWarningApplies)
        engine.stop()
    }

    /// G123 and the graduation, end to end through production wiring: with no override the graduated flag is on, the
    /// `ProductController` coordinator reads the engine's routing, the user's Stop keeps the session silent, the Settings
    /// switch asks before it lets a crossover way get unprocessed full-range audio, and the Settings page shows the note
    /// once the user confirms, within the page width at both standard sizes.
    func testCrossoverWarningEndToEndThroughProductionWiring() throws {
        try requireGraduated(.silenceWhenOff)
        ProductProcessEnvironment.preferences.removeObject(forKey: FeatureFlags.key(for: .silenceWhenOff))
        XCTAssertTrue(FeatureFlag.all.contains(.silenceWhenOff))
        XCTAssertTrue(FeatureFlag.silenceWhenOff.graduated)
        XCTAssertTrue(FeatureFlags().isEnabled(.silenceWhenOff), "graduated: on with no override")

        let engine = try makeEngine()
        let product = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        let silence = try XCTUnwrap(product.processingOffSilence)
        XCTAssertTrue(silence.flagEnabled)
        XCTAssertFalse(silence.crossoverWarningApplies, "no routing: plain stereo")
        try engine.replaceSpeakerRoutingConfiguration(Self.twoWayRouting())
        XCTAssertTrue(engine.processingOffActiveCrossoverMap)
        XCTAssertTrue(silence.crossoverWarningApplies, "read from the engine's routing")

        let flags = FeatureFlags(
            known: FeatureFlag.all, defaults: defaults, policy: .storedOverrides, arguments: [], environment: [:])
        flags.setEnabled(true, for: .settingsPage)
        let view = ProductionSettingsView(
            preferences: ApplicationPreferences(defaults: defaults), product: product, featureFlags: flags)
        let tall = CGSize(width: 1_280, height: 4_000)
        let before = HostedPage(view.tabCards(.general).padding(DesignSpacing.xl.pt), size: tall).hosting.fittingSize.height

        let session = try makeSession(rate: 48_000)
        try engine.installTestingStereoSession(session)
        XCTAssertEqual(try render(session, rate: 48_000, blocks: Self.settle(48_000)), 0.4, accuracy: 0.02)
        ProductControlHost(product: product).stopProcessing()  // the user's Stop
        XCTAssertTrue(silence.isSilencing)
        XCTAssertEqual(try render(session, rate: 48_000, blocks: 8), 0, "silent")

        silence.requestSettingOn(false)  // what the switch's binding calls
        XCTAssertTrue(silence.crossoverWarningPending)
        XCTAssertEqual(try render(session, rate: 48_000, blocks: 8), 0, "still silent while the alert is up")
        silence.resolveCrossoverWarning(turnOff: true)  // "Turn Off Silencing"
        XCTAssertNil(engine.transportSession)
        XCTAssertEqual(silence.status, .passThrough)

        let after = HostedPage(view.tabCards(.general).padding(DesignSpacing.xl.pt), size: tall).hosting.fittingSize.height
        XCTAssertGreaterThan(after, before, "the crossover note shows under the switch")
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(view.tabCards(.general).padding(DesignSpacing.xl.pt), size: size)
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.searchText) at \(size.width)")
            }
        }
    }
}
