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
        var slots: [AudioUnitRackSlotState] = []
        var levelSwitchboard: AudioUnitLiveRackSwitchboard?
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
            rack: rack, match: .measuredRack(inputPower: 0.01, outputPower: 0.02), kind: kind, trialCount: 12, playbackUnavailableReason: playback,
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

    func testOnlyTheLouderSideIsTurnedDown() throws {
        let match = try ComparisonLevelMatch.measuredRack(inputPower: 0.01, outputPower: 0.04)
        XCTAssertTrue(match.isRackMeasured)
        XCTAssertEqual(match.gainA, 0.5, accuracy: 1e-9, "the rack-on side is 6 dB louder")
        XCTAssertEqual(match.gainB, 1)
        XCTAssertTrue(match.summary.hasPrefix("Level matched by measuring the plug-in rack"))
        XCTAssertTrue(match.summary.contains("6.0 dB"))
        let quieter = try ComparisonLevelMatch.measuredRack(inputPower: 0.04, outputPower: 0.01)
        XCTAssertEqual(quieter.gainA, 1, "a rack that cuts is never turned up")
        XCTAssertEqual(quieter.gainB, 0.5, accuracy: 1e-9)
        XCTAssertThrowsError(try ComparisonLevelMatch.measuredRack(inputPower: 0, outputPower: 0.01))
    }

    // MARK: - G118: the measurement through the real live exchange

    /// A rack of one gain stage on a real exchange, fed a tone as the render thread would.
    @MainActor
    final class LiveRack: RackComparing {
        static let format = AudioUnitRackProcessingFormat(sampleRate: 48_000, channelCount: 2, maximumFramesPerSlice: 4_096)
        let gain: Float
        var amplitude: Float = 0.1
        var hasPlugins = true
        private(set) var isBypassed = false
        var slots: [AudioUnitRackSlotState] { [AudioUnitRackSlotState(id: slotID, bypassed: isBypassed)] }
        let switchboard: AudioUnitLiveRackSwitchboard
        var levelSwitchboard: AudioUnitLiveRackSwitchboard? { switchboard }
        private let slotID = UUID()
        private var time = 0
        private(set) var lastPeak: Float = 0

        init(gain: Float) throws {
            self.gain = gain
            switchboard = try AudioUnitLiveRackSwitchboard(
                format: Self.format, initialRuntime: try Self.runtime(gain: gain))
        }

        static func runtime(gain: Float) throws -> AudioUnitLiveRackRuntime {
            try AudioUnitLiveRackRuntime(
                format: format, totalLatencyFrames: 0, stages: [TestGainStage(gain: gain)], componentsBySlot: [nil])
        }

        /// Renders `buffers` of a 997 Hz tone in place, as the graph does, and keeps the last buffer's peak.
        func render(_ buffers: Int = 1) {
            var processor = switchboard.processor
            var samples = [Float](repeating: 0, count: 2 * 4_096)
            for _ in 0..<buffers {
                for frame in 0..<4_096 {
                    let value = amplitude * Float(sin(2.0 * Double.pi * 997.0 * Double(time + frame) / 48_000))
                    samples[2 * frame] = value
                    samples[2 * frame + 1] = value
                }
                let ok = samples.withUnsafeMutableBufferPointer { buffer in
                    N60AudioUnitLiveRackProcess(
                        &processor, buffer.baseAddress!, buffer.baseAddress!, 4_096, 2, Double(time))
                }
                XCTAssertTrue(ok)
                time += 4_096
            }
            lastPeak = samples.map(abs).max() ?? 0
        }

        func setBypassed(_ bypassed: Bool) async throws {
            let candidate = try Self.runtime(gain: bypassed ? 1 : gain)
            let pump = Task { @MainActor in
                while !Task.isCancelled {
                    self.render()
                    await Task.yield()
                }
            }
            defer { pump.cancel() }
            try await switchboard.transition(to: candidate)
            isBypassed = bypassed
        }
    }

    private func liveModel(_ rack: RackComparing) -> BlindLiveModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("blindRack-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        let fake = BlindLiveComparisonTests.FakePlayer(current: ContentABAuditionState(
            stereoEQ: StereoEQConfiguration(), inputPreampDB: 0, headroomAttenuationDB: 0, dynamics: DynamicsConfiguration()))
        let model = BlindLiveModel(
            profiles: profiles, history: BlindTestHistoryStore(url: root.appendingPathComponent("history.json")),
            player: fake, rack: rack)
        model.sideAID = ComparisonCandidates.rackOnID
        model.sideBID = ComparisonCandidates.rackBypassedID
        model.switchHold = 0
        model.trialCount = 12
        return model
    }

    func testARackWithSixDecibelsOfGainEndsUpMatched() async throws {
        let rack = try LiveRack(gain: 2)
        let model = liveModel(rack)
        model.rackLevelPoll = { rack.render(8) }
        model.start()
        XCTAssertTrue(model.isMeasuringRack)
        await model.awaitPreparation()
        let service = try XCTUnwrap(model.service, model.error ?? "no service")
        XCTAssertEqual(service.match.trimADB, -6.02, accuracy: 0.02)
        XCTAssertEqual(service.match.trimBDB, 0)
        rack.render(2)
        XCTAssertEqual(rack.lastPeak, 0.1, accuracy: 0.001, "rack on plays at the bypassed level")

        service.select(.b)
        while service.isSwitching {
            await Task.yield()
            service.refreshReadiness()
        }
        rack.render(2)
        XCTAssertTrue(rack.isBypassed)
        XCTAssertEqual(rack.lastPeak, 0.1, accuracy: 0.001, "bypassed plays at its own level")
        XCTAssertEqual(service.phase, .trials)

        service.close()
        for _ in 0..<20_000 where rack.isBypassed { await Task.yield() }
        try await Task.sleep(nanoseconds: 50_000_000)
        rack.render(2)
        XCTAssertEqual(rack.lastPeak, 0.2, accuracy: 0.001, "the trim is gone after the test")
    }

    func testClosingDuringASwitchBackLeavesNoTrim() async throws {
        let rack = try LiveRack(gain: 2)
        let model = liveModel(rack)
        model.rackLevelPoll = { rack.render(8) }
        model.start()
        await model.awaitPreparation()
        let service = try XCTUnwrap(model.service, model.error ?? "no service")
        service.select(.b)
        for _ in 0..<20_000 where service.isSwitching {
            await Task.yield()
            service.refreshReadiness()
        }
        XCTAssertFalse(service.isSwitching)
        service.select(.a)
        service.close()
        for _ in 0..<20_000 where rack.isBypassed { await Task.yield() }
        try await Task.sleep(nanoseconds: 50_000_000)
        rack.render(2)
        XCTAssertEqual(rack.lastPeak, 0.2, accuracy: 0.001)
    }

    func testSilenceRefusesToStart() async throws {
        let rack = try LiveRack(gain: 2)
        rack.amplitude = 0
        let model = liveModel(rack)
        model.rackLevelPoll = { rack.render(8) }
        model.start()
        await model.awaitPreparation()
        XCTAssertNil(model.service)
        XCTAssertEqual(model.error, RackComparisonError.tooQuiet.localizedDescription)
        XCTAssertFalse(model.isPreparing)
        rack.amplitude = 0.1
        rack.render(2)
        XCTAssertEqual(rack.lastPeak, 0.2, accuracy: 0.001, "no trim without a match")
    }

    func testNoRunningSessionRefuses() {
        let model = liveModel(FakeRack())
        model.start()
        XCTAssertEqual(model.error, RackComparisonError.notPlaying.localizedDescription)
        XCTAssertNil(model.service)
    }

    func testProductionRackUsesTheEnginesLiveExchange() throws {
        let engine = AudioIOEngine()
        let product = ProductController(audioEngine: engine)
        let rack = ProductRackComparing(product: product)
        XCTAssertNil(rack.levelSwitchboard)
        try engine.stageAudioUnitRackForNextStart(try LiveRack.runtime(gain: 2))
        XCTAssertNotNil(rack.levelSwitchboard)
        XCTAssertTrue(rack.levelSwitchboard === engine.stagedAudioUnitRack)
    }

    func testRequestTargetsAndModelPrefill() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("blindRack-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        let fake = BlindLiveComparisonTests.FakePlayer(current: ContentABAuditionState(
            stereoEQ: StereoEQConfiguration(), inputPreampDB: 0, headroomAttenuationDB: 0, dynamics: DynamicsConfiguration()))
        let history = BlindTestHistoryStore(url: root.appendingPathComponent("history.json"))
        let rack = try LiveRack(gain: 2)
        let model = BlindLiveModel(profiles: profiles, history: history, player: fake, rack: rack)
        model.rackLevelPoll = { rack.render(8) }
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
        await model.awaitPreparation()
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

private final class TestGainStage: AudioUnitLiveRackStageProcessing {
    let slotIndex = 0
    let component: AudioUnitComponentIdentity? = nil
    let latencyFrames = 0
    let gain: Float

    init(gain: Float) { self.gain = gain }

    func process(
        inputInterleaved: UnsafePointer<Float>, outputInterleaved: UnsafeMutablePointer<Float>,
        frameCount: Int, channelCount: Int, sampleTime: Double
    ) -> AudioUnitLiveRackStageResult {
        for index in 0..<frameCount * channelCount { outputInterleaved[index] = inputInterleaved[index] * gain }
        return .success
    }
}
