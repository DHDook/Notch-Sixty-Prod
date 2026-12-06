import Foundation
import XCTest
@testable import NotchSixty

/// E31 S7 (design note 8): configuration snapshots as Blind Listening sides. Eligibility and the named refusals, the
/// level match through the system-side service, the page list, and that a test is session-only and never arms anything.
@MainActor
final class SnapshotComparisonTests: XCTestCase {
    private struct Fixture {
        let rig: OfflineSetupRig
        let store: ConfigurationSnapshotStore
        let service: ConfigurationSnapshotService
    }

    private func makeFixture() throws -> Fixture {
        let rig = try OfflineSetupRig(rate: 48_000)
        addTeardownBlock { rig.tearDown() }
        let store = ConfigurationSnapshotStore(url: rig.root.appendingPathComponent("snapshots.json"))
        return Fixture(rig: rig, store: store, service: ConfigurationSnapshotService(engine: rig.engine, profiles: rig.profiles, store: store))
    }

    /// The running system as the engine boundary reports it: the profile controller's own capture.
    private func context(_ rig: OfflineSetupRig, refusal: String? = nil) -> SystemAuditionContext {
        let running = rig.profiles.captureSystemState()
        return SystemAuditionContext(
            running: running, speakerRouting: running.speakerRouting, programLanes: 2, subwoofers: 0, refusal: refusal)
    }

    private func sides(_ f: Fixture, context: SystemAuditionContext?) -> [ComparisonCandidate] {
        ComparisonCandidates.snapshots(
            f.store.snapshots, context: context, outputUID: f.rig.engine.routeConfiguration.selectedOutputUID,
            rack: f.rig.profiles.captureContentState().audioUnitRack,
            resolve: { ConfigurationSnapshotHash.resolve($0, engine: f.rig.engine, profiles: f.rig.profiles) })
    }

    private func setPreamp(_ rig: OfflineSetupRig, _ db: Double) throws {
        var gain = rig.engine.gainConfiguration
        gain.inputPreampDB = db
        try rig.engine.replaceGainConfiguration(gain)
    }

    func testSnapshotsAreSystemSidesAndOtherOutputsAreRefusedWithTheReason() throws {
        let f = try makeFixture()
        let evening = f.service.save(named: "Evening")
        var elsewhere = f.service.capture(name: "Elsewhere")
        elsewhere.outputDeviceUID = "another-output"
        f.store.add(elsewhere)
        var rack = f.service.capture(name: "Rack")
        rack.content.audioUnitRack = AudioUnitRackConfiguration(slots: [])
        f.store.add(rack)
        var gone = f.service.capture(name: "Gone")
        gone.correction = ConfigurationSnapshotCorrection(kind: .filter, sha256: "deadbeef", label: "Room correction filter")
        f.store.add(gone)

        let list = sides(f, context: context(f.rig))
        func side(_ id: UUID) throws -> ComparisonCandidate { try XCTUnwrap(list.first { $0.kind == .snapshot(id) }) }
        let playable = try side(evening.id)
        XCTAssertNil(playable.unavailableReason)
        XCTAssertTrue(playable.isSystemSide)
        XCTAssertEqual(playable.name, "Snapshot: Evening")
        XCTAssertNil(playable.systemOverride, "the same system plays with no override; the content differs")
        XCTAssertEqual(playable.state, ContentABAuditionState(contentState: evening.content))
        XCTAssertEqual(try side(elsewhere.id).unavailableReason, "Elsewhere was taken on a different output")
        XCTAssertEqual(try side(rack.id).unavailableReason, "Rack uses a different plug-in rack")
        XCTAssertEqual(try side(gone.id).unavailableReason, "Gone uses a room correction that is no longer stored")
        XCTAssertEqual(Set(list.map(\.id)).count, list.count, "one id per snapshot")

        // No playback, or treatment armed: every snapshot is greyed with the one reason, never played.
        XCTAssertTrue(sides(f, context: nil).allSatisfy { $0.unavailableReason == "Start playback with music to compare snapshots." })
        let armed = "Turn off room treatment to compare system settings."
        XCTAssertTrue(sides(f, context: context(f.rig, refusal: armed)).allSatisfy { $0.unavailableReason == armed })
    }

    func testASnapshotWithAnotherCrossoverPlaysItThroughTheOverride() throws {
        let f = try makeFixture()
        var bass = f.rig.engine.bassManagementConfiguration
        bass.frequencyHz = 120
        try f.rig.profiles.replaceSelectedSystemBassManagement(bass)
        let saved = f.service.save(named: "Crossover 120")
        bass.frequencyHz = 80
        try f.rig.profiles.replaceSelectedSystemBassManagement(bass)

        let side = try XCTUnwrap(sides(f, context: context(f.rig)).first { $0.kind == .snapshot(saved.id) })
        XCTAssertNil(side.unavailableReason)
        XCTAssertEqual(side.systemOverride?.bassManagement?.frequencyHz, 120)
    }

    func testTwoSnapshotsAreLevelMatchedWithinTheToleranceAndTheTestIsSessionOnly() async throws {
        let f = try makeFixture()
        try setPreamp(f.rig, -6)
        let quiet = f.service.save(named: "Quiet")
        try setPreamp(f.rig, -2)
        let loud = f.service.save(named: "Loud")
        try setPreamp(f.rig, -4)
        let storedBefore = f.store.snapshots
        let contentBefore = f.rig.profiles.captureContentState()
        let systemBefore = f.rig.profiles.captureSystemState()

        // The fake engine boundary measures each side's level from its preamp (the built-graph analysis is covered by
        // SystemAuditionSidesTests at the eight rates).
        let current = ContentABAuditionState(contentState: contentBefore)
        let player = FakeSystemPlayer(current: current, rate: 48_000) { content, _ in
            AuditionSideAnalysis(latencyFrames: 0, powerRatio: pow(10, content.inputPreampDB / 10), isApproximate: false)
        }
        player.context = context(f.rig)
        let history = BlindTestHistoryStore(url: f.rig.root.appendingPathComponent("history.json"))
        let model = BlindLiveModel(profiles: f.rig.profiles, history: history, player: player, snapshots: f.store)
        model.switchHold = 0
        model.trialCount = 12
        let a = try XCTUnwrap(model.candidates.first { $0.kind == .snapshot(quiet.id) })
        let b = try XCTUnwrap(model.candidates.first { $0.kind == .snapshot(loud.id) })
        XCTAssertNil(a.unavailableReason)
        XCTAssertNil(b.unavailableReason)
        model.sideAID = a.id
        model.sideBID = b.id
        model.start()
        await model.awaitPreparation()
        let service = try XCTUnwrap(model.service, model.error ?? "no service")
        service.select(.a)
        service.select(.b)
        let playedA = try XCTUnwrap(player.appliedSides.first { $0.content.inputPreampDB == -6 })
        let playedB = try XCTUnwrap(player.appliedSides.first { $0.content.inputPreampDB == -2 })
        XCTAssertEqual(
            -6 + playedA.attenuationDB, -2 + playedB.attenuationDB, accuracy: ComparisonLevelMatch.toleranceDB,
            "the louder snapshot is trimmed to the quieter")
        XCTAssertLessThan(playedB.attenuationDB, 0)
        model.stop()

        // Session-only: the last apply puts back what was playing, and nothing stored changed.
        let last = try XCTUnwrap(player.appliedSides.last)
        XCTAssertEqual(last.content, current)
        XCTAssertNil(last.override)
        XCTAssertEqual(f.store.snapshots, storedBefore, "the snapshot store is not written")
        XCTAssertEqual(f.rig.profiles.captureContentState(), contentBefore, "the live content is not restored from a snapshot")
        XCTAssertEqual(f.rig.profiles.captureSystemState(), systemBefore)
    }

    func testTheSnapshotSidesAppearOnlyWhenThePageIsGivenTheStore() throws {
        let f = try makeFixture()
        let saved = f.service.save(named: "Evening")
        let player = FakeSystemPlayer(current: ContentABAuditionState(contentState: f.rig.profiles.captureContentState()), rate: 48_000) { _, _ in
            AuditionSideAnalysis(latencyFrames: 0, powerRatio: 1, isApproximate: false)
        }
        player.context = context(f.rig)
        let history = BlindTestHistoryStore(url: f.rig.root.appendingPathComponent("history.json"))
        let off = BlindLiveModel(profiles: f.rig.profiles, history: history, player: player)
        XCTAssertFalse(off.candidates.contains { $0.kind == .snapshot(saved.id) }, "flag off: no store, no snapshot sides")
        let on = BlindLiveModel(profiles: f.rig.profiles, history: history, player: player, snapshots: f.store)
        XCTAssertTrue(on.candidates.contains { $0.kind == .snapshot(saved.id) })
    }
}
