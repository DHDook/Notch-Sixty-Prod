import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E36 S13 (design notes 12, 14 and 15): separate drivers play only on the virtual driver path. The production rule,
/// engine, profile controller and switch run; the devices, the plug-in, the Mac's output and the sessions are fakes, so
/// nothing is installed or changed on this Mac. Control plane only, so these run once unless a rate is the point.
@MainActor
final class SeparateDriverRuleTests: XCTestCase {
    private var root: URL!
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        DriverPathForTests.release()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E36S13-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        for engine in engines {
            engine.endProcessingOffHold()
            engine.stop()
            engine.transport.routedSessionFactoryForTesting = nil
            engine.transport.buildTransportInterceptorForTesting = nil
        }
        engines = []
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fakes

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    private final class Monitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
    }

    private final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: 0.7, muted: false)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    private struct UnroutedBuild: Error {}
    private final class Builds { var count = 0 }

    private struct App {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let catalog: Catalog
        let monitor: Monitor
        let builds: Builds
    }

    private func launch(rate: Double = 48_000) throws -> App {
        let ranges = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]
        let catalog = Catalog(["dac", "other"].enumerated().map { index, uid in
            AudioOutputDevice(
                deviceID: UInt32(70 + index), uid: uid, name: uid, nominalSampleRate: rate,
                availableSampleRateRanges: ranges, outputChannelCount: 8)
        })
        let monitor = Monitor()
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: "dac"),
            eventMonitor: monitor, masterVolumeController: Volume())
        engines.append(engine)
        _ = try engine.refreshOutputDevices()
        let builds = Builds()
        engine.transport.buildTransportInterceptorForTesting = { [weak engine] _ in
            builds.count += 1
            if engine?.speakerRoutingConfiguration?.enabled != true { throw UnroutedBuild() }
        }
        engine.transport.routedSessionFactoryForTesting = { request in
            let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = descriptions.withUnsafeBufferPointer {
                N60ProgramInputMapCompile(
                    $0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            return try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: FakeSatelliteDriver())
        }
        let profiles = ProductProfileController(
            engine: engine, storageURL: root.appendingPathComponent("profiles-\(UUID().uuidString).json"))
        profiles.restoreSelectedLayers()
        return App(engine: engine, profiles: profiles, catalog: catalog, monitor: monitor, builds: builds)
    }

    // MARK: Fixtures

    private static func ep(_ channel: UInt32, _ device: String = "dac") -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: device, channelIndex: channel)
    }

    private static func twoWay() -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            crossoverHz: [2_000])!
    }

    private static func highPass(_ hz: Double) -> CrossoverCore.FilterSpec {
        CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: hz)
    }

    private static func way(
        _ channel: UInt32, role: DriverRole?, inferred: Bool = false, high: Double? = nil, low: Double? = nil
    ) -> RoutedWay {
        var way = RoutedWay(name: "way \(channel)", endpoint: ep(channel))
        way.role = role
        way.roleInferred = inferred ? true : nil
        way.highPass = high.map(highPass)
        way.lowPass = low.map(highPass)
        return way
    }

    private static func routing(_ ways: [RoutedWay], subLowPass: Double? = nil) -> SpeakerRoutingConfiguration {
        var speakers = [RoutedSpeaker(name: "Left", source: .program(0), ways: ways)]
        if let subLowPass {
            speakers.append(RoutedSpeaker(name: "Sub", source: .sub(0), ways: [
                way(7, role: .subwoofer, low: subLowPass)]))
        }
        return SpeakerRoutingConfiguration(speakers: speakers)
    }

    private func separate(_ ways: [RoutedWay], subLowPass: Double? = nil) -> Bool {
        !ActiveSpeakerFailsafe.separateDriverUIDs(Self.routing(ways, subLowPass: subLowPass)).isEmpty
    }

    /// An old stereo routing as it was stored: one route per bus, or two for a bus that fed two outputs.
    private static func old(_ mode: SpeakerCrossoverMode, _ buses: [SpeakerOutputBus]) -> PlaybackSystemState {
        var state = PlaybackSystemState()
        state.bassManagement.enabled = true
        state.bassManagement.physicalOutputMode = mode
        state.bassManagement.frequencyHz = mode == .mainsSub ? 80 : 2_500
        state.outputRouting = MultiOutputRoutingConfiguration(
            enabled: true,
            routes: buses.enumerated().map { index, bus in
                SpeakerOutputRoute(name: bus.displayName, bus: bus, destination: ep(UInt32(index)))
            })
        return state
    }

    private static let biAmp: [SpeakerOutputBus] = [.leftLow, .rightLow, .leftHigh, .rightHigh]
    private static let triAmp: [SpeakerOutputBus] = [.leftLow, .rightLow, .leftMid, .rightMid, .leftHigh, .rightHigh]

    private static func converted(_ state: PlaybackSystemState) throws -> SpeakerRoutingConfiguration {
        let outcome = LegacyRoutingConversion.convert(state)
        guard case .converted(let result) = outcome else {
            XCTFail("\(outcome)")
            throw UnroutedBuild()
        }
        return try XCTUnwrap(result.speakerRouting)
    }

    // MARK: The rule

    func testTheRuleForEveryDriverType() {
        for role in [DriverRole.tweeter, .midrange, .woofer] {
            XCTAssertTrue(separate([Self.way(0, role: role)]), "\(role), single way, no filter")
            XCTAssertTrue(separate([Self.way(0, role: role, inferred: true, high: 80)]), "\(role), inferred")
        }
        XCTAssertFalse(separate([Self.way(0, role: .fullRange)]))
        XCTAssertFalse(separate([Self.way(0, role: .fullRange, high: 3_000)]), "a named full-range driver stays one")
        XCTAssertFalse(separate([Self.way(0, role: .subwoofer, low: 80)]), "a subwoofer way")
        XCTAssertFalse(ActiveSpeakerFailsafe.separateDriverUIDs(Self.routing([], subLowPass: 80)).contains("dac"))
        var off = Self.twoWay()
        off.enabled = false
        XCTAssertTrue(ActiveSpeakerFailsafe.separateDriverUIDs(off).isEmpty, "a switched-off routing plays nothing")
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverUIDs(Self.twoWay()), ["dac"], "split speakers")
    }

    func testUnnamedAndInferredDrivers() {
        for role in [DriverRole?.none, .fullRange] {
            let inferred = role != nil
            let label = inferred ? "inferred" : "unnamed"
            XCTAssertFalse(separate([Self.way(0, role: role, inferred: inferred)]), "\(label), one unfiltered way")
            XCTAssertTrue(separate([Self.way(0, role: role, inferred: inferred, high: 3_000)]), "\(label), high-passed")
            XCTAssertTrue(separate([Self.way(0, role: role, inferred: inferred, high: 80)]), "\(label), no subwoofer")
            XCTAssertTrue(separate([Self.way(0, role: role, inferred: inferred, low: 3_000)]), "\(label), low-passed")
            XCTAssertTrue(
                separate([Self.way(0, role: role, inferred: inferred, low: 2_000),
                          Self.way(1, role: role, inferred: inferred, high: 2_000)], subLowPass: 80),
                "\(label), two different ways")
        }
        XCTAssertTrue(
            separate([Self.way(0, role: nil), Self.way(1, role: nil)]), "unnamed, several ways")
        XCTAssertTrue(
            separate([Self.way(0, role: .fullRange, inferred: true, high: 3_000)], subLowPass: 80),
            "a tweeter's corner is no hand-over to a subwoofer")
    }

    func testHighPassedMainsWithASubwooferPlayOnCapture() throws {
        XCTAssertFalse(separate([Self.way(0, role: .fullRange, high: 80)], subLowPass: 80))
        XCTAssertFalse(separate([Self.way(0, role: .fullRange, inferred: true, high: 80)], subLowPass: 80))
        // What an old mains and subwoofer system converts to: one output per side, and one side on two outputs.
        let shapes: [(String, [SpeakerOutputBus])] = [
            ("one output a side", [.leftHigh, .rightHigh, .subMono]),
            ("two outputs a side", [.leftHigh, .rightHigh, .subMono, .leftHigh, .rightHigh])]
        for (label, buses) in shapes {
            let routing = try Self.converted(Self.old(.mainsSub, buses))
            let mains = routing.speakers.flatMap(\.ways).filter { $0.role != .subwoofer }
            XCTAssertTrue(mains.allSatisfy { $0.role == .fullRange && $0.highPass != nil }, "\(label): \(mains)")
            XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverUIDs(routing), [], label)
            XCTAssertEqual(
                ActiveSpeakerFailsafe.separateDriverUIDs(
                    legacy: try XCTUnwrap(Self.old(.mainsSub, buses).outputRouting), mode: .mainsSub), [], label)
            let app = try launch()
            var played = routing
            for speaker in played.speakers.indices {
                for way in played.speakers[speaker].ways.indices {
                    played.speakers[speaker].ways[way].endpoint.deviceUID = "dac"
                }
            }
            try app.engine.replaceSpeakerRoutingConfiguration(played)
            try app.engine.start()
            XCTAssertEqual(app.engine.lifecycleState, .running, label)
        }
    }

    func testBiAmpAndTriAmpNeedTheDriver() throws {
        for (mode, buses) in [(SpeakerCrossoverMode.biAmp, Self.biAmp), (.triAmp, Self.triAmp)] {
            let state = Self.old(mode, buses)
            XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverUIDs(try Self.converted(state)), ["dac"], "\(mode)")
            XCTAssertEqual(
                ActiveSpeakerFailsafe.separateDriverUIDs(legacy: try XCTUnwrap(state.outputRouting), mode: mode),
                ["dac"], "\(mode), not converted")
            let app = try launch()
            try app.engine.replaceSpeakerRoutingConfiguration(Self.converted(state))
            XCTAssertThrowsError(try app.engine.start()) { XCTAssertTrue($0 is SeparateDriversNeedDriverError, "\($0)") }
        }
    }

    // MARK: Unconfirmed drivers

    /// An ordinary pair of mains nobody typed, high-passed at 80 Hz for a subwoofer.
    private static func unnamedMainsAndSub(role: DriverRole? = nil) -> SpeakerRoutingConfiguration {
        let main = { (name: String, channel: UInt32) in
            RoutedSpeaker(name: name, source: .program(channel == 0 ? 0 : 1), ways: [
                way(channel, role: role, inferred: role != nil, high: 80)])
        }
        return SpeakerRoutingConfiguration(speakers: [
            main("Left", 0), main("Right", 1),
            RoutedSpeaker(name: "Sub", source: .sub(0), ways: [way(2, role: .subwoofer, low: 80)])])
    }

    func testAnUnconfirmedDriverIsToldApartFromAKnownSeparateOne() throws {
        let unnamed = Self.unnamedMainsAndSub()
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(unnamed), ["dac": .unconfirmed])
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverUIDs(unnamed), ["dac"], "what is refused is unchanged")
        XCTAssertEqual(
            ActiveSpeakerFailsafe.separateDriverKinds(
                Self.routing([Self.way(0, role: .fullRange, inferred: true, high: 80)])), ["dac": .unconfirmed])
        XCTAssertEqual(
            ActiveSpeakerFailsafe.separateDriverKinds(Self.routing([Self.way(0, role: .tweeter)])), ["dac": .separate])
        for ways in [[Self.way(0, role: nil, high: 80), Self.way(1, role: .tweeter)],
                     [Self.way(0, role: .tweeter), Self.way(1, role: nil, high: 80)]] {
            XCTAssertEqual(
                ActiveSpeakerFailsafe.separateDriverKinds(Self.routing(ways)), ["dac": .separate], "known wins")
        }

        let app = try launch()
        // Across outputs the known separate one is named, whatever the order of their names.
        let across = app.engine.separateDriversError(
            ["a": .unconfirmed, "b": .separate], driverInstalled: false)
        XCTAssertEqual(across, .init(outputName: "b", driverInstalled: false))
        for installed in [true, false] {
            let text = try XCTUnwrap(app.engine.separateDriversError(
                ["dac": .unconfirmed], driverInstalled: installed)?.errorDescription)
            XCTAssertTrue(text.hasPrefix("Notch Sixty doesn't know what kind of driver dac feeds"), text)
            XCTAssertFalse(text.contains("separate speaker drivers"), text)
            XCTAssertTrue(text.contains("If it is a full-range speaker"), text)
            XCTAssertTrue(text.contains("System > Speakers"), text)
            XCTAssertTrue(text.contains("Never do that for a tweeter, midrange or woofer."), text)
            XCTAssertFalse(text.contains("http"), text)
        }
        try app.engine.replaceSpeakerRoutingConfiguration(Self.twoWay())
        XCTAssertThrowsError(try app.engine.start()) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("dac feeds separate speaker drivers"), "\($0)")
        }
    }

    func testConfirmingFullRangeInTheEditorLetsTheSpeakersPlayOnCapture() throws {
        for role in [DriverRole?.none, .fullRange] {
            let app = try launch()
            // Inferred full range is only refused without a subwoofer to hand over to.
            var routing = Self.unnamedMainsAndSub(role: role)
            if role != nil {
                routing.speakers.removeLast()
            } else {
                var bass = app.engine.bassManagementConfiguration
                bass.enabled = true
                try app.engine.replaceBassManagementConfiguration(bass)
            }
            try app.engine.replaceSpeakerRoutingConfiguration(routing)
            app.profiles.overwriteSelectedSystemProfile()
            XCTAssertThrowsError(try app.engine.start()) {
                XCTAssertEqual(($0 as? SeparateDriversNeedDriverError)?.unconfirmed, true, "\($0)")
            }
            XCTAssertTrue((app.engine.lastErrorDescription ?? "").contains("doesn't know what kind of driver"))

            let model = SpeakerRoutingEditorModel(
                configuration: try XCTUnwrap(app.engine.speakerRoutingConfiguration),
                context: SpeakerRoutingContext(
                    programLanes: 2, subwoofers: role == nil ? 1 : 0, sampleRate: 48_000, enforceDriverRoles: true))
            // On capture the DAC is the Mac's output, which holds every other edit back.
            model.failsafe = (defaultOutputUID: { "dac" }, devices: { app.engine.outputDevices })
            model.onCommit = {
                do { try app.profiles.replaceSelectedSystemSpeakerRouting($0, lowerHighPass: .ask) }
                catch { XCTFail("\(error)") }
            }
            let first = model.configuration.speakers[0]
            model.setFilter(nil, edge: .highPass, way: first.ways[0].id, speaker: first.id)
            model.setFilter(
                CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 100), edge: .highPass,
                way: first.ways[0].id, speaker: first.id)
            XCTAssertNotNil(model.failsafeRefusal, "a filter change is still held")
            XCTAssertEqual(model.configuration.speakers[0].ways[0].highPass, first.ways[0].highPass)

            for speaker in model.configuration.speakers where speaker.source.kind == .program {
                XCTAssertThrowsError(try app.engine.start(), "nothing is confirmed until the user confirms it")
                model.confirmRole(way: speaker.ways[0].id, speaker: speaker.id)
                XCTAssertNil(model.failsafeRefusal)
                XCTAssertNil(model.roleRefusal)
            }
            for speaker in model.configuration.speakers where speaker.source.kind == .program {
                XCTAssertEqual(speaker.ways[0].role, .fullRange)
                XCTAssertNil(speaker.ways[0].roleInferred)
            }
            try app.engine.start()
            XCTAssertEqual(app.engine.lifecycleState, .running, "\(String(describing: role))")
            app.engine.stop()
        }
    }

    func testTheFailsafeStillHoldsATweeterAndASplitSpeakerNamedFullRange() throws {
        let app = try launch()
        for role in [DriverRole?.none, .tweeter] {
            let split = Self.routing([
                Self.way(0, role: role, inferred: role != nil, high: 2_000),
                Self.way(1, role: role, inferred: role != nil, low: 2_000)])
            let single = Self.routing([Self.way(0, role: .tweeter, inferred: true, high: 2_000)])
            for routing in [split, single] {
                let model = SpeakerRoutingEditorModel(
                    configuration: routing, context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000))
                model.failsafe = (defaultOutputUID: { "dac" }, devices: { app.engine.outputDevices })
                let speaker = model.configuration.speakers[0]
                model.setRole(.fullRange, way: speaker.ways[0].id, speaker: speaker.id)
                XCTAssertNotNil(model.failsafeRefusal)
                XCTAssertEqual(model.configuration, routing)
            }
        }
        // A split speaker's untyped way has no one-press confirmation at all.
        let model = SpeakerRoutingEditorModel(
            configuration: Self.routing([Self.way(0, role: nil), Self.way(1, role: nil)]),
            context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000))
        let speaker = model.configuration.speakers[0]
        model.confirmRole(way: speaker.ways[0].id, speaker: speaker.id)
        XCTAssertNil(model.configuration.speakers[0].ways[0].role)
    }

    /// What the Speakers page does when it opens (`fillMissingRolesAndProtection`).
    private func openedOnTheSpeakersPage(_ routing: SpeakerRoutingConfiguration) -> SpeakerRoutingEditorModel {
        let model = SpeakerRoutingEditorModel(
            configuration: routing,
            context: SpeakerRoutingContext(programLanes: 2, subwoofers: 1, sampleRate: 48_000, enforceDriverRoles: true))
        model.onCommit = { _ in }
        model.inferMissingRoles()
        model.applyProtectionDefaults()
        return model
    }

    func testOpeningTheSpeakersPageNeverNamesAnUnnamedDriverFullRange() throws {
        for corner in [80.0, 400] {
            var routing = Self.unnamedMainsAndSub()
            for index in 0..<2 { routing.speakers[index].ways[0].highPass = Self.highPass(corner) }
            XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(routing), ["dac": .unconfirmed], "\(corner)")

            let model = openedOnTheSpeakersPage(routing)
            for speaker in model.configuration.speakers.prefix(2) {
                XCTAssertNil(speaker.ways[0].role)
                XCTAssertNotNil(speaker.ways[0].limiter, "the limiter default does not need a stored guess")
            }
            XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(model.configuration), ["dac": .unconfirmed])
            let first = model.configuration.speakers[0]
            model.editWay(first.ways[0].id, speaker: first.id) { $0.trimDB = -1 }
            XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(model.configuration), ["dac": .unconfirmed])

            for speaker in model.configuration.speakers.prefix(2) {
                model.confirmRole(way: speaker.ways[0].id, speaker: speaker.id)
            }
            XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(model.configuration), [:], "\(corner)")
        }
    }

    func testAFilterAddedAfterThePageOpenedStillNeedsTheDriverTypeNamed() throws {
        var routing = Self.unnamedMainsAndSub()
        for index in 0..<2 { routing.speakers[index].ways[0].highPass = nil }
        let model = openedOnTheSpeakersPage(routing)
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(model.configuration), [:], "unfiltered drivers play")
        var filtered = model.configuration
        filtered.speakers[0].ways[0].highPass = Self.highPass(80)
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(filtered), ["dac": .unconfirmed])
    }

    func testOpeningTheSpeakersPageKeepsConvertedMainsAndSubPlaying() throws {
        let routing = Self.unnamedMainsAndSub(role: .fullRange)
        let model = openedOnTheSpeakersPage(routing)
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(model.configuration), [:])
    }

    func testAnUnnamedSplitSpeakerIsNotToldToConfirm() throws {
        let app = try launch()
        let copies = Self.routing([Self.way(0, role: nil), Self.way(1, role: nil)])
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(copies), ["dac": .unconfirmedSplit])
        let text = try XCTUnwrap(app.engine.separateDriversError(
            ActiveSpeakerFailsafe.separateDriverKinds(copies), driverInstalled: false)?.errorDescription)
        XCTAssertTrue(text.contains("doesn't know what kind of driver"), text)
        XCTAssertFalse(text.contains("Confirm"), text)
        XCTAssertFalse(text.contains("Full range"), text)
    }

    // MARK: Refusals

    private func assertRefused(_ app: App, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let shown = app.engine.lastErrorDescription ?? ""
        XCTAssertTrue(shown.contains("separate speaker drivers"), "\(what): \(shown)", file: file, line: line)
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(4)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    func testStartIsRefusedAtEveryRateAndNothingIsOpenedOrChanged() throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let app = try launch(rate: rate)
            try app.engine.replaceSpeakerRoutingConfiguration(Self.twoWay())
            app.profiles.overwriteSelectedSystemProfile()
            let stored = app.profiles.selectedSystemProfile?.state
            let routing = app.engine.speakerRoutingConfiguration
            XCTAssertThrowsError(try app.engine.start()) {
                XCTAssertEqual($0 as? SeparateDriversNeedDriverError, .init(outputName: "dac", driverInstalled: false))
            }
            XCTAssertEqual(app.engine.lifecycleState, .idle, "\(rate)")
            XCTAssertEqual(app.builds.count, 0, "\(rate): nothing was opened")
            assertRefused(app, "Start at \(rate)")
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, routing, "\(rate)")
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored, "\(rate): the saved crossover is unchanged")
            DriverPathForTests.engage()
            try app.engine.start()
            XCTAssertEqual(app.engine.lifecycleState, .running, "\(rate): the driver path plays it")
            app.engine.stop()
            DriverPathForTests.release()
        }
    }

    /// Playing on the driver path, the driver is then lost; whatever builds the next session refuses.
    func testEveryRebuildOnCaptureIsRefused() async throws {
        for trigger in ["rate change", "wake", "returned output", "plug-in rebuild"] {
            DriverPathForTests.engage()
            let app = try launch()
            try app.engine.replaceSpeakerRoutingConfiguration(Self.twoWay())
            app.profiles.overwriteSelectedSystemProfile()
            let stored = app.profiles.selectedSystemProfile?.state
            try app.engine.start()
            XCTAssertEqual(app.engine.lifecycleState, .running, trigger)
            let builds = app.builds.count
            DriverPathForTests.release()
            switch trigger {
            case "rate change":
                app.engine.scheduleSampleRateReconfiguration(settleDelay: 0.01)
            case "wake":
                app.monitor.onWillSleep?()
                app.monitor.onDidWake?()
            case "returned output":
                let dac = app.catalog.devices.removeFirst()
                app.monitor.onDeviceListChanged?()
                XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
                app.catalog.devices.insert(dac, at: 0)
                app.monitor.onDeviceListChanged?()
            default:
                let rack = try AudioUnitLiveRackRuntime(
                    format: AudioUnitRackProcessingFormat(sampleRate: 48_000, channelCount: 2, maximumFramesPerSlice: 4_096),
                    totalLatencyFrames: 0, stages: [], componentsBySlot: [])
                XCTAssertThrowsError(try app.engine.restoreAudioUnitRackAfterFormatChange(rack))
            }
            await until("\(trigger): refused") { [.failed, .idle].contains(app.engine.lifecycleState) }
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(app.builds.count, builds, "\(trigger): no build on capture")
            assertRefused(app, trigger)
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored, trigger)
            app.engine.stop()
        }
    }

    func testEveryMeasurementToolIsRefused() async throws {
        let app = try launch()
        try app.engine.replaceSpeakerRoutingConfiguration(Self.twoWay())
        app.profiles.overwriteSelectedSystemProfile()
        let stored = app.profiles.selectedSystemProfile?.state
        let microphone = RoomCorrectionCalibrationController(engine: app.engine)
        func refused(_ tool: String, _ body: () throws -> Void) {
            XCTAssertThrowsError(try body(), tool) { XCTAssertTrue($0 is SeparateDriversNeedDriverError, "\(tool): \($0)") }
        }
        refused("the gate") { try app.engine.requireStoredCrossover() }
        refused("measurements") { _ = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(app.engine) }
        refused("captures") {
            _ = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(MeasurementPlaybackControl.engine(app.engine))
        }
        let generator = MeasurementGeneratorController(engine: app.engine, profiles: app.profiles, microphone: microphone)
        generator.play(SignalGeneratorSettings())
        XCTAssertFalse(generator.isPlaying)
        XCTAssertTrue((generator.message ?? "").contains("separate speaker drivers"), generator.message ?? "no message")
        let noise = LevelSessionNoisePlayer(
            engine: app.engine,
            environment: EngineLevelSessionEnvironment(engine: app.engine, profiles: app.profiles, microphone: microphone),
            monitor: MeasurementInputMonitor())
        var pink = SignalGeneratorSettings()
        pink.kind = .pink
        pink.levelDB = SystemSetupLevelPlan.ceilingDB
        pink.ceilingDB = SignalGeneratorSettings.hardCeilingDB
        refused("level noise") { try noise.start(pink, selection: .allProgram(includeLFE: false)) }
        let capture = SpeakerOptimizerMeasurementController(
            engine: app.engine, profiles: app.profiles, microphone: microphone)
        refused("optimizer measurement") { try capture.beginNextMeasurement() }
        do {
            _ = try await app.engine.measureDeviceOffset(satelliteUID: "sub-dac", setup: DeviceOffsetLoopbackSetup(
                inputDeviceUID: "mic", inputChannelA: 0, inputChannelB: 1, outputs: []))
            XCTFail("the device offset probe")
        } catch { XCTAssertTrue(error is SeparateDriversNeedDriverError, "the device offset probe: \(error)") }
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        XCTAssertEqual(app.builds.count, 0)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored)
    }

    func testTheSilentSessionIsExemptAndItsResumeIsNot() throws {
        let app = try launch()
        try app.engine.replaceSpeakerRoutingConfiguration(Self.twoWay())
        app.engine.transport.processingOffHoldAllowed = true
        XCTAssertTrue(try app.engine.startSilentWhileOff())
        XCTAssertTrue(app.engine.isRunningSilentWhileOff)
        XCTAssertThrowsError(try app.engine.resumeFromProcessingOffHold()) {
            XCTAssertTrue($0 is SeparateDriversNeedDriverError, "\($0)")
        }
    }

    // MARK: Losing the driver, through the product, the switch and the hold

    /// Active speakers lose the driver: processing ends stopped and the Mac silent. Full range goes on on capture.
    func testALostDriverLeavesSeparateDriversStoppedAndTheMacSilent() async throws {
        try requireGraduated(.virtualDriver)
        for (loss, separate) in [("gone", true), ("moved", true), ("gone", false), ("moved", false)] {
            let label = "\(loss), separate \(separate)"
            let app = try launch()
            let plug = VirtualDeviceDriverTests.FakePlugIn(), output = DriverInputCoordinatorTests.FakeOutput()
            output.current = "dac"
            let switcher = DriverEngineSwitcher(selection: .shared, request: {
                DriverCaptureSelection.Request(plugIn: 77, appGroupID: "ABCDE12345.group.n60vd", access: plug)
            })
            let coordinator = DriverInputCoordinator(
                driver: DriverStatusModel(
                    discovery: DriverDiscovery(access: plug),
                    lease: DriverLeaseWriter(
                        access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)),
                output: output, store: DriverInputCoordinatorTests.FakeStore(), hooks: switcher.hooks)
            let model = AudioInputPathModel(
                probe: { coordinator.status }, downloadURL: nil, openURL: { _ in }, coordinator: coordinator)
            model.engineSwitcher = switcher
            switcher.attach(app.engine)  // `prepareForUse` does this in the app
            let product = ProductController(
                audioEngine: app.engine,
                processingOffSilenceDefaults: try XCTUnwrap(UserDefaults(suiteName: "S13-\(UUID().uuidString)")),
                storageDirectory: root.appendingPathComponent("product-\(UUID().uuidString)"), audioInputPath: model)
            var timing = MacOutputHold.Timing()
            timing.firstCallback = .milliseconds(100)
            timing.moveConfirmed = .milliseconds(100)
            timing.alive = .milliseconds(50)
            timing.keptCheck = .milliseconds(20)
            let hold = MacOutputHold(
                engine: app.engine, output: output, makeTap: { InertHoldingTap() }, driver: coordinator,
                followsMacOS: { false }, timing: timing)
            app.engine.transport.macOutputHold = hold
            let routing = separate ? Self.twoWay() : Self.routing([Self.way(0, role: .fullRange)])
            try app.engine.replaceSpeakerRoutingConfiguration(routing)
            model.select(.virtualDriver)
            XCTAssertEqual(model.selectedPath, .virtualDriver, label)
            if app.engine.lifecycleState != .running { try app.engine.start() }
            XCTAssertEqual(app.engine.lifecycleState, .running, label)

            if loss == "gone" {
                plug.installed = false
                output.virtualDevicePresent = false
                output.current = "dac"
                coordinator.reconcile()
            } else {
                output.current = "dac"
                coordinator.defaultOutputChanged()
            }
            if separate {
                await until("\(label): the Mac is held") { hold.isKeeping }
                XCTAssertNotEqual(app.engine.lifecycleState, .running, label)
                // At most the silent processing-off session is up: it renders zeros, and note 12 exempts it.
                XCTAssertTrue(!app.engine.transportRunning || app.engine.isRunningSilentWhileOff, label)
                XCTAssertEqual(hold.message, MacOutputHold.separateDriversMessage, label)
                hold.silencingTurnedOff()
                hold.userStopped()
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertTrue(hold.isHolding, "\(label): neither the switch nor Stop releases it")
                output.current = "other"
                await until("\(label): released on a safe output") { !hold.isHolding }
            } else {
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(app.engine.lifecycleState, .running, "\(label): capture")
                XCTAssertNil(DriverCaptureSelection.shared.current, label)
                XCTAssertNotEqual(hold.message, MacOutputHold.separateDriversMessage, label)
            }
            hold.shutdown()
            app.engine.stop()
            DriverPathForTests.release()
            withExtendedLifetime(product) {}
        }
    }

    // MARK: The texts

    func testTheNewTexts() {
        let installed = SeparateDriversNeedDriverError(outputName: "DAC", driverInstalled: true).localizedDescription
        let absent = SeparateDriversNeedDriverError(outputName: "DAC", driverInstalled: false).localizedDescription
        for text in [installed, absent] {
            XCTAssertTrue(text.hasPrefix("DAC feeds separate speaker drivers"), text)
            XCTAssertTrue(text.contains("tweeter"), "it says why: \(text)")
            XCTAssertFalse(text.contains("http"), "no link: \(text)")
        }
        XCTAssertTrue(installed.hasSuffix("Turn the virtual audio driver on to play."), installed)
        XCTAssertTrue(absent.contains("optional add-on and is not installed"), absent)
        let verdict = ActiveSpeakerFailsafe.Verdict.defaultOutputIsCrossoverDevice(uid: "dac", name: "DAC")
        for launch in [true, false] {
            let text = ActiveSpeakerFailsafe.message(verdict, launch: launch) ?? ""
            XCTAssertTrue(text.contains("virtual audio driver") && text.contains("channels 1 and 2"), text)
            XCTAssertTrue(text.contains("capacitor in series with each tweeter"), text)
        }
        XCTAssertFalse(
            (ActiveSpeakerFailsafe.message(verdict, launch: false) ?? "").contains("different macOS default output"),
            "separate drivers: another output does not help on capture")
        XCTAssertTrue(
            (ActiveSpeakerFailsafe.message(verdict, launch: false, separateDrivers: false) ?? "")
                .contains("different macOS default output"))
        XCTAssertTrue(ProcessingOffSilenceHelp.text.contains("up to 2 seconds after a crash"))
    }

    // MARK: Screen fit

    func testTheBannerAndItsButtonFitThePage() throws {
        let app = try launch()
        try app.engine.replaceSpeakerRoutingConfiguration(Self.twoWay())
        for installed in [true, false] {
            let status: DriverStatus = installed ? .installed(version: 1) : .notInstalled
            let model = AudioInputPathModel(probe: { status }, downloadURL: nil, openURL: { _ in })
            model.refresh()
            let text = try XCTUnwrap(SeparateDriversBanner.text(engine: app.engine, model: model))
            XCTAssertTrue(text.contains("plays only through"), text)
            for width in [980.0, 1_280, 1_920] {
                let host = NSHostingView(
                    rootView: SeparateDriversBanner(engine: app.engine, profiles: app.profiles, model: model)
                        .frame(width: width))
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(host.fittingSize.width, width + 0.5, "\(installed) at \(width)")
                XCTAssertLessThan(host.fittingSize.height, 240, "\(installed) at \(width)")
            }
        }
    }
}
