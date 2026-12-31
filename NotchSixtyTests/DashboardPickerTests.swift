import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E36 S10: the Dashboard's Output and Input pickers, on the production engine, product start path, profile controller and
/// input-path coordinator. Only the devices, their volume controls, the routed session's Core Audio and the driver are
/// fakes. Control plane only, so these run once, not per rate.
@MainActor
final class DashboardPickerTests: XCTestCase {
    private typealias Fakes = DriverInputCoordinatorTests
    private var root: URL!
    private(set) var defaults: UserDefaults!
    private var suiteName = ""
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E36S10-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suiteName = testSuiteName("DashboardPickerTests-\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        for engine in engines {
            engine.transport.setupChangeRunning = false
            engine.stop()
            engine.transport.routedSessionFactoryForTesting = nil
            engine.transport.buildTransportInterceptorForTesting = nil
        }
        engines = []
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fakes

    final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        var levels: [AudioDeviceID: Double] = [70: 0.9, 71: 0.2]
        var writes: [(id: AudioDeviceID, level: Double)] = []
        var muted: Set<AudioDeviceID> = []
        var everMuted: Set<AudioDeviceID> = []
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: levels[deviceID] ?? 0.7, muted: muted.contains(deviceID))
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {
            writes.append((deviceID, level))
            levels[deviceID] = level
        }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {
            if muted { self.muted.insert(deviceID); everMuted.insert(deviceID) } else { self.muted.remove(deviceID) }
        }
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    struct UnroutedBuild: Error {}

    struct App {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let volume: Volume
    }

    func device(_ id: AudioDeviceID, _ uid: String, _ name: String) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: name, nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 8)
    }

    func make(_ extra: [AudioOutputDevice] = []) throws -> App {
        let volume = Volume()
        let engine = AudioIOEngine(
            deviceCatalog: OfflineOutputCatalog(devices: [device(70, "dac", "Desk DAC"), device(71, "other", "Headphones")] + extra),
            initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: "dac"),
            eventMonitor: ProcessingOffSilenceTests.FakeMonitor(), masterVolumeController: volume)
        engines.append(engine)
        _ = try engine.refreshOutputDevices()
        engine.transport.buildTransportInterceptorForTesting = { [weak engine] _ in
            if engine?.speakerRoutingConfiguration?.enabled != true { throw UnroutedBuild() }
        }
        engine.transport.routedSessionFactoryForTesting = { request in
            let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = descriptions.withUnsafeBufferPointer {
                N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            return try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: FakeSatelliteDriver())
        }
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        return App(engine: engine, profiles: profiles, volume: volume)
    }

    /// Playing two-way active speakers, or two passive ones, on the Desk DAC.
    func playing(active: Bool) throws -> App {
        let app = try make()
        func ep(_ channel: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: channel) }
        let template: SpeakerRoutingTemplate = active ? .twoWay : .mainsPlusSub
        try app.engine.replaceSpeakerRoutingConfiguration(XCTUnwrap(template.build(
            mains: [.init(lane: 0, name: "Left", endpoints: active ? [ep(0), ep(1)] : [ep(0)]),
                    .init(lane: 1, name: "Right", endpoints: active ? [ep(2), ep(3)] : [ep(1)])],
            crossoverHz: active ? [2_000] : [])))
        try app.engine.start()
        XCTAssertEqual(app.engine.lifecycleState, .running)
        return app
    }

    func product(_ app: App, inputPath: AudioInputPathModel? = nil) -> ProductController {
        ProductController(
            audioEngine: app.engine, processingOffSilenceDefaults: defaults, storageDirectory: root,
            audioInputPath: inputPath ?? .tapOnly())
    }

    /// Picks `uid` as the Dashboard does and waits for the answer.
    func choose(_ uid: String, _ app: App) async -> String? {
        await withCheckedContinuation { continuation in
            DashboardOutputChoice.choose(
                uid, engine: app.engine, profiles: app.profiles, finished: { continuation.resume(returning: $0) },
                leaveGroup: { XCTAssertNil($0) })
        }
    }

    // MARK: Output

    func testChoosingWhilePlayingStopsSelectsAndStartsAtTheNewDevicesOwnLevel() async throws {
        let app = try playing(active: false)
        app.volume.writes = []
        var starts: [String] = []
        app.engine.transport.setupChangeStart = { [weak engine = app.engine, volume = app.volume] _ in
            guard let engine else { return }
            starts.append(engine.selectedOutputDevice?.uid ?? "none")
            XCTAssertEqual(engine.lifecycleState, .idle, "torn down before the new device is opened")
            XCTAssertTrue(engine.transport.outputSwitchInProgress)
            XCTAssertFalse(DashboardOutputChoice.isEnabled(engine: engine, playsGroup: false, followingMacOS: false))
            XCTAssertEqual(volume.levels[71], 0.2)
            XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2, accuracy: 1e-9)
        }
        let error = await choose("other", app)
        XCTAssertNil(error)
        XCTAssertEqual(starts, ["other"])
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertFalse(app.engine.transport.outputSwitchInProgress)
        XCTAssertTrue(app.volume.writes.allSatisfy { $0.id != 71 || $0.level <= 0.2 }, "never louder than its own level")
    }

    /// The product's own start path refuses the headphones, because the crossover's drivers are on the DAC.
    func testADeviceThatCannotPlayRollsBackWithItsNameAndTheDriversStayProtected() async throws {
        // E36 S13: active speakers play only on the virtual driver path.
        DriverPathForTests.engage()
        defer { DriverPathForTests.release() }
        let app = try playing(active: true)
        let product = product(app)
        app.volume.everMuted = []
        let error = await choose("other", app)
        XCTAssertTrue(error?.contains("Headphones") == true, error ?? "no error")
        XCTAssertTrue(error?.contains("Back on the previous output") == true, error ?? "no error")
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
        XCTAssertEqual(app.engine.lifecycleState, .running, app.engine.lastErrorDescription ?? "")
        XCTAssertTrue(app.volume.everMuted.contains(70), "muted while nothing of ours played on the drivers")
        XCTAssertFalse(app.volume.muted.contains(70))
        XCTAssertFalse(app.engine.transport.outputSwitchInProgress)
        withExtendedLifetime(product) {}
    }

    func testNothingIsSwitchedWhileASetupChangeRuns() async throws {
        let app = try playing(active: false)
        app.engine.transport.setupChangeRunning = true
        let error = await choose("other", app)
        XCTAssertNotNil(error)
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
        XCTAssertEqual(app.engine.lifecycleState, .running)
    }

    func testThePickerIsOffWhileFollowingMacOSAndOnWhilePlaying() throws {
        let app = try playing(active: false)
        XCTAssertTrue(DashboardOutputChoice.isEnabled(engine: app.engine, playsGroup: false, followingMacOS: false))
        XCTAssertTrue(DashboardOutputChoice.isEnabled(engine: app.engine, playsGroup: true, followingMacOS: false))
        XCTAssertFalse(DashboardOutputChoice.isEnabled(engine: app.engine, playsGroup: false, followingMacOS: true))
        XCTAssertFalse(DashboardOutputChoice.isEnabled(engine: app.engine, playsGroup: true, followingMacOS: true))
    }

    func testTheVirtualDriverIsNeverListedAsAnOutput() async throws {
        let app = try make([device(72, N60_VD_DEVICE_UID, "Notch Sixty")])
        XCTAssertEqual(app.engine.outputDevices.map(\.uid), ["dac", "other"])
        let error = await choose(N60_VD_DEVICE_UID, app)
        XCTAssertNotNil(error)
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
    }

    func testNotchSixtysOwnCombinedDevicesAreNeverListedAndTheUsersAre() async throws {
        let app = try make([
            device(73, "com.dhdook.NotchSixty.semantic.1", "Notch Sixty Private Multi-Output"),
            device(74, "com.dhdook.NotchSixty.aggregate.1", "Notch Sixty Private Tap"),
            device(75, "~:AMS2_StackedOutput:0", "Multi-Output Device"),
        ])
        XCTAssertEqual(app.engine.outputDevices.map(\.uid), ["dac", "other", "~:AMS2_StackedOutput:0"])
        XCTAssertEqual(app.engine.outputDisplayName, "Desk DAC", "one device keeps its own name")
        let error = await choose("com.dhdook.NotchSixty.semantic.1", app)
        XCTAssertNotNil(error)
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
    }

    func testCorrectionThatStaysOnForAnotherDeviceIsNamed() async throws {
        let app = try make()
        var correction = RoomCorrectionConfiguration(enabled: true)
        correction.filter = RoomCorrectionFilter(
            name: "x", sampleRate: 48_000, leftTaps: [1], rightTaps: [1], declaredLatencyFrames: 0)
        try app.engine.replaceRoomCorrectionConfiguration(correction)
        _ = app.profiles.saveCurrentSystemProfile(named: "Desk")
        XCTAssertNil(DashboardOutputChoice.correctionNote(engine: app.engine, profiles: app.profiles))
        let error = await choose("other", app)
        XCTAssertNil(error)
        XCTAssertTrue(app.engine.roomCorrectionConfiguration.enabled, "switching changes no correction")
        let note = try XCTUnwrap(DashboardOutputChoice.correctionNote(engine: app.engine, profiles: app.profiles))
        XCTAssertTrue(note.contains("Desk DAC") && note.contains("Headphones") && note.contains("room correction"), note)
        try app.engine.setRoomCorrectionEnabled(false)
        XCTAssertNil(DashboardOutputChoice.correctionNote(engine: app.engine, profiles: app.profiles))
    }

    // MARK: The driver path

    private func driverModel(plug: VirtualDeviceDriverTests.FakePlugIn, output: Fakes.FakeOutput,
                             selection: DriverCaptureSelection) -> (AudioInputPathModel, DriverLeaseWriter) {
        let switcher = DriverEngineSwitcher(selection: selection, request: {
            DriverCaptureSelection.Request(plugIn: 77, appGroupID: "ABCDE12345.group.n60vd", access: plug)
        })
        let lease = DriverLeaseWriter(access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
        let coordinator = DriverInputCoordinator(
            driver: DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease),
            output: output, store: Fakes.FakeStore(), hooks: switcher.hooks)
        let model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in },
                                        coordinator: coordinator)
        model.engineSwitcher = switcher
        return (model, lease)
    }

    func testSwitchingTheOutputOnTheDriverPathLeavesTheMacOnTheDriver() async throws {
        try requireGraduated(.virtualDriver)
        let app = try playing(active: false)
        let output = Fakes.FakeOutput(), selection = DriverCaptureSelection()
        let (model, lease) = driverModel(plug: .init(), output: output, selection: selection)
        let product = product(app, inputPath: model)
        // The product gives a test host an inert Mac output; here it is the one the driver path uses.
        app.engine.transport.macOutputHold = MacOutputHold(
            engine: app.engine, output: output, makeTap: { InertHoldingTap() }, driver: model.coordinator,
            followsMacOS: { false })
        model.select(.virtualDriver)
        XCTAssertEqual(model.selectedPath, .virtualDriver)
        XCTAssertEqual(app.engine.lifecycleState, .running)
        XCTAssertEqual(output.current, N60_VD_DEVICE_UID)
        output.log = []
        var started = false
        app.engine.transport.setupChangeStart = { _ in
            started = true
            XCTAssertNotNil(selection.current, "the new device is fed from the driver, never from a tap beside it")
            XCTAssertTrue(lease.isActive)
        }
        let error = await choose("other", app)
        XCTAssertNil(error)
        XCTAssertTrue(started)
        XCTAssertEqual(output.log, [], "the Mac's output never leaves the driver")
        XCTAssertEqual(output.current, N60_VD_DEVICE_UID)
        XCTAssertTrue(lease.isActive)
        XCTAssertEqual(model.selectedPath, .virtualDriver)
        model.coordinator?.shutdownForTermination()
        withExtendedLifetime(product) {}
    }

    // MARK: Input

    func testTheInputPickerSwitchesTheDriverOnAndOff() throws {
        try requireGraduated(.virtualDriver)
        let rig = Fakes.Rig()
        let coordinator: DriverInputCoordinator = rig.coordinator
        let model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in },
                                        coordinator: coordinator)
        XCTAssertFalse(model.offersDriverPath, "not offered before the driver is watched")
        model.startMonitoring(everySeconds: 3600)
        defer { model.stopMonitoring() }
        XCTAssertTrue(model.offersDriverPath && model.canChooseDriver)
        XCTAssertNil(model.dashboardInputCaption)
        // SwiftUI draws a menu picker itself, so its menu cannot be driven here; this is the binding it is given.
        let selection = DashboardInputLine(model: model).selection
        selection.wrappedValue = .virtualDriver
        XCTAssertEqual(model.selectedPath, .virtualDriver)
        XCTAssertEqual(rig.output.current, N60_VD_DEVICE_UID)
        XCTAssertEqual(selection.wrappedValue, .virtualDriver)
        selection.wrappedValue = .processTap
        XCTAssertEqual(model.selectedPath, .processTap)
        XCTAssertEqual(rig.output.current, "dac.uid")
    }

    func testAWaitingDriverIsShownWithItsReason() {
        let rig = Fakes.Rig()
        rig.output.refuseSet = true
        let coordinator: DriverInputCoordinator = rig.coordinator
        let model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in },
                                        coordinator: coordinator)
        model.select(.virtualDriver)
        XCTAssertEqual(model.driverChoiceTitle, "Virtual driver (waiting)")
        XCTAssertNotNil(model.dashboardInputCaption)
        XCTAssertEqual(model.dashboardInputCaption, model.waitingMessage)
    }

    func testADriverThatCannotBeChosenSaysWhy() {
        let rig = Fakes.Rig()
        rig.plug.installed = false
        let coordinator: DriverInputCoordinator = rig.coordinator
        let model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in },
                                        coordinator: coordinator)
        model.refresh()
        XCTAssertFalse(model.canChooseDriver)
        XCTAssertTrue(model.dashboardInputCaption?.contains("not available") == true, model.dashboardInputCaption ?? "nil")
        XCTAssertFalse(AudioInputPathModel.tapOnly().offersDriverPath, "no driver path in the build: a plain line")
    }
}
