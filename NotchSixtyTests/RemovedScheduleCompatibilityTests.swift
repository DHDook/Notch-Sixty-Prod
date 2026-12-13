import XCTest
@testable import NotchSixty

/// E38 (owner, 12 Dec 2026): profile schedules were removed from v1 (parked in V2). Files and backups saved by earlier
/// builds carry a `schedule` object; they must still load, and the object is ignored.
@MainActor
final class RemovedScheduleCompatibilityTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let oldSchedule: [String: Any] = [
        "isEnabled": true,
        "entries": [[
            "id": UUID().uuidString, "hour": 22, "minute": 15, "weekdays": [6, 7],
            "action": ["nightMode": ["_0": true]],
        ]],
        "lastConsumed": 1_000.0,
    ]

    private func injectSchedule(into data: Data) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["schedule"] = oldSchedule
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testProfileFileWithOldScheduleLoadsAndIgnoresIt() throws {
        let url = root.appendingPathComponent("p.json")
        let first = ProductProfileController(engine: AudioIOEngine(), storageURL: url)
        let id = first.saveCurrentContentPreset(named: "Cinema Night")
        try injectSchedule(into: Data(contentsOf: url)).write(to: url)

        let second = ProductProfileController(engine: AudioIOEngine(), storageURL: url)
        XCTAssertTrue(second.contentPresets.contains { $0.id == id })
        XCTAssertEqual(second.selectedContentPresetID, id)
    }

    func testBackupSnapshotWithOldScheduleRestoresAndIgnoresIt() throws {
        let source = ProductProfileController(
            engine: AudioIOEngine(), storageURL: root.appendingPathComponent("a.json"))
        let id = source.saveCurrentContentPreset(named: "Daytime")
        let data = try injectSchedule(into: JSONEncoder().encode(source.makeBackupSnapshot()))
        let snapshot = try JSONDecoder().decode(ProductProfileBackupSnapshot.self, from: data)

        let target = ProductProfileController(
            engine: AudioIOEngine(), storageURL: root.appendingPathComponent("b.json"))
        _ = try target.restoreBackupSnapshot(snapshot)
        XCTAssertTrue(target.contentPresets.contains { $0.id == id })
    }

    func testNewFilesCarryNoScheduleKey() throws {
        let url = root.appendingPathComponent("c.json")
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: url)
        _ = profiles.saveCurrentContentPreset(named: "Daytime")
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("\"schedule\""))
    }
}
