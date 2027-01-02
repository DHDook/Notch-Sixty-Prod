import CoreAudio
import XCTest
@testable import NotchSixty

/// E39 S6e (design note item 8b): what eight single-device setup actions do today, recorded from `main` after S6d. The
/// fixture `Fixtures/E39/single-device-actions.json` holds, after each action, the setup value read back from the engine
/// (`SpeakerSetupState.capture`) and the profile file with identifiers made stable. S6f to S6h convert callers to the one
/// commit; with `e39.multi-dac` off they must leave every recorded value as it is. Run with `N60_RECORD_E39_FIXTURES=1`
/// to write the file again (a review item: a changed fixture is a changed behaviour).
@MainActor
final class SingleDeviceSetupFixtureTests: XCTestCase {
    private var root: URL!
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E39S6e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for engine in engines { engine.stop() }
        engines = []
        try? FileManager.default.removeItem(at: root)
    }

    private final class Catalog: OutputDeviceCataloging {
        let devices: [AudioOutputDevice]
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

    private struct App {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
    }

    private var profileFile: URL { root.appendingPathComponent("profiles.json") }

    private func launch() throws -> App {
        let device = AudioOutputDevice(
            deviceID: 70, uid: "dac", name: "dac", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 8)
        let engine = AudioIOEngine(
            deviceCatalog: Catalog([device]), initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: "dac"),
            eventMonitor: Monitor(), masterVolumeController: Volume())
        engines.append(engine)
        _ = try engine.refreshOutputDevices()
        let profiles = ProductProfileController(engine: engine, storageURL: profileFile)
        profiles.restoreSelectedLayers()
        return App(engine: engine, profiles: profiles)
    }

    private static func routing(crossover: Double) -> SpeakerRoutingConfiguration {
        func ep(_ channel: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: channel) }
        return SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            crossoverHz: [crossover])!
    }

    private func setCrossover(_ routing: SpeakerRoutingConfiguration?, in app: App) throws {
        var target = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        target.routing = routing
        try SpeakersPageEditState.apply(target, engine: app.engine, profiles: app.profiles)
    }

    // MARK: Recording

    /// Identifiers and dates are made stable: each distinct UUID string becomes `id-<n>` in order of first appearance.
    private final class Normaliser {
        private var seen: [String: String] = [:]
        func callAsFunction(_ value: Any) -> Any {
            // Keys in sorted order, so the numbering never depends on dictionary order.
            if let dict = value as? [String: Any] {
                var result: [String: Any] = [:]
                for key in dict.keys.sorted() { result[key] = self(dict[key]!) }
                return result
            }
            if let array = value as? [Any] { return array.map { self($0) } }
            if let text = value as? String, UUID(uuidString: text) != nil {
                if let known = seen[text] { return known }
                let token = "id-\(seen.count + 1)"
                seen[text] = token
                return token
            }
            return value
        }
    }

    private func record(_ action: String, _ app: App, _ normalise: Normaliser, refused: Error? = nil) throws -> [String: Any] {
        let setup = SpeakerSetupState.capture(engine: app.engine, profiles: app.profiles)
        let setupJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(setup))
        // The content presets are not part of a setup; the Playback Systems and the selection are.
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: profileFile)) as? [String: Any])
        file["contentPresets"] = nil
        let fileJSON: Any = file
        return [
            "action": action,
            "setup": normalise(setupJSON),
            "profileFile": normalise(fileJSON),
            "dirty": app.profiles.selectedSystemProfileIsDirty,
            "error": app.profiles.lastErrorDescription ?? "",
            "refusal": refused.map { String(describing: $0) } ?? "",
        ]
    }

    /// The eight actions, in order, on one DAC.
    private func runActions() throws -> [[String: Any]] {
        let normalise = Normaliser()
        var steps: [[String: Any]] = []
        var app = try launch()
        let plain = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        steps.append(try record("launch", app, normalise))

        try setCrossover(Self.routing(crossover: 2_000), in: app)
        steps.append(try record("setCrossover", app, normalise))

        try setCrossover(Self.routing(crossover: 3_000), in: app)
        steps.append(try record("editCrossover", app, normalise))

        let copy = app.profiles.saveCurrentSystemProfile(named: "Copy")
        steps.append(try record("saveAs", app, normalise))

        // E36 S14: the switch is refused while the crossover plays on this DAC, so the engine lets go of it first.
        app.engine.restoreSpeakerRoutingConfiguration(nil)
        XCTAssertEqual(app.profiles.selectSystemProfile(plain), .applied)
        steps.append(try record("switchToPlainSystem", app, normalise))

        XCTAssertEqual(app.profiles.selectSystemProfile(copy), .applied)
        steps.append(try record("switchBack", app, normalise))

        var bass = BassManagementConfiguration()
        bass.enabled = true
        // Today's behaviour (G83): the live setter takes the bass switch with no subwoofer lane in the routing.
        try app.profiles.replaceSelectedSystemBassManagement(bass)
        steps.append(try record("bassOnWithoutSubLane", app, normalise))

        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        let saved = snapshots.save(named: "Fixture")
        try setCrossover(nil, in: app)
        // ... but a snapshot restore of that same state is refused (G83); what the refusal leaves behind is recorded.
        var refusal: Error?
        do { try snapshots.restore(saved.id) } catch { refusal = error }
        steps.append(try record("snapshotRestore", app, normalise, refused: refusal))

        app = try launch()
        steps.append(try record("relaunch", app, normalise))
        return steps
    }

    private var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/E39/single-device-actions.json")
    }

    /// E39 S6f: with the flag on, launch, switch and snapshot restore run the group rules and the one commit, and a single
    /// device ends in the same recorded state.
    func testTheSingleDeviceActionsMatchTheCommittedFixtureWithMultiDACOn() throws {
        guard ProcessInfo.processInfo.environment["N60_RECORD_E39_FIXTURES"] != "1" else { return }
        let flags = FeatureFlags()
        flags.setEnabled(true, for: .multiDAC)
        defer { flags.resetOverrides() }
        try testTheSingleDeviceActionsMatchTheCommittedFixture()
    }

    func testTheSingleDeviceActionsMatchTheCommittedFixture() throws {
        let steps = try runActions()
        XCTAssertEqual(steps.count, 9, "the launch and eight actions")
        if ProcessInfo.processInfo.environment["N60_RECORD_E39_FIXTURES"] == "1" {
            let data = try JSONSerialization.data(withJSONObject: steps, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: fixtureURL)
            return
        }
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [[String: Any]]
        let committed = try XCTUnwrap(expected)
        XCTAssertEqual(committed.count, steps.count)
        for (index, step) in steps.enumerated() where index < committed.count {
            let name = step["action"] as? String ?? "step \(index)"
            for key in ["action", "setup", "profileFile", "dirty", "error", "refusal"] {
                XCTAssertTrue(
                    (step[key] as AnyObject).isEqual(committed[index][key] as AnyObject),
                    "\(name): \(key) differs from the committed fixture")
            }
        }
    }
}
