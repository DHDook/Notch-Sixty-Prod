import Foundation
import XCTest
@testable import NotchSixty

/// E31 S6: named configuration snapshots over a real engine and profile controller (no Core Audio session runs offline).
@MainActor
final class ConfigurationSnapshotTests: XCTestCase {
    private struct Fixture {
        let rig: OfflineSetupRig
        let store: ConfigurationSnapshotStore
        let service: ConfigurationSnapshotService
        let storeURL: URL
    }

    private func makeFixture() throws -> Fixture {
        let rig = try OfflineSetupRig(rate: 48_000)
        addTeardownBlock { rig.tearDown() }
        let url = rig.root.appendingPathComponent("snapshots.json")
        let store = ConfigurationSnapshotStore(url: url)
        return Fixture(
            rig: rig, store: store,
            service: ConfigurationSnapshotService(engine: rig.engine, profiles: rig.profiles, store: store), storeURL: url)
    }

    /// Changes every covered group: level, protection, bass crossover, routing.
    private func changeEverything(_ rig: OfflineSetupRig, seed: Double) throws {
        var gain = rig.engine.gainConfiguration
        gain.outputGainDB = -seed
        gain.inputPreampDB = -seed / 2
        try rig.engine.replaceGainConfiguration(gain)
        var dynamics = rig.engine.dynamicsConfiguration
        dynamics.limiter.ceilingDB = -seed
        try rig.engine.replaceDynamicsConfiguration(dynamics)
        var bass = rig.engine.bassManagementConfiguration
        bass.frequencyHz = 60 + seed * 10
        try rig.profiles.replaceSelectedSystemBassManagement(bass)
        var way = RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: 0))
        way.name = "Way"
        way.delayMilliseconds = seed
        try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingConfiguration(
            enabled: false,
            speakers: [RoutedSpeaker(name: "Left", source: RoutingSource(kind: .program, index: 0), ways: [way])]))
    }

    func testRestoreGivesEqualConfigurationAndSavesBeforeSnapshot() throws {
        let f = try makeFixture()
        try changeEverything(f.rig, seed: 2)
        let saved = f.service.save(named: "Evening")
        let atSave = saved.configuration

        try changeEverything(f.rig, seed: 5)
        let changed = f.service.capture(name: "x").configuration
        XCTAssertNotEqual(changed, atSave)

        let before = try f.service.restore(saved.id)
        XCTAssertEqual(f.service.capture(name: "x").configuration, atSave, "restore gives an equal configuration")
        XCTAssertEqual(before.name, "Before restoring Evening")
        XCTAssertTrue(before.automatic)
        XCTAssertEqual(before.configuration, changed, "the automatic snapshot holds what was live")

        // Restore can always be reversed.
        try f.service.restore(before.id)
        XCTAssertEqual(f.service.capture(name: "x").configuration, changed)
    }

    func testRestoreAppliesThroughTheNormalSettersAndRoutesSpeakerRouting() throws {
        let f = try makeFixture()
        try changeEverything(f.rig, seed: 3)
        let saved = f.service.save(named: "A")
        try changeEverything(f.rig, seed: 6)
        try f.service.restore(saved.id)
        XCTAssertEqual(f.rig.engine.gainConfiguration.outputGainDB, -3)
        XCTAssertEqual(f.rig.engine.dynamicsConfiguration.limiter.ceilingDB, -3)
        XCTAssertEqual(f.rig.engine.speakerRoutingConfiguration?.speakers.first?.ways.first?.delayMilliseconds, 3)
    }

    func testMissingCorrectionRefusesTheWholeRestoreAndChangesNothing() throws {
        let f = try makeFixture()
        var snapshot = f.service.save(named: "Needs filter")
        snapshot.correction = ConfigurationSnapshotCorrection(kind: .filter, sha256: "deadbeef", label: "Room correction filter")
        f.store.remove(snapshot.id)
        f.store.add(snapshot)
        try changeEverything(f.rig, seed: 4)
        let live = f.service.capture(name: "x").configuration
        let count = f.store.snapshots.count

        XCTAssertThrowsError(try f.service.restore(snapshot.id)) { error in
            let refused = error as? ConfigurationSnapshotRestoreRefused
            XCTAssertEqual(refused?.reasons, [.correctionMissing(label: "Room correction filter")])
        }
        XCTAssertEqual(f.service.capture(name: "x").configuration, live, "nothing changed")
        XCTAssertEqual(f.store.snapshots.count, count, "no automatic snapshot is left behind")
    }

    func testDifferentOutputIsRefusedWithTheReasonNamed() throws {
        let f = try makeFixture()
        var snapshot = f.service.save(named: "Other DAC")
        snapshot.outputDeviceUID = "some-other-output"
        f.store.remove(snapshot.id)
        f.store.add(snapshot)
        XCTAssertThrowsError(try f.service.restore(snapshot.id)) { error in
            let refused = error as? ConfigurationSnapshotRestoreRefused
            XCTAssertEqual(refused?.reasons, [.differentOutput(snapshot: "some-other-output", current: OfflineSetupRig.outputUID)])
            XCTAssertTrue(refused?.errorDescription?.contains("different output") == true)
        }
    }

    func testQuietZoneSettingsAreNeverCapturedOrRestored() throws {
        let f = try makeFixture()
        var quiet = ActiveQuietZoneConfiguration()
        quiet.enabled = true
        try f.rig.profiles.replaceSelectedSystemActiveQuietZone(quiet)
        let saved = f.service.save(named: "With ANC settings")
        XCTAssertNil(saved.system.activeQuietZone)
        XCTAssertNil(saved.system.ambientCompensation)
        let json = try String(decoding: ConfigurationSnapshotStore.encoder().encode(saved), as: UTF8.self)
        XCTAssertFalse(json.contains("activeQuietZone"))
        XCTAssertFalse(json.lowercased().contains("treatmentarm"), "no arm state is stored")
        XCTAssertFalse(json.lowercased().contains("authori"), "no authorisation is stored")

        quiet.enabled = false
        try f.rig.profiles.replaceSelectedSystemActiveQuietZone(quiet)
        try f.service.restore(saved.id)
        XCTAssertEqual(f.rig.profiles.selectedSystemProfile?.state.activeQuietZone?.enabled, false, "restore never turns it on")
    }

    func testVersionOneFileWithUnknownFutureFieldsDecodesAndNewerVersionsAreSkipped() throws {
        let f = try makeFixture()
        let saved = f.service.save(named: "Keep")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: ConfigurationSnapshotStore.encoder().encode(saved)) as? [String: Any])
        object["futureField"] = ["a": 1]
        var newer = object
        newer["schemaVersion"] = ConfigurationSnapshot.currentSchemaVersion + 1
        newer["id"] = UUID().uuidString
        let data = try JSONSerialization.data(withJSONObject: [object, newer, ["broken": true]])
        let url = f.rig.root.appendingPathComponent("future.json")
        try data.write(to: url)
        let reloaded = ConfigurationSnapshotStore(url: url)
        XCTAssertEqual(reloaded.snapshots.map(\.id), [saved.id])
        XCTAssertEqual(reloaded.snapshots.first?.configuration, saved.configuration)
    }

    func testRenameDeleteAndPersistence() throws {
        let f = try makeFixture()
        let saved = f.service.save(named: "One")
        f.service.rename(saved.id, to: "  Two ")
        XCTAssertEqual(ConfigurationSnapshotStore(url: f.storeURL).snapshots.first?.name, "Two")
        f.service.delete(saved.id)
        XCTAssertTrue(ConfigurationSnapshotStore(url: f.storeURL).snapshots.isEmpty)
    }

    func testAutomaticSnapshotsAreCapped() throws {
        let f = try makeFixture()
        for index in 0..<(ConfigurationSnapshotStore.automaticLimit + 3) {
            f.store.add(f.service.capture(name: "auto \(index)", automatic: true))
        }
        f.service.save(named: "mine")
        XCTAssertEqual(f.store.snapshots.filter(\.automatic).count, ConfigurationSnapshotStore.automaticLimit)
        XCTAssertEqual(f.store.snapshots.filter { !$0.automatic }.count, 1)
    }

    func testSnapshotsTravelInTheBackupAndOlderBackupsStillRestore() throws {
        let f = try makeFixture()
        try changeEverything(f.rig, seed: 2)
        let saved = f.service.save(named: "In backup")
        func backup(_ store: ConfigurationSnapshotStore?, _ name: String) -> NotchSixtyBackupService {
            let dir = f.rig.root.appendingPathComponent(name, isDirectory: true)
            return NotchSixtyBackupService(
                profiles: f.rig.profiles,
                roomStore: RoomCorrectionProjectStore(rootDirectory: dir.appendingPathComponent("room", isDirectory: true)),
                labStore: SpeakerMeasurementLabSessionStore(rootDirectory: dir.appendingPathComponent("lab", isDirectory: true)),
                binauralStore: BinauralProfileAssetStore(rootURL: dir.appendingPathComponent("binaural", isDirectory: true)),
                snapshotStore: store)
        }
        let prefs = NotchSixtyBackupPreferences(appearance: "light", presence: "tray", volumeStepResolution: 64)
        let data = try backup(f.store, "one").exportData(preferences: prefs, appVersion: "1", appBuild: "1")
        let target = ConfigurationSnapshotStore(url: f.rig.root.appendingPathComponent("dst.json"))
        let restorer = backup(target, "two")
        XCTAssertEqual(try restorer.inspect(data).configurationSnapshots?.map(\.id), [saved.id])
        _ = try restorer.restore(data)
        XCTAssertEqual(target.snapshots.first?.configuration, saved.configuration)

        let none = ConfigurationSnapshotStore(url: f.rig.root.appendingPathComponent("none.json"))
        let older = try backup(none, "three").exportData(preferences: prefs, appVersion: "1", appBuild: "1")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: older) as? [String: Any])
        XCTAssertNil(object["configurationSnapshots"])
        _ = try restorer.restore(older)
        XCTAssertEqual(target.snapshots.count, 1, "restoring an older backup keeps the list")
    }
}
