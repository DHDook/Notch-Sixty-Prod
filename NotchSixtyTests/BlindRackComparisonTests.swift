import XCTest
@testable import NotchSixty

/// E33 S24 (G80, G46): the Plug-ins rack as a Blind Listening side. Rack on against the whole rack bypassed, switched
/// through the rack transaction, restored on every exit; the entry request fills the page's sides.
@MainActor
final class BlindRackComparisonTests: XCTestCase {
    @MainActor
    final class FakeRack: RackComparing {
        var hasPlugins = true
        var isBypassed = false
        var fail = false
        private(set) var calls: [Bool] = []
        func setBypassed(_ bypassed: Bool) async throws {
            await Task.yield()
            if fail { throw RackComparisonError.switching }
            calls.append(bypassed)
            isBypassed = bypassed
        }
    }

    private func service(
        _ rack: FakeRack, kind: BlindComparisonService.Kind = .abx, playback: @escaping () -> String? = { nil }
    ) throws -> BlindComparisonService {
        try BlindLiveComparison.makeRackService(
            rack: rack, kind: kind, trialCount: 12, playbackUnavailableReason: playback,
            initialAssignment: false, nextAssignment: { false }, switchHold: 0)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func testSidesSwitchTheRackAndCloseRestoresIt() async throws {
        let rack = FakeRack()
        let service = try service(rack)
        service.select(.b)
        await settle()
        XCTAssertEqual(rack.calls, [true], "side B is the bypassed rack")
        XCTAssertTrue(rack.isBypassed)
        service.select(.a)
        await settle()
        XCTAssertEqual(rack.calls, [true, false])
        service.select(.b)
        await settle()
        service.close()
        await settle()
        XCTAssertFalse(rack.isBypassed, "the rack is back as it started")
        XCTAssertEqual(rack.calls.last, false)
    }

    func testSecondSwitchWhileBusyIsRefused() async throws {
        let rack = FakeRack()
        let service = try service(rack)
        service.select(.b)
        XCTAssertTrue(service.isSwitching, "switch in flight")
        service.select(.a)
        XCTAssertEqual(service.message, "Wait for the switch to finish.")
        await settle()
        XCTAssertEqual(rack.calls, [true])
    }

    func testFailedSwitchEndsTheTestAndRestores() async throws {
        let rack = FakeRack()
        let service = try service(rack)
        rack.fail = true
        service.select(.b)
        await settle()
        rack.fail = false
        service.refreshReadiness()
        guard case .ended(let reason) = service.phase else { return XCTFail("expected ended, got \(service.phase)") }
        XCTAssertTrue(reason.contains("could not be switched"))
    }

    func testPlaybackLossEndsTheTest() throws {
        let rack = FakeRack()
        var reason: String?
        let service = try service(rack, playback: { reason })
        reason = "Start playback with music to compare by ear."
        service.refreshReadiness()
        XCTAssertEqual(service.phase, .ended("Start playback with music to compare by ear."))
    }

    func testRefusals() {
        let empty = FakeRack()
        empty.hasPlugins = false
        XCTAssertThrowsError(try service(empty)) { XCTAssertEqual($0 as? RackComparisonError, .noPlugins) }
        let bypassed = FakeRack()
        bypassed.isBypassed = true
        XCTAssertThrowsError(try service(bypassed)) { XCTAssertEqual($0 as? RackComparisonError, .alreadyBypassed) }
    }

    func testLevelIsPlainlyNotMatched() throws {
        let service = try service(FakeRack())
        XCTAssertTrue(service.match.isRackUnmatched)
        XCTAssertTrue(service.match.summary.hasPrefix("Level is not matched"))
        XCTAssertEqual(service.match.trimADB, 0)
        XCTAssertEqual(service.match.trimBDB, 0)
    }

    func testRequestTargetsAndModelPrefill() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("blindRack-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        let fake = BlindLiveComparisonTests.FakePlayer(current: ContentABAuditionState(
            stereoEQ: StereoEQConfiguration(), inputPreampDB: 0, headroomAttenuationDB: 0, dynamics: DynamicsConfiguration()))
        let history = BlindTestHistoryStore(url: root.appendingPathComponent("history.json"))
        let rack = FakeRack()
        let model = BlindLiveModel(profiles: profiles, history: history, player: fake, rack: rack)
        XCTAssertTrue(model.candidates.contains { $0.kind == .rackOn })
        model.prefillFromRemote(target: .rack)
        XCTAssertEqual(model.sideAID, ComparisonCandidates.rackOnID)
        XCTAssertEqual(model.sideBID, ComparisonCandidates.rackBypassedID)
        model.prefillFromRemote()
        XCTAssertEqual(model.sideAID, "current")

        BlindListeningRequest.shared.requestRack()
        XCTAssertEqual(BlindListeningRequest.shared.target, .rack)
        XCTAssertTrue(BlindListeningRequest.shared.pending)
        BlindListeningRequest.shared.take()
        BlindListeningRequest.shared.request()
        XCTAssertEqual(BlindListeningRequest.shared.target, .content)
        BlindListeningRequest.shared.take()

        // A rack side against a content side is refused.
        model.sideAID = ComparisonCandidates.rackOnID
        model.sideBID = "off"
        model.start()
        XCTAssertNil(model.service)
        XCTAssertEqual(model.error, RackComparisonError.mixedSides.localizedDescription)

        // Both rack sides start a test whose record names them.
        model.sideAID = ComparisonCandidates.rackBypassedID
        model.sideBID = ComparisonCandidates.rackOnID
        model.switchHold = 0
        model.trialCount = 12
        model.start()
        XCTAssertNotNil(model.service, model.error ?? "no service")
        model.stop()
    }

    func testNoRackSidesWhenRackIsEmpty() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("blindRack-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        let fake = BlindLiveComparisonTests.FakePlayer(current: ContentABAuditionState(
            stereoEQ: StereoEQConfiguration(), inputPreampDB: 0, headroomAttenuationDB: 0, dynamics: DynamicsConfiguration()))
        let rack = FakeRack()
        rack.hasPlugins = false
        let model = BlindLiveModel(profiles: profiles, history: BlindTestHistoryStore(url: root.appendingPathComponent("h.json")), player: fake, rack: rack)
        XCTAssertFalse(model.candidates.contains { $0.isRackSide })
    }
}
