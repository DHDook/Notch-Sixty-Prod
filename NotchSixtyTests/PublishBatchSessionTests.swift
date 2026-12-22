import CoreAudio
import XCTest
@testable import NotchSixty

/// E31 S7 part 3 (G30, G31): publish batches on the stereo and Virtual Speakers sessions. One batch is one publication, the
/// latency readback always describes the graph that renders, a head turn made while a batch is open is kept, a build in flight
/// when a batch opens never lands over it, and a batch whose publish fails leaves the engine where it was.
@MainActor
final class PublishBatchSessionTests: XCTestCase {
    private typealias F = SignalPathFixtures
    private struct Injected: Error {}

    override func tearDown() async throws {
        AudioIOEngine.batchEndFailureForTesting = nil
    }

    // MARK: Fixtures

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_731, uid: "e31-batch", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    private func idleEngine(rate: Double) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "e31-batch")
        return engine
    }

    private struct Stereo {
        let engine: AudioIOEngine
        let session: CoreAudioTransportSession
        let host: UnifiedGraphHost
        var tally: GraphPublicationTally { session.publicationTallyForTesting }
        /// The latency the app shows: the graph's, without the inter-channel taps.
        var shownLatency: UInt32 { session.renderDiagnostics()?.latencyFrames ?? .max }

        /// Lets the render side take a new graph and finish its fade (the graph reports the longer path until then).
        func play() throws {
            let block = [Float](repeating: 0, count: 1_024)
            for _ in 0..<Int((host.spec.sampleRate * 0.2 / 1_024).rounded(.up)) {
                _ = try host.processOffline(input: [block, block], frames: block.count)
            }
        }
    }

    /// A running engine on a stereo session whose graph has the right channel 5 ms late, so its lane taps are not zero.
    private func stereo(rate: Double, delayMs: Double = 5) throws -> Stereo {
        let engine = try idleEngine(rate: rate)
        let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
        addTeardownBlock { @MainActor in session.stop(fadeOut: false) }
        XCTAssertTrue(session.publishForTesting(snapshot(rate: rate, delayMs: delayMs)), "\(rate)")
        session.markIOStartedForTesting()
        try engine.installTestingStereoSession(session)
        return Stereo(engine: engine, session: session, host: try XCTUnwrap(session.unifiedGraphHostForTesting))
    }

    private func snapshot(rate: Double, delayMs: Double = 0, gain: Float = 1) -> DSPGraphSnapshotStorage {
        let storage = DSPGraphSnapshotStorage(unityAt: rate)
        storage.value.masterGainLinear = gain
        XCTAssertTrue(N60DSPGraphSnapshotSetInterChannelDelay(&storage.value, delayMs))
        return storage
    }

    private func settle(_ what: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), "timed out: \(what)")
    }

    private func profiles(_ engine: AudioIOEngine) throws -> (ProductProfileController, ConfigurationSnapshotService) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E31S7c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        let store = ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json"))
        return (profiles, ConfigurationSnapshotService(engine: engine, profiles: profiles, store: store))
    }

    // MARK: G30: the count and the latency readback

    func testABatchIsOnePublicationAndTheLatencyFollowsTheGraphThatRendersAtEveryRate() throws {
        for rate in F.rates {
            let rig = try stereo(rate: rate)
            XCTAssertGreaterThan(rig.host.latencyFrames, 0, "the late channel is in the graph's latency at \(rate)")
            XCTAssertEqual(rig.shownLatency, 0, "and is taken out of what the app shows at \(rate)")
            let before = rig.tally
            try rig.engine.batchingGraphPublishes {
                XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 2)))
                XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate)))
                XCTAssertEqual(rig.tally, before, "a held setter is not a publication at \(rate)")
                XCTAssertEqual(rig.shownLatency, 0, "the old graph still renders, with its own taps, at \(rate)")
            }
            XCTAssertEqual(rig.tally.publications, before.publications + 1, "the batch is one publication at \(rate)")
            XCTAssertEqual(rig.tally.failures, before.failures, "\(rate)")
            try rig.play()
            XCTAssertEqual(rig.host.latencyFrames, 0, "\(rate)")

            try rig.engine.batchingGraphPublishes {
                XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 5)))
            }
            try rig.play()
            XCTAssertGreaterThan(rig.host.latencyFrames, 0, "\(rate)")
            XCTAssertEqual(rig.shownLatency, 0, "the new graph's taps arrived with it at \(rate)")
        }
    }

    func testABatchThatEndsWhereItBeganCountsNothingAndANestedCloseCountsNothingYet() throws {
        let rate = 48_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        try rig.engine.batchingGraphPublishes {
            XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, gain: 0.5)))
            XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 5)))
        }
        XCTAssertEqual(rig.tally, before, "back at the running graph: nothing was published")
        XCTAssertEqual(rig.shownLatency, 0)

        try rig.engine.batchingGraphPublishes {
            try rig.engine.batchingGraphPublishes { XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate))) }
            XCTAssertEqual(rig.tally, before, "the inner close published nothing")
        }
        XCTAssertEqual(rig.tally.publications, before.publications + 1)
        // Outside a batch every publish still counts at once.
        XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 5)))
        XCTAssertEqual(rig.tally.publications, before.publications + 2)
        XCTAssertEqual(rig.shownLatency, 0)
    }

    func testARepublishTheSessionMakesItselfInABatchIsNotCounted() throws {
        let rig = try stereo(rate: 48_000)
        let before = rig.tally
        try rig.engine.batchingGraphPublishes { rig.session.setAnalyserTapsInstalled(true) }
        XCTAssertTrue(rig.host.spec.stages.contains { $0.kind == N60_STAGE_ANALYSER_TAP_EQ.rawValue })
        XCTAssertEqual(rig.tally, before, "only `publishDSPGraph` counts, in a batch as outside one")
    }

    func testAHeavyBatchCountsWhenItsBuildSwapsInAndKeepsTheOldLatencyUntilThen() async throws {
        for rate in [44_100.0, 96_000.0, 384_000.0] {
            let rig = try stereo(rate: rate)
            let before = rig.tally
            rig.host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            rig.host.deferredSwapGateForTesting = gate
            try rig.engine.batchingGraphPublishes { XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate))) }
            for _ in 0..<50 { await Task.yield() }
            XCTAssertEqual(rig.tally, before, "still building at \(rate)")
            XCTAssertEqual(rig.shownLatency, 0, "the old graph renders while the new one builds at \(rate)")
            gate.signal()
            try await settle("the build at \(rate)") { rig.tally.publications == before.publications + 1 }
            XCTAssertEqual(rig.tally.failures, before.failures)
            try rig.play()
            XCTAssertEqual(rig.host.latencyFrames, 0, "\(rate)")
            XCTAssertEqual(rig.shownLatency, 0, "\(rate)")
            // The next graph has taps again, so a readback left behind by the build would show.
            rig.host.deferredSwapGateForTesting = nil
            try rig.engine.batchingGraphPublishes { XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 5))) }
            try await settle("the second build at \(rate)") { rig.tally.publications == before.publications + 2 }
            try rig.play()
            XCTAssertGreaterThan(rig.host.latencyFrames, 0)
            XCTAssertEqual(rig.shownLatency, 0, "\(rate)")
        }
    }

    func testAFailedHeavyBatchIsRepairedAsOnePublication() async throws {
        let rate = 96_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        rig.host.offCallerBuildFloats = 0
        rig.host.deferredBuildFailureForTesting = Injected()
        try rig.engine.batchingGraphPublishes { XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, gain: 0.5))) }
        try await settle("the repair") { rig.tally.publications == before.publications + 1 }
        XCTAssertEqual(rig.tally.failures, before.failures)
        try rig.play()
        XCTAssertEqual(rig.host.latencyFrames, 0, "the committed graph went out in step")
        XCTAssertNil(rig.engine.lastErrorDescription)
    }

    /// The repair of a failed build lands inside a newer batch: that batch holds it, and publishes and counts it once.
    func testAFailedBuildWhoseRepairANewerBatchHoldsIsCountedByThatBatch() async throws {
        let rate = 48_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        rig.host.offCallerBuildFloats = 0
        rig.host.deferredBuildFailureForTesting = Injected()
        try rig.engine.batchingGraphPublishes { XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate))) }
        XCTAssertTrue(rig.host.waitForDeferredBuilds())  // it failed; its report waits for the main actor
        rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
        XCTAssertTrue(rig.host.beginPublishBatch())
        try await settle("the held repair") { rig.session.heldGraphPublication != nil }
        XCTAssertEqual(rig.session.heldGraphPublication?.counted, true, "the failed publication moved to the open batch")
        XCTAssertEqual(rig.tally, before)
        let held = rig.session.heldGraphPublication
        rig.session.endHeldPublication(held, Result { try rig.host.endPublishBatch() })
        XCTAssertEqual(rig.tally.publications, before.publications + 1)
        XCTAssertEqual(rig.tally.failures, before.failures)
        XCTAssertNil(rig.session.heldGraphPublication)
    }

    func testABatchWhoseSessionStoppedWhileItBuiltIsOneFailure() async throws {
        let rate = 48_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        rig.host.offCallerBuildFloats = 0
        let gate = DispatchSemaphore(value: 0)
        rig.host.deferredSwapGateForTesting = gate
        rig.host.deferredBuildFailureForTesting = Injected()
        try rig.engine.batchingGraphPublishes { XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate))) }
        rig.session.stop(fadeOut: false)
        gate.signal()
        try await settle("the failure") { rig.tally.failures == before.failures + 1 }
        XCTAssertEqual(rig.tally.publications, before.publications)
    }

    // MARK: G31: a publish that fails at the batch's end

    func testAFailedBatchEndCountsOnceAndKeepsTheOldGraphAndItsLatency() throws {
        let rate = 48_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally, running = rig.host.spec
        AudioIOEngine.batchEndFailureForTesting = Injected()
        XCTAssertThrowsError(try rig.engine.batchingGraphPublishes {
            XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate)))
        }) { XCTAssertTrue($0 is GraphPublishBatchFailure) }
        XCTAssertEqual(rig.tally.failures, before.failures + 1)
        XCTAssertEqual(rig.tally.publications, before.publications)
        XCTAssertEqual(rig.host.spec, running)
        XCTAssertEqual(rig.shownLatency, 0, "the old graph's taps stay")
        XCTAssertNil(rig.session.heldGraphPublication)
    }

    private func setLevels(_ engine: AudioIOEngine, output: Double, delayMs: Double) throws {
        var gain = engine.gainConfiguration
        gain.outputGainDB = output
        try engine.replaceGainConfiguration(gain)
        try engine.setInterChannelDelayMs(delayMs)
    }

    /// What a restore, a Playback System switch and the recovery apply leave behind when the final publish fails: the engine
    /// and the graph are where they were, the error is told, and the same change works on the next try as one publish.
    func testARestoreASwitchAndARecoveryApplyPutTheirStateBackWhenThePublishFailsAtEveryRate() throws {
        for rate in F.rates {
            let rig = try stereo(rate: rate, delayMs: 0)
            let (profiles, snapshots) = try profiles(rig.engine)
            try profiles.applySelectedLayersNow()  // the default sound preset, so every layer matches the engine from here
            try setLevels(rig.engine, output: -3, delayMs: 1)
            let saved = snapshots.save(named: "A")
            let first = profiles.saveCurrentSystemProfile(named: "First")
            let specA = rig.host.spec
            try setLevels(rig.engine, output: -9, delayMs: 3)
            let second = profiles.saveCurrentSystemProfile(named: "Second")
            let specB = rig.host.spec
            XCTAssertNotEqual(specA, specB)

            func unchanged(_ what: String) {
                XCTAssertEqual(rig.host.spec, specB, "\(what): the old graph renders at \(rate)")
                XCTAssertEqual(rig.engine.gainConfiguration.outputGainDB, -9, "\(what) at \(rate)")
                XCTAssertEqual(rig.engine.playbackControlConfiguration.interChannelDelayMs, 3, "\(what) at \(rate)")
                XCTAssertFalse(rig.host.publishBatchOpen, "\(what) at \(rate)")
                XCTAssertEqual(rig.engine.lifecycleState, .running)
            }

            AudioIOEngine.batchEndFailureForTesting = Injected()
            XCTAssertThrowsError(try snapshots.restore(saved.id)) { XCTAssertTrue($0 is GraphPublishBatchFailure, "\($0)") }
            XCTAssertNil(AudioIOEngine.batchEndFailureForTesting, "the restore reached its publish at \(rate)")
            unchanged("restore")

            AudioIOEngine.batchEndFailureForTesting = Injected()
            profiles.selectSystemProfile(first)
            XCTAssertNil(AudioIOEngine.batchEndFailureForTesting, "the switch reached its publish at \(rate)")
            XCTAssertNotNil(profiles.lastErrorDescription, "\(rate)")
            XCTAssertEqual(profiles.selectedSystemProfileID, second, "\(rate)")
            unchanged("switch")

            // The recovery apply: the engine differs from the selected layers, and they are applied again.
            try setLevels(rig.engine, output: -6, delayMs: 2)
            let edited = rig.host.spec
            AudioIOEngine.batchEndFailureForTesting = Injected()
            XCTAssertThrowsError(try profiles.applySelectedLayersNow()) { XCTAssertTrue($0 is GraphPublishBatchFailure, "\($0)") }
            XCTAssertNil(AudioIOEngine.batchEndFailureForTesting, "the recovery apply reached its publish at \(rate)")
            XCTAssertEqual(rig.host.spec, edited, "\(rate)")
            XCTAssertEqual(rig.engine.gainConfiguration.outputGainDB, -6, "\(rate)")
            try profiles.applySelectedLayersNow()
            XCTAssertEqual(rig.host.spec, specB, "\(rate)")

            let tally = rig.tally, changes = rig.host.graphChangeCount
            try snapshots.restore(saved.id)
            XCTAssertEqual(rig.host.spec, specA, "the same restore works on the next try at \(rate)")
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, "as one publish at \(rate)")
            XCTAssertEqual(rig.tally.publications, tally.publications + 1, "and one publication at \(rate)")
            XCTAssertEqual(rig.tally.failures, tally.failures, "\(rate)")
            XCTAssertEqual(rig.shownLatency, 0, "\(rate)")
        }
    }

    // MARK: G31: a build in flight when the batch opens

    func testABuildInFlightWhenABatchOpensNeverLandsOverIt() async throws {
        let rate = 96_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        rig.host.offCallerBuildFloats = 0
        let gate = DispatchSemaphore(value: 0)
        rig.host.deferredSwapGateForTesting = gate
        XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 1)))  // building, waits at the gate
        rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
        try rig.engine.batchingGraphPublishes {
            XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate)))
            gate.signal()  // the old build tries to swap in while the batch is open
            XCTAssertTrue(rig.host.waitForDeferredBuilds())
            XCTAssertGreaterThan(rig.host.latencyFrames, 0, "nothing swapped in under the batch")
        }
        rig.host.deferredSwapGateForTesting = nil
        try rig.play()
        XCTAssertEqual(rig.host.latencyFrames, 0, "the batch's graph renders")
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(rig.tally.publications, before.publications + 1, "the superseded build counts nothing")
        XCTAssertEqual(rig.tally.failures, before.failures)
        XCTAssertEqual(rig.shownLatency, 0)
    }

    // MARK: G31: the Virtual Speakers session

    /// A live Virtual Speakers session with head tracking (three yaw cells), over a real bridge and graph.
    private func binaural(rate: Double) throws -> (AudioIOEngine, CoreAudioBinauralHeadphoneTransportSession, UnifiedGraphHost) {
        let taps = 4, orientations = 3
        var responses = [Float](repeating: 0, count: orientations * 2 * 2 * taps)
        for cell in 0..<orientations {
            responses[cell * 4 * taps] = 1
            responses[(cell * 4 + 3) * taps] = 1
        }
        let base = try UnifiedGraphTranslator.layoutSpec(
            layoutIdentifier: UInt32(N60_LAYOUT_STEREO.rawValue), sampleRate: rate,
            binaural: UnifiedGraphTranslator.BinauralProfile(
                taps: UInt32(taps), orientations: UInt32(orientations), yawStartDeg: -30, yawStepDeg: 30, wrap: 0,
                equalEarChannel: -1, responses: responses),
            protection: false)
        let spec = try UnifiedGraphTranslator.binauralApplyProgram(base: base, programDSP: nil, programGain: 1).get()
        let layout = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo)
        var descriptor = N60BinauralProfileDescriptor()
        descriptor.sampleRate = rate
        descriptor.programLayout = layout
        descriptor.kind = N60BinauralProfileKindHRTF
        descriptor.lfeMode = N60BinauralLFEModeEqualEar
        descriptor.tapCount = UInt32(taps)
        descriptor.sources.0 = N60BinauralDefaultPositionForRole(layout.channels.0)
        descriptor.sources.1 = N60BinauralDefaultPositionForRole(layout.channels.1)
        let channels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(N60ProgramInputMapCompile(channels, 2, layout, &inputMap))
        let silence = [Float](repeating: 0, count: 2 * taps)
        let bridge = try XCTUnwrap(N60BinauralHeadphoneBridgeCreate(
            65_536, inputMap, descriptor, silence, silence, N60HeadphoneDSPSnapshotMakeUnity(rate),
            N60ProtectionSnapshotMakeBypassed(rate), 1, 1, 1))
        let host = try CoreAudioBinauralHeadphoneTransportSession.makeUnifiedGraph(
            spec: spec, bridge: bridge, sampleRate: rate, laneCount: 2, outputBufferFrames: 512).get()
        let session = CoreAudioBinauralHeadphoneTransportSession(
            testingSelectedOutput: device(rate: rate), programLayout: .stereo, bridge: bridge, graph: host, baseSpec: base)
        addTeardownBlock { @MainActor in session.stop(fadeOut: false) }
        let engine = try idleEngine(rate: rate)
        engine.transport.setBinauralHeadphoneSession(session)
        return (engine, session, host)
    }

    private func yaw(_ host: UnifiedGraphHost) -> Float? {
        host.spec.stages.first { $0.stageId == N60_LSTAGE_BINAURAL }?.params[0]
    }

    private func edit(_ engine: AudioIOEngine, output: Double, mono: Bool) throws {
        var gain = engine.gainConfiguration
        gain.outputGainDB = output
        try engine.replaceGainConfiguration(gain)
        try engine.setMonoOutput(mono)
    }

    func testAVirtualSpeakersBatchIsOnePublishAndKeepsAHeadTurnMadeWhileItWasOpenAtEveryRate() throws {
        for rate in F.rates {
            let (engine, session, host) = try binaural(rate: rate)
            XCTAssertEqual(yaw(host), 0, "\(rate)")
            let before = host.graphChangeCount
            try engine.batchingGraphPublishes {
                try edit(engine, output: -4, mono: true)
                XCTAssertTrue(session.postHeadPose(N60HeadPose(yawDegrees: 20, pitchDegrees: 0, rollDegrees: 0)), "\(rate)")
                try edit(engine, output: -6, mono: true)
                XCTAssertEqual(host.graphChangeCount, before, "both edits are held at \(rate)")
                XCTAssertEqual(yaw(host), 20, "the head turn reached the running graph at once at \(rate)")
            }
            XCTAssertEqual(host.graphChangeCount, before + 1, "one publish at \(rate)")
            XCTAssertTrue(host.spec.stages.contains { $0.kind == N60_STAGE_IMAGE.rawValue }, "\(rate)")
            XCTAssertEqual(yaw(host), 20, "the new graph keeps the head where it is at \(rate)")
        }
    }

    func testAHeavyVirtualSpeakersBatchKeepsAHeadTurnMadeWhileItBuilt() throws {
        for rate in [44_100.0, 96_000.0, 384_000.0] {
            let (engine, session, host) = try binaural(rate: rate)
            host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            try engine.batchingGraphPublishes { try edit(engine, output: -4, mono: true) }
            XCTAssertTrue(session.postHeadPose(N60HeadPose(yawDegrees: -15, pitchDegrees: 0, rollDegrees: 0)))
            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertTrue(host.spec.stages.contains { $0.kind == N60_STAGE_IMAGE.rawValue }, "\(rate)")
            XCTAssertEqual(yaw(host), -15, "\(rate)")
        }
    }
}
