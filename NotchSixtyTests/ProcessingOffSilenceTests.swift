import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 I6: "Silence the Mac when processing is off". The silence tap follows the engine's lifecycle through the
/// production hook (`TransportSessionState.lifecycleObserver`), on a fake HAL and a fake device catalogue, at the
/// eight standard rates. What these cannot show is what a real DAC plays; that is the bench list in `docs/epics/E38.md`.
@MainActor
final class ProcessingOffSilenceTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let ownProcess: AudioObjectID = 7

    final class FakeHAL: HALPropertyStore {
        var log: [String] = []
        var refuse: OSStatus = noErr
        var nextID: AudioObjectID = 100
        private(set) var live: [AudioObjectID: CATapDescription] = [:]

        func createProcessTap(_ description: CATapDescription) -> (status: OSStatus, tapID: AudioObjectID) {
            guard refuse == noErr else {
                log.append("refused \(description.deviceUID ?? "-")")
                return (refuse, AudioObjectID(kAudioObjectUnknown))
            }
            nextID += 1
            live[nextID] = description
            log.append("create \(nextID) \(description.deviceUID ?? "-")")
            return (noErr, nextID)
        }
        func destroyProcessTap(_ tapID: AudioObjectID) {
            live[tapID] = nil
            log.append("destroy \(tapID)")
        }
        func createAggregateDevice(_ description: [String: Any]) -> (status: OSStatus, deviceID: AudioDeviceID) {
            log.append("aggregate")
            return (noErr, 900)
        }
        func destroyAggregateDevice(_ deviceID: AudioDeviceID) { log.append("destroyAggregate") }
    }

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
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "ProcessingOffSilenceTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: FeatureFlags.key(for: .silenceWhenOff))
        super.tearDown()
    }

    // MARK: Fixture

    private static func device(uid: String = "dac", rate: Double = 48_000) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 41, uid: uid, name: "DAC \(uid)", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 2)
    }

    private func makeEngine(rate: Double = 48_000, monitor: FakeMonitor = FakeMonitor()) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: Catalog([Self.device(rate: rate)]), eventMonitor: monitor)
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        return engine
    }

    private func makeSilence(
        _ engine: AudioIOEngine, flag: Bool = true, hal: FakeHAL
    ) -> ProcessingOffSilenceCoordinator {
        let tap = ProcessingOffSilenceTap(store: hal, processObject: { Self.ownProcess })
        let coordinator = ProcessingOffSilenceCoordinator(flagEnabled: flag, defaults: defaults, tap: tap)
        coordinator.attach(to: engine)
        return coordinator
    }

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

    // MARK: Off with the setting on stays silenced

    func testProcessingOffWithTheSettingOnHoldsOneMutedDeviceScopedTap() throws {
        let hal = FakeHAL()
        let silence = makeSilence(try makeEngine(), hal: hal)
        XCTAssertTrue(silence.settingOn, "on by default")
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        XCTAssertEqual(hal.live.count, 1)
        let description = try XCTUnwrap(hal.live.values.first)
        XCTAssertEqual(description.muteBehavior, .muted, "muted without a reader: nothing renders to the output")
        XCTAssertEqual(description.deviceUID, "dac")
        XCTAssertTrue(description.isPrivate)
        XCTAssertEqual(description.processes, [Self.ownProcess], "the app's own sounds are never muted")
        XCTAssertFalse(hal.log.contains("aggregate"), "no aggregate device and no IOProc")
        XCTAssertEqual(ProcessingOffPresentation.headline(silence.status), "Processing off: output silenced")
    }

    func testSilenceTapIsTheSameAtEveryStandardRate() throws {
        var descriptions: [String] = []
        for rate in Self.rates {
            let hal = FakeHAL()
            let silence = makeSilence(try makeEngine(rate: rate), hal: hal)
            XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"), "\(rate) Hz")
            let d = try XCTUnwrap(hal.live.values.first)
            descriptions.append("\(d.muteBehavior.rawValue) \(d.deviceUID ?? "") \(d.processes) \(d.isPrivate)")
            silence.shutdownForTermination()
            XCTAssertTrue(hal.live.isEmpty, "\(rate) Hz")
        }
        XCTAssertEqual(Set(descriptions).count, 1, "the tap carries no rate")
    }

    func testRepeatedIdleReportsDoNotMakeASecondTap() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
        silence.lifecycleDidChange(.idle)
        silence.lifecycleDidChange(.idle)
        XCTAssertEqual(hal.log.filter { $0.hasPrefix("create") }.count, 1)
    }

    // MARK: Turning processing on: silence held until running, then released (the session's fade-in plays)

    func testTurningProcessingOnKeepsSilenceThroughStartAndReleasesItOnRunning() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        defaults.removeObject(forKey: PreferenceKeys.Application.systemAudioHasRun)
        let silence = makeSilence(engine, hal: hal)
        XCTAssertEqual(silence.status, .notYetRun, "no tap before processing has run once (no permission prompt)")
        XCTAssertTrue(hal.live.isEmpty)

        defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
        silence.lifecycleDidChange(.idle)
        XCTAssertEqual(hal.live.count, 1)
        try runStartStates(engine) { state in
            if state != .running {
                XCTAssertEqual(hal.live.count, 1, "still silenced in \(state): no gap at full level before the tap reads")
            }
        }
        XCTAssertTrue(hal.live.isEmpty, "released once the session runs and fades in")
        XCTAssertEqual(silence.status, .inactive)
        XCTAssertTrue(ProcessingOffPresentation.volumeControlsLive(flagEnabled: true, lifecycle: engine.lifecycleState))
    }

    func testReachingRunningRecordsThatProcessingHasRun() throws {
        let engine = try makeEngine()
        defaults.removeObject(forKey: PreferenceKeys.Application.systemAudioHasRun)
        let silence = makeSilence(engine, hal: FakeHAL())  // the engine holds the coordinator weakly
        try runStartStates(engine)
        XCTAssertEqual(silence.lifecycle, .running)
        XCTAssertTrue(defaults.bool(forKey: PreferenceKeys.Application.systemAudioHasRun))
    }

    func testAFailedStartStaysSilencedWithNoNewFailureMode() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
        try runStartStates(engine, through: .creatingTap)
        try engine.setLifecycle(.failed)
        XCTAssertEqual(hal.live.count, 1)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        engine.stop()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertEqual(hal.live.count, 1)
    }

    // MARK: Turning processing off: silence is in place before the teardown

    func testStoppingEngagesSilenceBeforeTheSessionIsTornDown() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
        try runStartStates(engine)
        XCTAssertTrue(hal.live.isEmpty)

        try engine.setLifecycle(.stopping)
        XCTAssertEqual(hal.live.count, 1, "engaged on stopping, before tearDownTransport removes the session's tap")
        try engine.setLifecycle(.idle)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))

        try runStartStates(engine)
        engine.stop()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertEqual(hal.live.count, 1)
        XCTAssertFalse(ProcessingOffPresentation.volumeControlsLive(flagEnabled: true, lifecycle: engine.lifecycleState))
    }

    // MARK: The setting toggled while processing is off

    func testTurningTheSettingOffWhileOffRestoresPassThroughAndOnSilencesAgain() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
        let silencedHeadline = ProcessingOffPresentation.headline(silence.status)

        silence.setSettingOn(false)
        XCTAssertTrue(hal.live.isEmpty, "today's pass-through")
        XCTAssertEqual(silence.status, .passThrough)
        XCTAssertEqual(defaults.object(forKey: PreferenceKeys.Application.silenceWhenProcessingOff) as? Bool, false)
        let passHeadline = ProcessingOffPresentation.headline(silence.status)
        XCTAssertNotEqual(passHeadline, silencedHeadline, "the wording differs between the two cases")
        XCTAssertFalse(ProcessingOffPresentation.volumeControlsLive(flagEnabled: true, lifecycle: .idle),
                       "greyed whether or not the switch is on")

        // Stop and start with the switch off never makes a tap.
        try runStartStates(engine)
        engine.stop()
        XCTAssertTrue(hal.live.isEmpty)

        silence.setSettingOn(true)
        XCTAssertEqual(hal.live.count, 1)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
    }

    func testTheSettingChangedWhileRunningOnlyTakesEffectAtTheNextStop() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
        silence.setSettingOn(false)
        try runStartStates(engine)
        silence.setSettingOn(true)
        XCTAssertTrue(hal.live.isEmpty, "nothing is muted while processing runs")
        engine.stop()
        XCTAssertEqual(hal.live.count, 1)
    }

    func testTheStoredSettingIsReadBackAndRestoreDefaultsTurnsItOn() {
        defaults.set(false, forKey: PreferenceKeys.Application.silenceWhenProcessingOff)
        XCTAssertFalse(ProcessingOffSilenceCoordinator.storedSetting(defaults))
        XCTAssertTrue(SettingsPreferenceKeys.keys.contains(PreferenceKeys.Application.silenceWhenProcessingOff))
        for key in SettingsPreferenceKeys.keys { defaults.removeObject(forKey: key) }
        XCTAssertTrue(ProcessingOffSilenceCoordinator.storedSetting(defaults), "first-launch value is on")
    }

    // MARK: Output changes and refusals

    func testANewOutputGetsItsTapBeforeTheOldOneGoes() throws {
        let hal = FakeHAL()
        let silence = makeSilence(try makeEngine(), hal: hal)
        silence.outputDidChange(.init(uid: "dac2", name: "Second"))
        XCTAssertEqual(Array(hal.log.suffix(2)), ["create 102 dac2", "destroy 101"])
        XCTAssertEqual(silence.status, .silenced(outputName: "Second"))
        silence.outputDidChange(nil)
        XCTAssertTrue(hal.live.isEmpty)
        XCTAssertEqual(silence.status, .noOutput)
    }

    func testARefusedTapOnlyReportsAndLeavesTheLifecycleAlone() throws {
        let hal = FakeHAL()
        hal.refuse = -50
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
        guard case .unavailable = silence.status else { return XCTFail("\(silence.status)") }
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertTrue(hal.live.isEmpty)
        XCTAssertEqual(ProcessingOffPresentation.headline(silence.status), "Processing off: audio plays unprocessed")
    }

    // MARK: Quit and flags off

    func testNormalQuitTearsTheTapDownAndTheEngineStopDoesNotRemakeIt() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
        try runStartStates(engine)
        silence.shutdownForTermination()
        engine.shutdownForTermination()
        XCTAssertTrue(hal.live.isEmpty)
        XCTAssertFalse(hal.log.contains { $0.hasPrefix("create") && $0 != "create 101 dac" })

        let idleHAL = FakeHAL()
        let idleEngine = try makeEngine()
        let idleSilence = makeSilence(idleEngine, hal: idleHAL)
        XCTAssertEqual(idleHAL.live.count, 1)
        idleSilence.shutdownForTermination()
        idleEngine.shutdownForTermination()
        XCTAssertTrue(idleHAL.live.isEmpty, "audio passes through again after Quit")
        XCTAssertEqual(idleSilence.status, .inactive)
    }

    func testQuitThroughTheProductControllerReleasesTheTap() throws {
        FeatureFlags().setEnabled(true, for: .silenceWhenOff)
        let hal = FakeHAL()
        let engine = try makeEngine()
        let product = ProductController(
            audioEngine: engine,
            processingOffSilenceTap: ProcessingOffSilenceTap(store: hal, processObject: { Self.ownProcess }),
            processingOffSilenceDefaults: defaults)
        let silence = try XCTUnwrap(product.processingOffSilence)
        XCTAssertEqual(silence.status, .silenced(outputName: "DAC dac"))
        XCTAssertEqual(hal.live.count, 1)
        product.shutdownForTermination()
        XCTAssertTrue(hal.live.isEmpty)
        XCTAssertEqual(engine.lifecycleState, .idle)
    }

    func testFlagOffHooksNothingAndKeepsTodaysBehaviour() throws {
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, flag: false, hal: hal)
        XCTAssertNil(engine.transport.lifecycleObserver)
        try runStartStates(engine)
        engine.stop()
        silence.setSettingOn(true)
        XCTAssertTrue(hal.log.isEmpty)
        XCTAssertEqual(silence.status, .inactive)
        XCTAssertNil(ProcessingOffPresentation.headline(silence.status))
        XCTAssertTrue(ProcessingOffPresentation.volumeControlsLive(flagEnabled: false, lifecycle: .idle))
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
        inputs.processingOff = nil
        XCTAssertNil(DashboardModel.make(inputs).nowPlaying.processingOff)
    }

    // MARK: Exclusive (hog) hold: never silence an output another app owns

    func testAnOutputHeldExclusivelyIsNeverSilencedAndTheHoldReleasesTheTap() throws {
        let hal = FakeHAL()
        let monitor = FakeMonitor()
        let engine = try makeEngine(monitor: monitor)
        let silence = makeSilence(engine, hal: hal)
        XCTAssertEqual(hal.live.count, 1)

        // Start while another app holds the output: idle -> outputHeldByAnotherApp releases the tap.
        monitor.hogOwner = getppid()
        try engine.setLifecycle(.outputHeldByAnotherApp)
        XCTAssertTrue(hal.live.isEmpty, "the app the hold waits for is not muted")
        guard case .heldByAnotherApp = silence.status else { return XCTFail("\(silence.status)") }

        // Stop during the hold: stopping and idle do not engage on a held device.
        try engine.setLifecycle(.stopping)
        try engine.setLifecycle(.idle)
        XCTAssertEqual(hal.log.filter { $0.hasPrefix("create") }.count, 1, "no second tap on the held device")
        guard case .heldByAnotherApp = silence.status else { return XCTFail("\(silence.status)") }

        // The other app lets go: the next report silences again.
        monitor.hogOwner = -1
        silence.lifecycleDidChange(.idle)
        XCTAssertEqual(hal.live.count, 1)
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
        let hal = FakeHAL()
        let engine = try makeEngine()
        let silence = makeSilence(engine, hal: hal)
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
        let silence = makeSilence(engine, hal: FakeHAL())
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .processingOff)
        try runStartStates(engine, through: .starting)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .processingOff, "until running")
        try engine.setLifecycle(.running)
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .normal, "back to normal when on")
        silence.setSettingOn(false)
        engine.stop()
        XCTAssertEqual(MenuBarProcessingIcon.state(for: silence.action), .processingOff)
        let flagOff = makeSilence(try makeEngine(), flag: false, hal: FakeHAL())
        XCTAssertEqual(MenuBarProcessingIcon.state(for: flagOff.action), .normal)
    }
}
