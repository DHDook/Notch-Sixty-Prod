import AppKit
import AudioToolbox
import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E30 S6 and S7 (`e30.everyday`): the Dashboard's rate picker (the only place to choose a rate) and its warning above
/// 384 kHz, the one rate writer, and a rate change while playing. Driven through the production engine (start, the live rate-change path, the session hold) on fake devices;
/// what a real DAC does at each rate is the bench list in `docs/epics/E30.md`.
@MainActor
final class DashboardOutputRateTests: XCTestCase {
    private static let rates = OutputSampleRateList.standardRates
    private let flags = FeatureFlags()

    override func setUp() async throws {
        try requireGraduated(.everyday)
        flags.setEnabled(true, for: .everyday)
    }
    override func tearDown() async throws {
        DriverPathForTests.release()
        flags.resetOverrides()
    }

    // MARK: Fakes

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        /// E30 G31: set, the engine reads the list with this off the main thread, as the Core Audio catalog does.
        var backgroundRead: (@Sendable () throws -> [AudioOutputDevice])?
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    /// A DAC the catalog describes. A write lands as the HAL does it, then the engine's listener fires.
    private final class Device: OutputSampleRateControlling, @unchecked Sendable {
        let catalog: Catalog
        let monitor: Monitor
        /// Test-only: read and written while the other side waits.
        nonisolated(unsafe) var writes: [Double] = []
        nonisolated(unsafe) var refuse = false
        /// Where the device goes, unreported, before a write that still ends in an error.
        nonisolated(unsafe) var movesThenErrors: Double?
        /// Where the device ends instead of the rate asked for, without an error.
        nonisolated(unsafe) var landsOn: Double?
        nonisolated(unsafe) var listenerFires = true
        /// Runs on the main actor at the moment of the write.
        nonisolated(unsafe) var atWrite: (@MainActor () -> Void)?
        nonisolated(unsafe) var handlers: [@Sendable () -> Void] = []
        init(_ catalog: Catalog, _ monitor: Monitor) { self.catalog = catalog; self.monitor = monitor }

        private func onMain<T: Sendable>(_ body: @MainActor @Sendable () throws -> T) rethrows -> T {
            if Thread.isMainThread { return try MainActor.assumeIsolated(body) }
            return try DispatchQueue.main.sync { try MainActor.assumeIsolated(body) }
        }
        func availableRates(deviceID: AudioDeviceID) throws -> [Double] {
            onMain { OutputSampleRateList.rates(from: device(deviceID)?.availableSampleRateRanges ?? []) }
        }
        func nominalRate(deviceID: AudioDeviceID) throws -> Double { onMain { device(deviceID)?.nominalSampleRate ?? 0 } }
        func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {
            try onMain {
                writes.append(rate)
                atWrite?()
                if let moved = movesThenErrors {
                    catalog.devices[0] = catalog.devices[0].runningAt(moved)
                    throw OutputSampleRateError.coreAudio(operation: "set the output sample rate", status: -1)
                }
                if refuse { throw OutputSampleRateError.notApplied(requested: rate, actual: device(deviceID)?.nominalSampleRate ?? 0) }
                change(to: landsOn ?? rate, deviceID: deviceID)
            }
        }
        func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? {
            handlers.append(handler)
            return OutputSampleRateObservation {}
        }
        @MainActor func change(to rate: Double, deviceID: AudioDeviceID = 41) {
            guard let i = catalog.devices.firstIndex(where: { $0.deviceID == deviceID }) else { return }
            catalog.devices[i] = catalog.devices[i].runningAt(rate)
            handlers.forEach { $0() }
            if listenerFires, monitor.monitored == deviceID { monitor.onSelectedOutputSampleRateChanged?() }
        }
        @MainActor private func device(_ id: AudioDeviceID) -> AudioOutputDevice? { catalog.devices.first { $0.deviceID == id } }
    }

    private final class Monitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        var monitored: AudioDeviceID?
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws { monitored = deviceID }
        func removeSelectedOutputSampleRateMonitor() { monitored = nil }
        func stop() {}
    }

    nonisolated private static func discrete(_ rates: [Double]) -> [AudioSampleRateRange] {
        rates.map { AudioSampleRateRange(minimum: $0, maximum: $0) }
    }
    nonisolated private static let allTen = discrete(OutputSampleRateList.standardRates + [705_600, 768_000])

    private static func dac(_ rate: Double, ranges: [AudioSampleRateRange] = allTen, id: AudioDeviceID = 41, uid: String = "dac") -> AudioOutputDevice {
        AudioOutputDevice(deviceID: id, uid: uid, name: "DAC \(uid)", nominalSampleRate: rate, availableSampleRateRanges: ranges, outputChannelCount: 2)
    }

    @MainActor
    private struct Rig {
        let engine: AudioIOEngine, device: Device, monitor: Monitor, catalog: Catalog
        @MainActor func change(_ rate: Double) async -> String? {
            do { try await engine.changeOutputDeviceRate(rate, deviceID: 41, controller: device); return nil } catch { return error.localizedDescription }
        }
    }

    private func makeRig(_ rate: Double, ranges: [AudioSampleRateRange] = allTen, others: [AudioOutputDevice] = [],
                         store: (any MasterVolumePersisting)? = nil) throws -> Rig {
        let catalog = Catalog([Self.dac(rate, ranges: ranges)] + others), monitor = Monitor()
        let engine = AudioIOEngine(deviceCatalog: catalog, eventMonitor: monitor, masterVolumeStore: store)
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        return Rig(engine: engine, device: Device(catalog, monitor), monitor: monitor, catalog: catalog)
    }

    /// Makes production start and rebuild work without hardware: a routed stereo setup whose session is the testing one.
    private func routed(_ rig: Rig) throws -> () -> Int {
        try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 0), PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 1)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 2), PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 3)])],
            crossoverHz: [2_000])!)
        final class Count { var n = 0 }
        let count = Count(), driver = FakeSatelliteDriver()
        rig.engine.transport.routedSessionFactoryForTesting = { request in
            count.n += 1
            let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = descriptions.withUnsafeBufferPointer {
                N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            let session = try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: driver)
            session.setOutputSilenced(request.outputSilenced)  // the production factory passes it to the initializer
            return session
        }
        return { count.n }
    }

    private static func fourChannel(_ rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(deviceID: 41, uid: "dac", name: "DAC dac", nominalSampleRate: rate, availableSampleRateRanges: allTen, outputChannelCount: 4)
    }

    private func finish(_ rig: Rig) {
        rig.engine.stop(cause: .stop)
        rig.engine.transport.routedSessionFactoryForTesting = nil
    }

    private func until(_ what: String, timeout: Double = 4, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    /// Waits until the page itself shows something. An async test holds the main queue, so whatever a view or model hands to
    /// that queue does not run inside `HostedPage.settle`'s nested run loop and the page can be one step behind. Awaiting
    /// between looks lets it through.
    private func until(_ page: HostedPage, _ what: String, _ done: () -> Bool) async {
        await until(what) {
            page.hosting.layoutSubtreeIfNeeded()
            return done()
        }
    }

    // MARK: The rates offered and the warning

    func testTheEightRatesAreOfferedAndTheTwoAboveAreListedUnsupportedWithTheReason() {
        for current in Self.rates {
            let model = OutputRateChoiceModel.make(device: Self.dac(current), rates: OutputSampleRateList.rates(from: Self.allTen), current: current)
            XCTAssertEqual(model.pickerRates, Self.rates, "\(current)")
            XCTAssertEqual(model.unsupportedNote, "Not supported: 705.6 kHz and 768 kHz. Notch Sixty's processing runs up to 384 kHz.")
            XCTAssertNil(model.warning)
            XCTAssertTrue(model.switchRates.isEmpty)
            XCTAssertNil(model.companionNote)
        }
        let wide = [AudioSampleRateRange(minimum: 8_000, maximum: 768_000)]
        XCTAssertEqual(OutputRateChoiceModel.unsupportedRates(ranges: wide, current: nil), [705_600, 768_000])
        XCTAssertEqual(OutputRateChoiceModel.unsupportedRates(ranges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], current: 48_000), [])
    }

    func testADeviceAboveTheMaximumIsOfferedTheRateOfItsFamilyFirst() {
        func model(_ current: Double, _ ranges: [Double]) -> OutputRateChoiceModel {
            OutputRateChoiceModel.make(device: Self.dac(current, ranges: Self.discrete(ranges)),
                                       rates: OutputSampleRateList.rates(from: Self.discrete(ranges)), current: current)
        }
        let all = Self.rates + [705_600, 768_000]
        XCTAssertEqual(model(768_000, all).switchRates, [384_000, 352_800])
        XCTAssertEqual(model(705_600, all).switchRates, [352_800, 384_000])
        XCTAssertEqual(model(768_000, [96_000, 192_000, 768_000]).switchRates, [192_000], "the highest it has")
        let none = model(768_000, [768_000])
        XCTAssertTrue(none.switchRates.isEmpty)
        XCTAssertTrue(none.warning?.contains("No rate this setup can use") == true)
        XCTAssertEqual(model(768_000, all).pickerRates, Self.rates + [768_000], "the picker shows where the device really is")
        XCTAssertEqual(OutputRateChoiceModel.pickerLabel(768_000), "768 kHz (not supported)")
    }

    func testRatesAnotherDeviceOfTheSetupCannotRunAreLeftOutAndNamed() {
        let sub = Self.dac(48_000, ranges: Self.discrete([44_100, 48_000, 96_000]), id: 42, uid: "sub")
        let model = OutputRateChoiceModel.make(
            device: Self.dac(48_000), rates: [44_100, 48_000, 96_000, 192_000], current: 48_000, companions: [sub], followsPlayerRate: true)
        XCTAssertEqual(model.pickerRates, [44_100, 48_000, 96_000])
        XCTAssertEqual(model.companionNote, "Not available in this setup: 192 kHz. DAC sub does not offer it.")
        XCTAssertTrue(model.pickerHelp.hasSuffix("Automatic rate following is on, so a player can change this rate again."), model.pickerHelp)
    }

    func testTheEngineNamesEveryDeviceThatMustShareTheRateAndRefusesOneItLacks() async throws {
        let rig = try makeRig(48_000, others: [Self.dac(48_000, id: 42, uid: "sub"), Self.dac(48_000, id: 43, uid: "unused")])
        XCTAssertTrue(rig.engine.outputRateCompanions.isEmpty)
        try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 0), PhysicalOutputEndpoint(deviceUID: "sub", channelIndex: 0)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 1), PhysicalOutputEndpoint(deviceUID: "sub", channelIndex: 1)])],
            crossoverHz: [2_000])!)
        XCTAssertEqual(rig.engine.outputRateCompanions.map(\.uid), ["sub"])
        rig.catalog.devices[1] = Self.dac(48_000, ranges: Self.discrete([48_000, 96_000]), id: 42, uid: "sub")
        _ = try rig.engine.refreshOutputDevices()
        let refusal = await rig.change(192_000)  // the engine refuses it too, whoever asks
        XCTAssertEqual(refusal, "DAC sub plays in this setup and does not offer 192 kHz. The sample rate was not changed.")
        XCTAssertTrue(rig.device.writes.isEmpty)

        // The rate the device is already at needs no write, so another device's limits do not block it.
        rig.device.change(to: 192_000)
        let same = await rig.change(192_000)
        XCTAssertNil(same)
        XCTAssertTrue(rig.device.writes.isEmpty)
    }

    // MARK: The model never writes an unsupported rate

    func testAnUnsupportedRateIsNeverWritten() async throws {
        let rig = try makeRig(48_000)
        XCTAssertEqual(NominalSampleRateWriter.write(768_000, to: 0), kAudioHardwareUnsupportedOperationError, "the one writer refuses it for everyone")
        XCTAssertThrowsError(try CoreAudioOutputSampleRateController().setNominalRate(705_600, deviceID: 0)) {
            XCTAssertEqual($0 as? OutputSampleRateError, .aboveSupportedMaximum(705_600))
        }
        let model = OutputSampleRatePickerModel(controller: rig.device)
        model.bind(deviceID: 41)
        model.choose(768_000)
        XCTAssertFalse(model.isSetting)
        let refusal = await rig.change(768_000)
        XCTAssertEqual(refusal, "768 kHz is not supported. Notch Sixty runs up to 384 kHz.")
        XCTAssertTrue(rig.device.writes.isEmpty)
    }

    // MARK: Stopped

    func testAStoppedChangeWritesOnceAndTheDashboardFollowsAtEveryRate() async throws {
        for rate in Self.rates {
            let rig = try makeRig(rate == 48_000 ? 96_000 : 48_000)
            let failure = await rig.change(rate)
            XCTAssertNil(failure)
            XCTAssertEqual(rig.device.writes, [rate])
            XCTAssertEqual(rig.engine.lifecycleState, .idle, "nothing starts")
            let product = ProductController(audioEngine: rig.engine)
            let inputs = DashboardInputs.make(
                engine: rig.engine, profiles: product.profiles, history: SessionEventHistory(store: nil), telemetry: DashboardTelemetry(),
                failsafeMessage: nil, usesDecibels: true)
            XCTAssertEqual(inputs.sampleRate, rate, "the Dashboard shows the new rate")
        }
    }

    func testARefusedStoppedChangeLeavesTheRate() async throws {
        let rig = try makeRig(48_000)
        rig.device.refuse = true
        let failure = await rig.change(192_000)
        XCTAssertEqual(failure, "The output stayed at 48 kHz when 192 kHz was requested.")
        XCTAssertEqual(rig.device.writes, [192_000], "one write, no retry and no other rate")
        XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, 48_000)
    }

    func testAnotherDeviceOrASecondChangeInFlightIsRefused() async throws {
        let rig = try makeRig(48_000)
        await XCTAssertThrowsErrorAsync { try await rig.engine.changeOutputDeviceRate(96_000, deviceID: 99, controller: rig.device) }
        let first = Task { await rig.change(96_000) }
        await until("first in flight") { rig.engine.recovery.userRateChangeInFlight || !rig.device.writes.isEmpty }
        if rig.engine.recovery.userRateChangeInFlight {
            let second = await rig.change(192_000)
            XCTAssertNotNil(second)
        }
        _ = await first.value
        XCTAssertEqual(rig.device.writes, [96_000])
        XCTAssertFalse(rig.engine.recovery.userRateChangeInFlight)
    }

    // MARK: Above 384 kHz

    /// What the app does today on a 705.6 or 768 kHz device: Start is refused with the reason and nothing changes the rate. The
    /// offer then brings the device down and settles the engine, without starting it.
    func testAStartAboveTheMaximumIsRefusedAndTheOfferClearsIt() async throws {
        for (high, target) in [(768_000.0, 384_000.0), (705_600, 352_800)] {
            let rig = try makeRig(high)
            XCTAssertThrowsError(try rig.engine.start())
            XCTAssertEqual(rig.engine.lifecycleState, .failed)
            XCTAssertTrue(rig.engine.lastErrorDescription?.contains("supports rates up to 384000 Hz") == true, rig.engine.lastErrorDescription ?? "")
            XCTAssertTrue(rig.device.writes.isEmpty, "the app never changes the rate itself")
            let failure = await rig.change(target)
            XCTAssertNil(failure)
            XCTAssertEqual(rig.device.writes, [target])
            XCTAssertEqual(rig.engine.lifecycleState, .idle, "ready to start, not started")
            XCTAssertNil(rig.engine.lastErrorDescription)
            XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, target)
        }
    }

    func testAnotherFailureIsNotClearedByARateChange() async throws {
        let rig = try makeRig(48_000)
        rig.engine.forceFailedState(OutputSampleRateError.busy)
        let before = rig.engine.lastErrorDescription
        rig.device.change(to: 96_000)
        rig.engine.followStoppedDeviceRate(96_000)
        XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, 96_000)
        XCTAssertEqual(rig.engine.lastErrorDescription, before)
    }

    // MARK: Playing

    /// The change goes through the live rate-change path at every rate: silent before the one write, rebuilt once by the
    /// listener, and the new session plays.
    func testAPlayingChangeFadesWritesOnceAndRebuildsThroughTheListenerAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            let start = rate == 48_000 ? 96_000.0 : 48_000.0
            let rig = try makeRig(start)
            rig.catalog.devices = [Self.fourChannel(start)]
            _ = try rig.engine.refreshOutputDevices()
            let builds = try routed(rig)
            try rig.engine.start()
            defer { finish(rig) }
            let old = try XCTUnwrap(rig.engine.nChannelTransportSession)
            XCTAssertFalse(old.outputSilenced)
            var silentAtWrite = false
            rig.device.atWrite = { silentAtWrite = old.outputSilenced }
            let failure = await rig.change(rate)
            XCTAssertNil(failure)
            await until("rebuilt at \(rate)") { builds() == 2 && rig.engine.lifecycleState == .running }
            XCTAssertTrue(silentAtWrite, "faded before the write at \(rate)")
            XCTAssertEqual(rig.device.writes, [rate])
            XCTAssertEqual(rig.engine.sampleRateChangesHandled, 1, "the live rate-change path at \(rate)")
            XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, rate)
            let new = try XCTUnwrap(rig.engine.nChannelTransportSession)
            XCTAssertFalse(new === old)
            XCTAssertFalse(new.outputSilenced, "the new session plays at \(rate)")
        }
    }

    func testAPlayingRefusalLeavesTheSessionPlayingAtItsRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try makeRig(48_000)
        rig.catalog.devices = [Self.fourChannel(48_000)]
        _ = try rig.engine.refreshOutputDevices()
        let builds = try routed(rig)
        try rig.engine.start()
        defer { finish(rig) }
        rig.device.refuse = true
        let failure = await rig.change(192_000)
        XCTAssertNotNil(failure)
        XCTAssertEqual(rig.device.writes, [192_000])
        XCTAssertEqual(builds(), 1, "no rebuild")
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
    }

    func testAMissedListenerRebuildsRatherThanPlayTheOldRatesFilters() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try makeRig(48_000)
        rig.catalog.devices = [Self.fourChannel(48_000)]
        _ = try rig.engine.refreshOutputDevices()
        let builds = try routed(rig)
        try rig.engine.start()
        let old = try XCTUnwrap(rig.engine.nChannelTransportSession)
        defer { finish(rig) }
        rig.device.listenerFires = false
        let failure = await rig.change(96_000)
        XCTAssertNil(failure)
        XCTAssertTrue(old.outputSilenced, "never heard at the new rate")
        await until("rebuilt") { builds() == 2 && rig.engine.lifecycleState == .running }
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
        XCTAssertEqual(rig.device.writes, [96_000])
    }

    private func playing(_ rate: Double = 48_000) throws -> (Rig, () -> Int) {
        let rig = try makeRig(rate)
        rig.catalog.devices = [Self.fourChannel(rate)]
        _ = try rig.engine.refreshOutputDevices()
        let builds = try routed(rig)
        try rig.engine.start()
        return (rig, builds)
    }

    func testStopSleepUnplugOrARebuildDuringTheFadeEndsTheChangeWithoutAWrite() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let interruptions: [(String, @MainActor (Rig) throws -> Void)] = [
            ("stop", { $0.engine.stop(cause: .stop) }),
            ("stop and start", { $0.engine.stop(cause: .stop); try $0.engine.start() }),
            ("sleep", { $0.monitor.onWillSleep?() }),
            ("rebuild", { $0.engine.scheduleSampleRateReconfiguration(settleDelay: 0.01) }),
            ("unplug", { $0.catalog.devices = []; $0.monitor.onDeviceListChanged?() }),
        ]
        for (name, interrupt) in interruptions {
            let (rig, _) = try playing()
            let change = Task { await rig.change(96_000) }
            await until("\(name): fading") { rig.engine.nChannelTransportSession?.outputSilenced == true }
            try interrupt(rig)
            let failure = await change.value
            XCTAssertNotNil(failure, name)
            XCTAssertTrue(rig.device.writes.isEmpty, name)
            XCTAssertNotEqual(rig.engine.nChannelTransportSession?.outputSilenced, true, "\(name): nothing left silent")
            XCTAssertFalse(rig.engine.recovery.userRateChangeInFlight, name)
            finish(rig)
        }
    }

    func testProcessingSwitchedOffDuringTheFadeStaysSilentAndOnDuringTheWriteWaitsForTheRebuild() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { rig.engine.endProcessingOffHold(); finish(rig) }
        rig.engine.transport.processingOffHoldAllowed = true
        rig.device.atWrite = { XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, true) }
        let change = Task { await rig.change(96_000) }
        await until("fading") { rig.engine.nChannelTransportSession?.outputSilenced == true }
        rig.engine.switchProcessingOff()
        let failure = await change.value
        XCTAssertNil(failure)
        await until("rebuilt silent") { builds() == 2 && rig.engine.isRunningSilentWhileOff }
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, true)

        rig.device.atWrite = {
            XCTAssertEqual(try? rig.engine.resumeFromProcessingOffHold(), true)
            XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, true, "silent until the change is over")
        }
        let second = await rig.change(192_000)
        XCTAssertNil(second)
        await until("rebuilt playing") { builds() == 3 && rig.engine.lifecycleState == .running }
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
        XCTAssertEqual(rig.device.writes, [96_000, 192_000])
    }

    /// A session built during the write and switched on before it ends must not stay silent.
    func testASessionReplacedOrStartedDuringARefusedWriteIsNotLeftSilent() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for startsHeld in [true, false] {
            let (rig, _) = try playing()
            let engine = rig.engine
            engine.transport.processingOffHoldAllowed = true
            if startsHeld { engine.switchProcessingOff() } else { engine.stop(cause: .stop) }
            let old = engine.nChannelTransportSession
            rig.device.refuse = true
            rig.device.atWrite = {
                if startsHeld { engine.stop() }
                XCTAssertEqual(try? engine.startSilentWhileOff(), true)
                XCTAssertFalse(engine.nChannelTransportSession === old)
                XCTAssertEqual(try? engine.resumeFromProcessingOffHold(), true)
            }
            let failure = await rig.change(96_000)
            XCTAssertNotNil(failure)
            XCTAssertEqual(engine.lifecycleState, .running)
            XCTAssertEqual(engine.nChannelTransportSession?.outputSilenced, false, "held first: \(startsHeld)")
            finish(rig)
        }
    }

    func testASessionStartedDuringAnAcceptedWritePlaysAtTheNewRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, _) = try playing()
        defer { finish(rig) }
        let engine = rig.engine
        engine.stop(cause: .stop)
        engine.transport.processingOffHoldAllowed = true
        rig.device.atWrite = {
            XCTAssertEqual(try? engine.startSilentWhileOff(), true)
            XCTAssertEqual(try? engine.resumeFromProcessingOffHold(), true)
        }
        let failure = await rig.change(96_000)
        XCTAssertNil(failure)
        await until("rebuilt") { engine.lifecycleState == .running && engine.selectedOutputDevice?.nominalSampleRate == 96_000 }
        XCTAssertEqual(engine.nChannelTransportSession?.outputSilenced, false)
        XCTAssertEqual(rig.device.writes, [96_000])
    }

    func testAPlayingChangeDisarmsLiveTreatmentAndLeavesItDisarmedAfterARefusal() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, _) = try playing()
        defer { finish(rig) }
        // The observer is what the Quiet Zone and MIMO arm switches disarm on; the generation is what revokes their targets.
        final class Causes { var all: [TransportTeardownCause] = [] }
        let causes = Causes(), generation = rig.engine.transport.liveTreatmentGeneration
        rig.engine.addTransportTeardownObserver { causes.all.append($0) }
        rig.device.refuse = true
        var atWrite = 0
        rig.device.atWrite = { atWrite = causes.all.count }
        _ = await rig.change(96_000)
        XCTAssertEqual(atWrite, 1, "disarmed before the write")
        XCTAssertEqual(causes.all, [.reconfiguration, .reconfiguration], "and again before the sound returns")
        XCTAssertNotEqual(rig.engine.transport.liveTreatmentGeneration, generation)
    }

    /// Rendered: the bridge's output is silent when the rate is written, and back at its level after a refusal.
    func testTheRenderedOutputIsSilentAtTheWriteAndReturnsAfterARefusalAtEveryRate() async throws {
        for rate in Self.rates {
            let rig = try makeRig(rate)
            let session = try CoreAudioTransportSession(testingSelectedOutput: Self.dac(rate), sampleRate: rate)
            XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)))
            let bridge = try XCTUnwrap(session.bridgeForTesting)
            N60RealtimeAudioBridgeSetOutputGain(bridge, 1)
            N60RealtimeAudioBridgeConfigureOutputGate(bridge, 0, 0)
            try rig.engine.installTestingStereoSession(session)
            session.markIOStartedForTesting()
            defer { session.stop(fadeOut: false); rig.engine.stop() }
            let settle = Int(rate * 0.2 / 256) + 8, tone = Tone(rate: rate)
            XCTAssertEqual(tone.render(bridge, blocks: settle), 0.4, accuracy: 0.02, "playing at \(rate)")
            rig.device.refuse = true
            var atWrite: Float = -1
            // The callbacks of the pause before the write, then the block playing as it happens.
            rig.device.atWrite = { atWrite = tone.render(bridge, blocks: Int(rate * AudioIOEngine.userRateChangeFadeSeconds / 256)) }
            let failure = await rig.change(rate == 48_000 ? 96_000 : 48_000)
            XCTAssertNotNil(failure)
            XCTAssertEqual(atWrite, 0, "silent at the write at \(rate)")
            XCTAssertEqual(tone.render(bridge, blocks: settle), 0.4, accuracy: 0.02, "back at \(rate)")
        }
    }

    func testProcessingOffStaysSilentThroughARateChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try makeRig(48_000)
        rig.catalog.devices = [Self.fourChannel(48_000)]
        _ = try rig.engine.refreshOutputDevices()
        let builds = try routed(rig)
        try rig.engine.start()
        defer { rig.engine.endProcessingOffHold(); finish(rig) }
        rig.engine.transport.processingOffHoldAllowed = true
        rig.engine.switchProcessingOff()
        let failure = await rig.change(96_000)
        XCTAssertNil(failure)
        await until("rebuilt") { builds() == 2 && rig.engine.isRunningSilentWhileOff }
        XCTAssertEqual(rig.engine.lifecycleState, .idle)
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, true, "processing off stays silent")
    }

    /// E30 S5: the maximum level still holds after the rebuild.
    func testTheMaximumLevelHoldsAcrossAPlayingChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let suite = testSuiteName("DashboardOutputRateTests.\(UUID().uuidString)")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let rig = try makeRig(48_000, store: UserDefaultsMasterVolumeStore(defaults: defaults))
        rig.catalog.devices = [Self.fourChannel(48_000)]
        _ = try rig.engine.refreshOutputDevices()
        rig.engine.volumeSafety.isEnabled = true
        try rig.engine.setVolumeLimit(-20)
        try rig.engine.setMasterVolumeLevel(1)
        let builds = try routed(rig)
        try rig.engine.start()
        defer { finish(rig) }
        let before = rig.engine.currentMasterSoftwareGain
        XCTAssertLessThanOrEqual(before, 0.1001)
        let failure = await rig.change(192_000)
        XCTAssertNil(failure)
        await until("rebuilt") { builds() == 2 && rig.engine.lifecycleState == .running }
        XCTAssertEqual(rig.engine.currentMasterSoftwareGain, before)
        XCTAssertEqual(rig.engine.volumeSafety.limitDB, -20)
    }

    // MARK: A change nobody reported (G34, G36)

    /// The device moves, the write still ends in an error, and no notification comes.
    func testAnErrorAfterTheDeviceMovedRebuildsAtItsRealRateAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            let (rig, builds) = try playing(rate == 48_000 ? 96_000 : 48_000)
            let old = try XCTUnwrap(rig.engine.nChannelTransportSession)
            rig.device.movesThenErrors = rate
            let failure = await rig.change(rate)
            XCTAssertNotNil(failure)
            XCTAssertTrue(old.outputSilenced, "the old filters are never heard at \(rate)")
            await until("rebuilt at \(rate)") { builds() == 2 && rig.engine.lifecycleState == .running }
            XCTAssertEqual(rig.engine.recovery.builtRates[41], rate)
            XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
            XCTAssertEqual(rig.device.writes, [rate])
            finish(rig)
        }
    }

    func testAnErrorThatLeavesTheDeviceAtAThirdRateRebuildsThere() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { finish(rig) }
        rig.device.movesThenErrors = 44_100
        let failure = await rig.change(96_000)
        XCTAssertNotNil(failure)
        await until("rebuilt") { builds() == 2 && rig.engine.lifecycleState == .running }
        XCTAssertEqual(rig.engine.recovery.builtRates[41], 44_100)
    }

    func testChoosingTheDevicesOwnRateRebuildsASessionBuiltForAnotherRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            let (rig, builds) = try playing(rate == 48_000 ? 96_000 : 48_000)
            rig.device.listenerFires = false
            rig.device.change(to: rate)
            XCTAssertEqual(builds(), 1)
            let model = OutputSampleRatePickerModel(controller: rig.device)
            model.route = rig.engine.userRateRoute
            model.bind(deviceID: 41)
            XCTAssertEqual(model.current, rate)
            model.choose(rate)
            await until("rebuilt at \(rate)") { builds() == 2 && rig.engine.lifecycleState == .running && !model.isSetting }
            XCTAssertEqual(rig.engine.recovery.builtRates[41], rate)
            XCTAssertTrue(rig.device.writes.isEmpty, "nothing to write")
            XCTAssertNil(model.error)
            finish(rig)
        }
    }

    func testChoosingTheRateTheSessionPlaysAtChangesNothing() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { finish(rig) }
        let failure = await rig.change(48_000)
        XCTAssertNil(failure)
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertEqual(builds(), 1)
        XCTAssertTrue(rig.device.writes.isEmpty)
    }

    func testAnUnreportedThirdRateAfterAnAcceptedWriteRebuildsThere() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { finish(rig) }
        rig.device.listenerFires = false
        rig.device.landsOn = 88_200
        let failure = await rig.change(96_000)
        XCTAssertNil(failure)
        await until("rebuilt") { builds() == 2 && rig.engine.lifecycleState == .running }
        XCTAssertEqual(rig.engine.recovery.builtRates[41], 88_200)
    }

    func testAReportedThirdRateIsRebuiltOnce() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { finish(rig) }
        rig.device.landsOn = 88_200
        let failure = await rig.change(96_000)
        XCTAssertNil(failure)
        await until("rebuilt") { builds() == 2 && rig.engine.lifecycleState == .running }
        try? await Task.sleep(for: .seconds(AudioIOEngine.userRateChangeRebuildWaitSeconds + 0.3))
        XCTAssertEqual(builds(), 2, "no second rebuild")
        XCTAssertEqual(rig.engine.lifecycleState, .running)
    }

    func testACancelledChangeWritesNothingAndPlaysOn() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { finish(rig) }
        let change = Task { await rig.change(96_000) }
        await until("fading") { rig.engine.nChannelTransportSession?.outputSilenced == true }
        change.cancel()
        let failure = await change.value
        XCTAssertNotNil(failure)
        XCTAssertTrue(rig.device.writes.isEmpty)
        XCTAssertEqual(builds(), 1)
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
    }

    func testASessionStartedDuringAnUnreportedChangeIsSilentUntilItIsRebuilt() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for playsFirst in [true, false] {
            let (rig, _) = try playing()
            let old = rig.engine.nChannelTransportSession
            if !playsFirst { rig.engine.stop(cause: .stop) }
            rig.device.listenerFires = false
            rig.device.atWrite = {
                rig.engine.stop(cause: .stop)
                do { try rig.engine.start() } catch { XCTFail("\(error)") }  // the list still says 48 kHz
            }
            let change = Task { await rig.change(96_000) }
            await until("silent while it waits, played first: \(playsFirst)") {
                guard let now = rig.engine.nChannelTransportSession, now !== old else { return false }
                return now.outputSilenced
            }
            XCTAssertEqual(rig.engine.recovery.builtRates[41], 48_000)
            let failure = await change.value
            XCTAssertNil(failure)
            await until("rebuilt") { rig.engine.recovery.builtRates[41] == 96_000 && rig.engine.lifecycleState == .running }
            XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
            finish(rig)
        }
    }

    func testClearingARefusedStartIsNotCountedAsAUserStop() async throws {
        let rig = try makeRig(768_000)
        XCTAssertThrowsError(try rig.engine.start())
        let before = rig.engine.transport.userStops
        let failure = await rig.change(384_000)
        XCTAssertNil(failure)
        XCTAssertEqual(rig.engine.lifecycleState, .idle)
        XCTAssertEqual(rig.engine.transport.userStops, before)
    }

    // MARK: A measurement or test signal is using the output (G30), a setup change is being applied (G35)

    private static let refusedInUse = OutputSampleRateError.outputInUse.localizedDescription
    private static let refusedSetup = OutputSampleRateError.setupChanging.localizedDescription

    func testARateChangeIsRefusedWhileAMeasurementUsesTheOutputAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            let start = rate == 48_000 ? 96_000.0 : 48_000
            let (rig, builds) = try playing(start)
            defer { finish(rig) }
            let session = try XCTUnwrap(rig.engine.nChannelTransportSession)
            let measuring = try OutputDeviceUse.shared.beginMeasurement([41, 900_001])
            let refusal = await rig.change(rate)
            XCTAssertEqual(refusal, Self.refusedInUse, "\(rate)")
            XCTAssertTrue(refusal?.contains("was not changed") == true, "says what happened")
            XCTAssertTrue(rig.device.writes.isEmpty, "\(rate)")
            XCTAssertEqual(builds(), 1)
            XCTAssertFalse(session.outputSilenced, "not even faded")
            measuring.release()
            measuring.release()  // twice is once
            let after = await rig.change(rate)
            XCTAssertNil(after, "\(rate)")
            XCTAssertEqual(rig.device.writes, [rate])
            await until("rebuilt") { builds() == 2 && rig.engine.lifecycleState == .running }
        }
    }

    func testAMeasurementOnADeviceThatSharesTheRateRefusesItToo() async throws {
        let rig = try makeRig(48_000, others: [Self.dac(48_000, id: 42, uid: "sub"), Self.dac(48_000, id: 43, uid: "unused")])
        try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 0), PhysicalOutputEndpoint(deviceUID: "sub", channelIndex: 0)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 1), PhysicalOutputEndpoint(deviceUID: "sub", channelIndex: 1)])],
            crossoverHz: [2_000])!)
        let unused = try OutputDeviceUse.shared.beginMeasurement([43])
        defer { unused.release() }
        let sub = try OutputDeviceUse.shared.beginMeasurement([42])
        let refusal = await rig.change(96_000)
        XCTAssertEqual(refusal, Self.refusedInUse)
        sub.release()
        let after = await rig.change(96_000)
        XCTAssertNil(after, "a device outside the setup does not matter")
    }

    /// The other way round: the measurement does not open, and both transports ask before they touch a device.
    func testNoMeasurementStartsOnADeviceWhoseRateIsBeingChanged() async throws {
        let rig = try makeRig(48_000)
        let program = try Self.program(rate: 48_000)
        let mic = AudioInputDevice(deviceID: 900_002, uid: "mic", name: "Mic", nominalSampleRate: 48_000, availableSampleRateRanges: Self.allTen)
        func openRoom(_ output: AudioOutputDevice) throws {
            try RoomCorrectionCalibrationTransport(
                output: output, input: mic, inputChannelIndex: 0,
                plan: RoomCorrectionMeasurementPlan(program: program, settlingSeconds: 0.01)).cancel()
        }
        func openLab(_ output: AudioOutputDevice) throws {
            try MultichannelCalibrationTransport(
                routePlan: Self.plan(output.uid), availableOutputs: [output], input: mic, inputChannelIndex: 0,
                program: program, physicalOutputChannelIndex: 0).cancel()
        }
        var refusals: [OutputSampleRateError?] = []
        rig.device.atWrite = {
            for open in [openRoom, openLab] {
                do { try open(Self.dac(48_000)); refusals.append(nil) } catch { refusals.append(error as? OutputSampleRateError) }
            }
        }
        let failure = await rig.change(96_000)
        XCTAssertNil(failure)
        XCTAssertEqual(refusals, [.rateChanging, .rateChanging])
        XCTAssertEqual(rig.device.writes, [96_000], "the change itself went on")

        // A transport that could not open its (missing) device lets go of it again.
        for open in [openRoom, openLab] {
            XCTAssertThrowsError(try open(Self.dac(48_000, id: 900_003, uid: "gone"))) { XCTAssertNotEqual($0 as? OutputSampleRateError, .rateChanging) }
            XCTAssertNoThrow(try OutputDeviceUse.shared.beginRateChange([900_002, 900_003]).release())
        }
    }

    private static func program(rate: Double) throws -> RoomCorrectionSweepProgram {
        try RoomCorrectionSweepGenerator().makeProgram(settings: RoomCorrectionSweepSettings(
            sampleRate: rate, startFrequencyHz: 100, endFrequencyHz: 10_000, durationSeconds: 0.05, levelDBFS: -30,
            leadInSeconds: 0.01, tailSeconds: 0.02, fadeSeconds: 0))
    }

    private static func plan(_ uid: String) -> LiveNChannelOutputRoutePlan {
        LiveNChannelOutputRoutePlan(
            programLayout: .stereo, orderedDeviceUIDs: [uid], referenceDeviceUID: uid, physicalChannelCount: 2,
            programPhysicalChannels: [0, 1], subwooferPhysicalChannels: [], subwooferCount: 0, bassManagementEnabled: false,
            speakerCalibrations: [:], subwooferCalibrations: [])
    }

    func testEveryClaimIsCountedAndLettingGoOfOneReleasesIt() throws {
        let use = OutputDeviceUse()
        let first = try use.beginMeasurement([1, 2])
        var second: OutputDeviceUse.Claim? = try use.beginMeasurement([2, 3])
        XCTAssertNotNil(second)
        first.release()
        XCTAssertNoThrow(try use.beginRateChange([1]).release())
        XCTAssertThrowsError(try use.beginRateChange([1, 2])) { XCTAssertEqual($0 as? OutputSampleRateError, .outputInUse) }
        second = nil
        let change = try use.beginRateChange([2, 3])
        XCTAssertThrowsError(try use.beginMeasurement([3])) { XCTAssertEqual($0 as? OutputSampleRateError, .rateChanging) }
        XCTAssertNoThrow(try use.beginMeasurement([1]).release())
        change.release()
        XCTAssertNoThrow(try use.beginMeasurement([3]).release())
    }

    /// G47: an aggregate or Multi-Output Device and the devices inside it are one output.
    func testAClaimCoversTheDevicesInsideAnAggregateBothWays() throws {
        let use = OutputDeviceUse(members: { $0 == 9 ? [1, 2] : [] })
        for (measured, changed) in [(9, 1), (2, 9), (9, 9)] as [(AudioDeviceID, AudioDeviceID)] {
            let sweep = try use.beginMeasurement([measured])
            XCTAssertThrowsError(try use.beginRateChange([changed])) { XCTAssertEqual($0 as? OutputSampleRateError, .outputInUse) }
            XCTAssertNoThrow(try use.beginRateChange([3]).release())
            sweep.release()
            let change = try use.beginRateChange([changed])
            XCTAssertThrowsError(try use.beginMeasurement([measured])) { XCTAssertEqual($0 as? OutputSampleRateError, .rateChanging) }
            change.release()
            XCTAssertNoThrow(try use.beginMeasurement([measured]).release(), "nothing is left behind")
        }
    }

    /// The test signal is the engine's own (noise, sweep, moving-microphone take). One that starts during the fade counts too.
    func testARateChangeIsRefusedWhileTheTestSignalPlays() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { rig.engine.liveGenerator = nil; finish(rig) }
        let tone = AudioIOEngine.LiveGenerator(settings: SignalGeneratorSettings(), selection: .allProgram(includeLFE: false))
        rig.engine.liveGenerator = tone
        let refusal = await rig.change(96_000)
        XCTAssertEqual(refusal, Self.refusedInUse)
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)

        rig.engine.liveGenerator = nil
        let change = Task { await rig.change(96_000) }
        await until("fading") { rig.engine.nChannelTransportSession?.outputSilenced == true }
        rig.engine.liveGenerator = tone
        let late = await change.value
        XCTAssertEqual(late, Self.refusedInUse)
        XCTAssertTrue(rig.device.writes.isEmpty)
        XCTAssertEqual(builds(), 1)
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false, "and it is heard again")
        XCTAssertNoThrow(try OutputDeviceUse.shared.beginMeasurement([41]).release(), "nothing is left claimed")
    }

    func testARateChangeIsRefusedWhileASetupChangeIsApplied() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for plays in [true, false] {
            let (rig, _) = try playing()
            defer { rig.engine.transport.setupChangeRunning = false; finish(rig) }
            if !plays { rig.engine.stop(cause: .stop) }  // the commit has stopped playback and will start it again
            rig.engine.transport.setupChangeRunning = true
            let refusal = await rig.change(96_000)
            XCTAssertEqual(refusal, Self.refusedSetup, "playing: \(plays)")
            rig.engine.transport.setupChangeRunning = false
            guard plays else { continue }
            let change = Task { await rig.change(96_000) }
            await until("fading") { rig.engine.nChannelTransportSession?.outputSilenced == true }
            rig.engine.transport.setupChangeRunning = true
            let late = await change.value
            XCTAssertEqual(late, Self.refusedSetup)
            XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
            XCTAssertTrue(rig.device.writes.isEmpty)
        }
    }

    func testTheReasonOfARefusalIsShownInThePlaybackRow() async throws {
        let (_, model, page) = try await hostRow(48_000)
        let quiet = height(page)
        let measuring = try OutputDeviceUse.shared.beginMeasurement([41])
        model.choose(96_000)
        await until(page, "said") { height(page) > quiet + 5 }
        XCTAssertEqual(model.error, Self.refusedInUse)
        XCTAssertEqual(model.current, 48_000, "the picker shows the device's rate")
        measuring.release()
        model.choose(96_000)
        await until(page, "gone") { model.current == 96_000 && abs(height(page) - quiet) <= 1 }
    }

    // MARK: The device list after a stopped change (G31)

    /// A list read on another thread, held until `gate` opens.
    private final class SlowRead: @unchecked Sendable {
        let gate = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var reads: [Bool] = []
        nonisolated(unsafe) var result: Result<[AudioOutputDevice], OutputSampleRateError>
        init(_ devices: [AudioOutputDevice]) { result = .success(devices) }
        /// For each read, whether it ran on the main thread.
        var onMain: [Bool] { lock.withLock { reads } }
        func read() throws -> [AudioOutputDevice] {
            lock.withLock { reads.append(Thread.isMainThread) }
            _ = gate.wait(timeout: .now() + 10)
            return try result.get()
        }
    }

    func testAfterAStoppedChangeTheListIsReadOffTheMainThreadAndTheRateShowsAtOnceAtEveryRate() async throws {
        for rate in Self.rates {
            let rig = try makeRig(rate == 48_000 ? 96_000 : 48_000)
            let slow = SlowRead([Self.fourChannel(rate)])
            rig.catalog.backgroundRead = { try slow.read() }
            let failure = await rig.change(rate)
            XCTAssertNil(failure)
            XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, rate, "before the read is back")
            XCTAssertEqual(rig.engine.selectedOutputDevice?.outputChannelCount, 2)
            await until("reading") { !slow.onMain.isEmpty }
            XCTAssertEqual(slow.onMain, [false], "\(rate)")
            slow.gate.signal()
            await until("the channel count follows") { rig.engine.selectedOutputDevice?.outputChannelCount == 4 }
            XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, rate)
        }
    }

    /// A read that comes back late is dropped when the list was published meanwhile, playback started, or a newer read runs.
    func testAnOldReadNeverReplacesANewerListNorOneThatPlays() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try makeRig(48_000)
        rig.catalog.devices = [Self.fourChannel(48_000)]
        _ = try rig.engine.refreshOutputDevices()
        _ = try routed(rig)
        defer { finish(rig) }
        for starts in [false, true] {
            let slow = SlowRead([])  // an empty list would take the output away
            rig.catalog.backgroundRead = { try slow.read() }
            rig.device.change(to: starts ? 192_000 : 96_000)
            let read = try XCTUnwrap(rig.engine.followStoppedDeviceRate(starts ? 192_000 : 96_000))
            if starts { try rig.engine.start() } else {
                rig.catalog.devices.append(Self.dac(48_000, id: 42, uid: "new"))
                _ = try rig.engine.refreshOutputDevices()
            }
            slow.gate.signal()
            await read.value
            XCTAssertEqual(rig.engine.outputDevices.map(\.uid), ["dac", "new"], "starts: \(starts)")
        }
        XCTAssertEqual(rig.engine.recovery.builtRates[41], 192_000, "it started at the new rate")
    }

    func testTwoQuickStoppedChangesKeepTheNewestListAndAFailedReadIsSaid() async throws {
        let rig = try makeRig(48_000)
        let first = SlowRead([Self.dac(96_000, id: 41, uid: "stale")]), second = SlowRead([Self.fourChannel(192_000)])
        rig.catalog.backgroundRead = { try first.read() }
        let one = try XCTUnwrap(rig.engine.followStoppedDeviceRate(96_000))
        rig.catalog.backgroundRead = { try second.read() }
        let two = try XCTUnwrap(rig.engine.followStoppedDeviceRate(192_000))
        XCTAssertNil(rig.engine.followStoppedDeviceRate(192_000), "already there")
        first.gate.signal()
        second.gate.signal()
        await one.value
        await two.value
        XCTAssertEqual(rig.engine.outputDevices, [Self.fourChannel(192_000)])

        let failing = SlowRead([])
        failing.result = .failure(.busy)
        failing.gate.signal()
        rig.catalog.backgroundRead = { try failing.read() }
        await rig.engine.followStoppedDeviceRate(44_100)?.value
        XCTAssertEqual(rig.engine.lastErrorDescription, OutputSampleRateError.busy.localizedDescription)
        XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, 44_100, "the rate that is known stays")
    }

    func testTheCoreAudioCatalogCanBeReadInTheBackground() async throws {
        let read = try XCTUnwrap(CoreAudioOutputDeviceCatalog().backgroundRead)
        let there = await Task.detached { (try? read())?.map(\.uid) }.value
        XCTAssertEqual(there, (try? CoreAudioOutputDeviceCatalog().outputDevices())?.map(\.uid))
    }

    // MARK: Undo (G29)

    /// The model as the row sets it up, on a window's undo manager.
    private func undoable(_ rig: Rig) -> (OutputSampleRatePickerModel, UndoManager) {
        let model = OutputSampleRatePickerModel(controller: rig.device), undo = UndoManager()
        undo.groupsByEvent = false
        model.route = rig.engine.userRateRoute
        model.bind(deviceID: 41)
        model.attachUndo(undo)
        return (model, undo)
    }

    private func choose(_ rate: Double, _ model: OutputSampleRatePickerModel) async {
        model.choose(rate)
        await until("chosen \(rate)") { !model.isSetting }
    }

    func testAChosenRateIsUndoneAndRedoneThroughTheEngineAtEveryRate() async throws {
        for rate in Self.rates {
            let start = rate == 48_000 ? 96_000.0 : 48_000
            let rig = try makeRig(start)
            let (model, undo) = undoable(rig)
            XCTAssertFalse(undo.canUndo)
            await choose(rate, model)
            XCTAssertEqual(undo.undoActionName, "Sample Rate")
            undo.undo()
            await model.history.settle()
            XCTAssertEqual(model.current, start)
            XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, start, "\(rate)")
            XCTAssertTrue(undo.canRedo)
            undo.redo()
            await model.history.settle()
            XCTAssertEqual(rig.device.writes, [rate, start, rate])
            XCTAssertEqual(rig.engine.selectedOutputDevice?.nominalSampleRate, rate)
            XCTAssertTrue(undo.canUndo)
            XCTAssertEqual(rig.engine.lifecycleState, .idle, "an undo starts nothing")
        }
    }

    func testAnUndoWhilePlayingFadesAndRebuildsAsAChoiceDoes() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (rig, builds) = try playing()
        defer { finish(rig) }
        let (model, undo) = undoable(rig)
        await choose(96_000, model)
        await until("rebuilt") { builds() == 2 && rig.engine.lifecycleState == .running }
        let playing = try XCTUnwrap(rig.engine.nChannelTransportSession)
        var silentAtWrite = false
        rig.device.atWrite = { silentAtWrite = playing.outputSilenced }
        undo.undo()
        await model.history.settle()
        await until("rebuilt back") { builds() == 3 && rig.engine.lifecycleState == .running }
        XCTAssertTrue(silentAtWrite)
        XCTAssertEqual(rig.engine.recovery.builtRates[41], 48_000)
        XCTAssertEqual(rig.engine.nChannelTransportSession?.outputSilenced, false)
        XCTAssertTrue(undo.canRedo)
    }

    func testOnlyAChoiceMadeHereIsAStep() async throws {
        // A refused one is none.
        let rig = try makeRig(48_000)
        let (model, undo) = undoable(rig)
        rig.device.refuse = true
        await choose(96_000, model)
        XCTAssertFalse(undo.canUndo)
        // Nor is one from a rate that could not be chosen again.
        rig.device.refuse = false
        rig.device.change(to: 768_000)
        await until("followed") { model.current == 768_000 }
        await choose(384_000, model)
        XCTAssertEqual(rig.device.writes.last, 384_000)
        XCTAssertFalse(undo.canUndo, "768 kHz is not supported")
        // A change made elsewhere ends the history: the step would go back to a rate the device left long ago.
        await choose(96_000, model)
        XCTAssertTrue(undo.canUndo)
        rig.device.change(to: 44_100)
        await until("followed") { model.current == 44_100 }
        XCTAssertFalse(undo.canUndo)
        // So does another output.
        await choose(96_000, model)
        XCTAssertTrue(undo.canUndo)
        model.bind(deviceID: 42)
        XCTAssertFalse(undo.canUndo)
    }

    func testARefusedUndoSaysWhyAndLeavesTheRate() async throws {
        let rig = try makeRig(48_000)
        let (model, undo) = undoable(rig)
        await choose(96_000, model)
        let measuring = try OutputDeviceUse.shared.beginMeasurement([41])
        defer { measuring.release() }
        undo.undo()
        await model.history.settle()
        XCTAssertEqual(rig.device.writes, [96_000])
        XCTAssertEqual(model.current, 96_000)
        XCTAssertEqual(model.error, Self.refusedInUse, "the row says it")
        XCTAssertFalse(undo.canUndo)
        XCTAssertFalse(undo.canRedo)
    }

    /// G48: undo while another change still runs does nothing, and the row says so when that change is through.
    func testAnUndoDuringAnotherRateChangeIsSaid() async throws {
        let rig = try makeRig(48_000)
        let (model, undo) = undoable(rig)
        await choose(96_000, model)
        XCTAssertNil(model.message)
        final class Gate { var open = false }
        let gate = Gate(), real = model.route
        model.route = { rate, device, controller in
            while !gate.open { try await Task.sleep(for: .milliseconds(10)) }
            try await real?(rate, device, controller)
        }
        model.choose(88_200)
        XCTAssertTrue(model.isSetting)
        undo.undo()
        await model.history.settle()
        gate.open = true
        await until("through") { !model.isSetting }
        XCTAssertEqual(rig.device.writes, [96_000, 88_200], "the undo wrote nothing")
        XCTAssertEqual(model.message, model.undoNotice)
        XCTAssertNotNil(model.undoNotice)
        await choose(96_000, model)
        XCTAssertNil(model.message, "gone with the next choice")
    }

    func testAChangeThatEndsAfterTheDashboardWentAwayIsNoStepOfAnotherPage() async throws {
        let rig = try makeRig(48_000)
        let (model, undo) = undoable(rig)
        rig.device.atWrite = { model.detachUndo() }
        await choose(96_000, model)
        XCTAssertEqual(model.current, 96_000)
        XCTAssertFalse(undo.canUndo)
        model.attachUndo(undo)
        rig.device.atWrite = nil
        await choose(88_200, model)
        XCTAssertTrue(undo.canUndo, "shown again")
    }

    func testWithTheFlagOffARateIsNoUndoStep() async throws {
        let rig = try makeRig(48_000), undo = UndoManager()
        let model = OutputSampleRatePickerModel(controller: rig.device)
        model.bind(deviceID: 41)
        model.attachUndo(undo)
        await choose(96_000, model)
        XCTAssertEqual(rig.device.writes, [96_000])
        XCTAssertFalse(undo.canUndo)
    }

    // MARK: The Dashboard, hosted

    // SwiftUI draws the pickers and the glass buttons itself, so the harness sees no AppKit control to click (E38 S27). The
    // row is hosted for real with its rate model, and the choice is made on the model its controls call.
    // One behaviour per test: the CI log shows only test names.

    private func hostRow(_ current: Double, width: Double = 1_232) async throws
        -> (rig: Rig, model: OutputSampleRatePickerModel, page: HostedPage) {
        let rig = try makeRig(current), model = OutputSampleRatePickerModel(controller: rig.device)
        let page = HostedPage(ProductionPlaybackControlsRow(engine: rig.engine, inputPath: .tapOnly(), rateModel: model, followsPlayerRate: { false }),
                              size: CGSize(width: width, height: 400))
        await until("bound") { model.current == current && model.route != nil }
        return (rig, model, page)
    }

    private func height(_ page: HostedPage) -> CGFloat {
        page.hosting.layoutSubtreeIfNeeded()
        return page.hosting.fittingSize.height
    }

    func testTheRowIsTallerByTheWarningOnlyAboveTheMaximum() async throws {
        let normal = height(try await hostRow(384_000).page)
        for rate in [705_600.0, 768_000] {
            let host = try await hostRow(rate)
            await until(host.page, "warned at \(rate)") { height(host.page) > normal + 30 }
            XCTAssertTrue(host.rig.device.writes.isEmpty, "showing it writes nothing")
        }
    }

    func testTheWarningGoesOnceTheOfferedRateIsChosen() async throws {
        let (rig, model, page) = try await hostRow(768_000)
        let warned = height(page)
        model.choose(384_000)
        await until("applied") { rig.engine.selectedOutputDevice?.nominalSampleRate == 384_000 && !model.isSetting }
        await until(page, "the warning is gone") { height(page) < warned - 30 }
        XCTAssertEqual(rig.device.writes, [384_000])
    }

    /// G28: the real button. The pickers come first, then "Switch to 384 kHz" and "Switch to 352.8 kHz".
    func testClickingASwitchButtonChangesTheRateOfTheDevice() async throws {
        for (fromEnd, rate) in [(2, 384_000.0), (1, 352_800)] {
            let (rig, model, page) = try await hostRow(768_000)
            await until(page, "warned") { page.drawnControls.count >= 4 }
            page.click(page.drawnControls[page.drawnControls.count - fromEnd])
            await until("applied") { rig.engine.selectedOutputDevice?.nominalSampleRate == rate && !model.isSetting }
            XCTAssertEqual(rig.device.writes, [rate])
        }
    }

    func testTheWarningGoesWhenTheDeviceIsChangedElsewhere() async throws {
        let (rig, _, page) = try await hostRow(768_000)
        let warned = height(page)
        rig.device.change(to: 96_000)
        await until("followed") { rig.engine.selectedOutputDevice?.nominalSampleRate == 96_000 }
        await until(page, "the warning is gone") { height(page) < warned - 30 }
        XCTAssertTrue(rig.device.writes.isEmpty)
    }

    func testTheWarningIsNotShownWithTheFlagOff() async throws {
        flags.setEnabled(false, for: .everyday)
        let rig = try makeRig(768_000)
        func hosted(_ rate: Double) -> HostedPage {
            rig.catalog.devices = [Self.dac(rate)]
            _ = try? rig.engine.refreshOutputDevices()
            return HostedPage(ProductionPlaybackControlsRow(engine: rig.engine, inputPath: .tapOnly(), rateModel: OutputSampleRatePickerModel(controller: rig.device)),
                              size: CGSize(width: 1_232, height: 400))
        }
        XCTAssertEqual(height(hosted(768_000)), height(hosted(48_000)), accuracy: 1)
    }

    /// A device whose rate cannot be read: the engine's own list says why it does not start.
    func testTheWarningStandsOnTheEnginesListWhenTheDeviceCannotBeRead() throws {
        let rig = try makeRig(768_000)
        let choice = try XCTUnwrap(OutputRateChoiceModel.make(engine: rig.engine, rateModel: OutputSampleRatePickerModel(controller: rig.device)))
        XCTAssertTrue(choice.warning?.hasPrefix("This device is set to 768 kHz.") == true)
        XCTAssertEqual(choice.switchRates, [384_000, 352_800])
    }

    func testTheRefusedStartIsExplainedOnceOnTheDashboard() throws {
        let rig = try makeRig(768_000), product = ProductController(audioEngine: rig.engine)
        let model = OutputSampleRatePickerModel(controller: rig.device)
        model.bind(deviceID: 41)
        XCTAssertThrowsError(try rig.engine.start())
        func lastError(_ rateModel: OutputSampleRatePickerModel?) -> String? {
            DashboardInputs.make(engine: rig.engine, profiles: product.profiles, history: SessionEventHistory(store: nil),
                                 telemetry: DashboardTelemetry(), rateModel: rateModel, failsafeMessage: nil, usesDecibels: true).lastError
        }
        func lastError() -> String? { lastError(model) }
        XCTAssertNil(lastError(), "the Playback row says it")
        XCTAssertNotNil(lastError(nil), "no row, so the list says it")
        flags.setEnabled(false, for: .everyday)
        XCTAssertNotNil(lastError(), "flag off: as before")
        flags.setEnabled(true, for: .everyday)
        rig.engine.forceFailedState(OutputSampleRateError.busy)
        XCTAssertEqual(lastError(), OutputSampleRateError.busy.localizedDescription, "any other failure stays")
    }

    /// G40: the row's warning goes by the device, the list by the engine; the refused start is always said in one of the two.
    func testARefusedStartIsSaidInExactlyOnePlaceWhateverTheRowReads() throws {
        for high in [705_600.0, 768_000] {
            for row in Self.rates + [705_600, 768_000] {
                let rig = try makeRig(high), product = ProductController(audioEngine: rig.engine)
                XCTAssertThrowsError(try rig.engine.start())
                // The device has moved since, and only the row's model knows.
                let model = OutputSampleRatePickerModel(controller: FakeOutputSampleRateController(rate: row, offered: Self.rates))
                model.bind(deviceID: 41)
                let warning = OutputRateChoiceModel.make(engine: rig.engine, rateModel: model)?.warning
                let error = DashboardInputs.make(
                    engine: rig.engine, profiles: product.profiles, history: SessionEventHistory(store: nil), telemetry: DashboardTelemetry(),
                    rateModel: model, failsafeMessage: nil, usesDecibels: true).lastError
                XCTAssertNotEqual(warning == nil, error == nil, "\(high) with the row at \(row): \(warning ?? "-") | \(error ?? "-")")
                XCTAssertEqual(warning != nil, row > 384_000)
            }
        }
    }

    func testASlowRateChangeIsSaidAfterAMoment() async throws {
        let (_, model, page) = try await hostRow(48_000)
        let quiet = height(page)
        final class Gate { var open = false }
        let gate = Gate()
        model.route = { _, _, _ in while !gate.open { try await Task.sleep(for: .milliseconds(20)) } }
        model.choose(96_000)
        XCTAssertEqual(height(page), quiet, accuracy: 1, "a quick change shows nothing")
        await until(page, "said") { height(page) > quiet + 5 }
        gate.open = true
        await until(page, "gone") { abs(height(page) - quiet) <= 1 }
    }

    /// Frames of everything a user can operate: AppKit controls, and the focus rings SwiftUI puts on the pickers it draws.
    private func controlFrames(_ page: HostedPage) -> [CGRect] {
        page.controls.map { $0.view.convert($0.view.bounds, to: page.hosting) }
            + page.selectableTexts.map { $0.view.convert($0.view.bounds, to: page.hosting) } + focusRings(page)
    }

    private func focusRings(_ page: HostedPage) -> [CGRect] {
        var frames: [CGRect] = []
        func walk(_ v: NSView) {
            if String(describing: type(of: v)).contains("FocusRing") { frames.append(v.convert(v.bounds, to: page.hosting)) }
            v.subviews.forEach(walk)
        }
        walk(page.hosting)
        return frames
    }

    /// The warning wraps and both switch buttons fit at the page's content widths and much narrower.
    func testTheWarningAndItsButtonsStayInsideTheRow() async throws {
        let (rig, model, _) = try await hostRow(768_000)
        let row = NSHostingController(rootView: ProductionPlaybackControlsRow(engine: rig.engine, inputPath: .tapOnly(), rateModel: model, followsPlayerRate: { false }))
        for width in [1_232.0, 1_500, 640, 480] {
            XCTAssertLessThanOrEqual(row.sizeThatFits(in: CGSize(width: width, height: 1_000)).width, width + 0.5)
        }
        let choice = try XCTUnwrap(OutputRateChoiceModel.make(engine: rig.engine, rateModel: model))
        XCTAssertNotNil(choice.warning)
        XCTAssertEqual(choice.switchRates.count, 2)
    }

    // MARK: The Dashboard's picker

    func testTheDashboardPickerLeavesOutRatesTheSetupCannotRunAndSaysWhyOnlyWithTheFlagOn() throws {
        let sub = Self.dac(48_000, ranges: Self.discrete([44_100, 48_000, 96_000]), id: 42, uid: "sub")
        for current in [48_000.0, 192_000, 768_000] {
            let rig = try makeRig(current, others: [sub])
            try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
                mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 0), PhysicalOutputEndpoint(deviceUID: "sub", channelIndex: 0)]),
                        .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 1), PhysicalOutputEndpoint(deviceUID: "sub", channelIndex: 1)])],
                crossoverHz: [2_000])!)
            let model = OutputSampleRatePickerModel(controller: rig.device)
            // Hosted, the row binds the model, and it fits with the longest label showing.
            for width in [1_232.0, 1_500, 640] {
                let row = HostedPage(ProductionPlaybackControlsRow(engine: rig.engine, inputPath: .tapOnly(), rateModel: model), size: CGSize(width: width, height: 300))
                XCTAssertFalse(focusRings(row).isEmpty)
                for frame in controlFrames(row) { XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(frame) in \(width)") }
            }
            XCTAssertEqual(model.current, current)
            let on = ProductionPlaybackControlsRow.rateChoice(engine: rig.engine, rateModel: model)
            XCTAssertEqual(on.rates, Set([44_100, 48_000, 96_000, current]).sorted(), "the current rate stays on show")
            XCTAssertTrue(on.help.contains("DAC sub does not offer them."), on.help)
            XCTAssertTrue(on.help.contains("Not supported: 705.6 kHz and 768 kHz."), on.help)
            XCTAssertEqual(on.label(768_000), "768 kHz (not supported)")

            flags.setEnabled(false, for: .everyday)
            let off = ProductionPlaybackControlsRow.rateChoice(engine: rig.engine, rateModel: model)
            XCTAssertEqual(off.rates, model.displayedRates)
            XCTAssertEqual(off.label(768_000), "768 kHz")
            XCTAssertEqual(off.help, "The output device's sample rate. Notch Sixty never changes it on its own.")
            flags.setEnabled(true, for: .everyday)
        }
    }

    func testTheWholeDashboardFitsWithTheFlagOnAlsoWithTheWarning() throws {
        for rate in [192_000.0, 768_000] {
            let rig = try makeRig(rate), product = ProductController(audioEngine: rig.engine)
            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                let page = HostedPage(ProductionStatusDashboardView(
                    engine: rig.engine, profiles: product.profiles, navigation: ProductionNavigation(), failsafeMessage: nil,
                    resume: product.resume, inputPath: product.audioInputPath), size: size)
                XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5)
                for frame in controlFrames(page) { XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(frame) at \(size.width)") }
            }
        }
    }

    private func XCTAssertThrowsErrorAsync(_ body: () async throws -> Void) async {
        do { try await body(); XCTFail("expected an error") } catch {}
    }
}

/// Runs a session bridge's capture and output callbacks by hand with a 0.4 1 kHz tone.
@MainActor
private final class Tone {
    let rate: Double
    private var position = 0
    init(rate: Double) { self.rate = rate }

    /// Largest absolute output sample of the last four of `blocks` 256-frame blocks.
    func render(_ bridge: OpaquePointer, blocks: Int) -> Float {
        let frames = 256
        var input = [Float](repeating: 0, count: frames * 2), output = input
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
                    var inList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(inBytes.count), mData: inBytes.baseAddress))
                    var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
                    var stamp = AudioTimeStamp()
                    _ = N60CaptureIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
                    _ = N60OutputIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
                }
            }
            if block >= blocks - 4 { peak = max(peak, output.map(abs).max() ?? 0) }
        }
        return peak
    }
}
