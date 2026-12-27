import XCTest
@testable import NotchSixty

/// E39 S6c part 2 (G123): the device offsets kept for this Mac travel in a backup and are erased with the measured data.
@MainActor
final class E39DeviceOffsetBackupTests: XCTestCase {
    private let flags = FeatureFlags()
    private var suites: [String] = []
    private var root: URL!

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("E39Backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        flags.resetOverrides()
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor private struct Mac {
        let engine: AudioIOEngine, profiles: ProductProfileController, defaults: UserDefaults
        var table: DeviceOffsetTable? { UserDefaultsMasterVolumeStore(defaults: defaults).deviceOffsetTable() }
        func keep(_ table: DeviceOffsetTable) { UserDefaultsMasterVolumeStore(defaults: defaults).storeDeviceOffsetTable(table) }
    }

    private struct Devices: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] {
            [AudioOutputDevice(
                deviceID: 1, uid: "A", name: "Desk DAC", nominalSampleRate: 48_000,
                availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)]
        }
    }

    private func mac() throws -> Mac {
        let suite = testSuiteName("E39Backup-\(UUID().uuidString)")
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let engine = AudioIOEngine(deviceCatalog: Devices(), masterVolumeStore: UserDefaultsMasterVolumeStore(defaults: defaults))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "A")
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("\(suite).json"))
        return Mac(engine: engine, profiles: profiles, defaults: defaults)
    }

    private func aggregate(_ device: String, _ seconds: Double, at time: Double) -> AggregateOffsetRecord {
        AggregateOffsetRecord(
            referenceUID: "A", deviceUID: device, sampleRate: 48_000, offsetSeconds: seconds, spreadFrames: 0.1,
            measuredAt: Date(timeIntervalSince1970: time))
    }

    private func table(_ records: [AggregateOffsetRecord]) -> DeviceOffsetTable {
        var table = DeviceOffsetTable()
        records.forEach { table.storeAggregate($0) }
        return table
    }

    private func seconds(_ mac: Mac, _ device: String) -> Double? {
        mac.table?.aggregateOffsetSeconds(referenceUID: "A", deviceUID: device, sampleRate: 48_000)
    }

    func testABackupCarriesTheOffsetsAndTheNewerMeasurementWins() throws {
        let old = try mac(), new = try mac()
        var kept = table([aggregate("B", 0.002, at: 200), aggregate("C", 0.003, at: 100)])
        kept.startBaselines = []
        kept.records = [DeviceOffsetRecord(
            masterUID: "A", masterRate: 48_000, satelliteUID: "B", satelliteRate: 48_000, residualSeconds: 0.0004,
            spreadMasterFrames: 0.1, measuredAt: Date(timeIntervalSince1970: 100))]
        old.keep(kept)
        let backup = old.profiles.makeBackupSnapshot()
        XCTAssertNil(try XCTUnwrap(backup.deviceOffsets).startBaselines, "this Mac's own starts stay behind")

        // Through a file, in the documented format.
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(backup)
        let schemas = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("schemas", isDirectory: true)
        XCTAssertEqual(try JSONSchemaChecker(schemasDirectory: schemas).violations(
            of: JSONSerialization.jsonObject(with: data), schemaFile: "profile-snapshot.v1.schema.json"), [])
        let read = try decoder.decode(ProductProfileBackupSnapshot.self, from: data)

        new.keep(table([aggregate("B", 0.001, at: 100), aggregate("C", 0.009, at: 300)]))
        _ = try new.profiles.restoreBackupSnapshot(read)
        XCTAssertEqual(seconds(new, "B"), 0.002, "the backup's is newer")
        XCTAssertEqual(seconds(new, "C"), 0.009, "this Mac's is newer")
        XCTAssertEqual(new.table?.records, kept.records)
    }

    func testValuesNoMeasurementGivesAreNotRestored() throws {
        let mac = try mac()
        var backup = mac.profiles.makeBackupSnapshot()
        XCTAssertNil(backup.deviceOffsets, "nothing measured")
        backup.deviceOffsets = table([aggregate("B", 3, at: 100), aggregate("C", 0.004, at: 100)])
        _ = try mac.profiles.restoreBackupSnapshot(backup)
        XCTAssertNil(seconds(mac, "B"))
        XCTAssertEqual(seconds(mac, "C"), 0.004)
    }

    func testAnOlderBackupLeavesThisMacsOffsetsAndTheFlagDoesNotMatter() throws {
        let mac = try mac(), kept = table([aggregate("B", 0.002, at: 200)])
        mac.keep(kept)
        var backup = mac.profiles.makeBackupSnapshot()
        backup.deviceOffsets = nil
        _ = try mac.profiles.restoreBackupSnapshot(backup)
        XCTAssertEqual(mac.table, kept)
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertEqual(mac.profiles.makeBackupSnapshot().deviceOffsets, kept, "Erase removes them with the flag off too")
        backup.deviceOffsets = table([aggregate("B", 0.005, at: 900)])
        _ = try mac.profiles.restoreBackupSnapshot(backup)
        XCTAssertEqual(seconds(mac, "B"), 0.005)
    }

    /// A restore that fails and is taken back leaves the offsets as they were.
    func testARefusedRestoreChangesNothing() throws {
        let mac = try mac(), kept = table([aggregate("B", 0.002, at: 200)])
        mac.keep(kept)
        var backup = mac.profiles.makeBackupSnapshot()
        backup.deviceOffsets = table([aggregate("B", 0.005, at: 900)])
        backup.schemaVersion = 99
        XCTAssertThrowsError(try mac.profiles.restoreBackupSnapshot(backup))
        XCTAssertEqual(mac.table, kept)
    }

    func testErasingMeasuredDataErasesThem() {
        XCTAssertTrue(SettingsPreferenceKeys.measuredDataKeys.contains(UserDefaultsMasterVolumeStore.deviceOffsetsKey))
    }
}
