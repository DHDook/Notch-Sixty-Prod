import CoreAudio
import os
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

    // MARK: G32: a counted build that a refresh nobody counts replaces

    /// Starts one counted publish that builds off the caller and waits at the gate it returns.
    private func buildingEdit(_ rig: Stereo, rate: Double) -> DispatchSemaphore {
        rig.host.offCallerBuildFloats = 0
        let gate = DispatchSemaphore(value: 0)
        rig.host.deferredSwapGateForTesting = gate
        XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate)))
        return gate
    }

    /// Every build has ended and its report has run on the main actor.
    private func reported(_ rig: Stereo) async throws {
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
        for _ in 0..<50 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(30))
    }

    private func carriesTaps(_ rig: Stereo) -> Bool {
        rig.host.spec.stages.contains { $0.kind == N60_STAGE_ANALYSER_TAP_EQ.rawValue }
    }

    func testAnEditWhoseBuildAnUncountedRefreshReplacesIsStillOnePublicationAtEveryRate() async throws {
        for rate in F.rates {
            // The replacing refresh applies in step.
            var rig = try stereo(rate: rate)
            var before = rig.tally
            var gate = buildingEdit(rig, rate: rate)
            rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
            rig.session.setAnalyserTapsInstalled(true)
            XCTAssertTrue(carriesTaps(rig), "\(rate)")
            gate.signal()
            try await reported(rig)
            XCTAssertEqual(rig.tally.publications, before.publications + 1, "the edit went out with the taps at \(rate)")
            XCTAssertEqual(rig.tally.failures, before.failures, "\(rate)")

            // It builds off the caller too, whichever of the two builds ends first.
            rig = try stereo(rate: rate)
            before = rig.tally
            gate = buildingEdit(rig, rate: rate)
            rig.session.setAnalyserTapsInstalled(true)
            gate.signal()
            gate.signal()
            try await reported(rig)
            XCTAssertTrue(carriesTaps(rig), "\(rate)")
            XCTAssertEqual(rig.tally.publications, before.publications + 1, "the edit went out with the second build at \(rate)")
            XCTAssertEqual(rig.tally.failures, before.failures, "\(rate)")

            // A publish batch holds it, and is open when the replaced build ends.
            rig = try stereo(rate: rate)
            before = rig.tally
            gate = buildingEdit(rig, rate: rate)
            rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
            XCTAssertTrue(rig.host.beginPublishBatch())
            rig.session.setAnalyserTapsInstalled(true)
            gate.signal()
            try await reported(rig)
            XCTAssertEqual(rig.tally, before, "nothing went out yet at \(rate)")
            let held = rig.session.heldGraphPublication
            rig.session.endHeldPublication(held, Result { try rig.host.endPublishBatch() })
            XCTAssertTrue(carriesTaps(rig), "\(rate)")
            XCTAssertEqual(rig.tally.publications, before.publications + 1, "the batch carried the edit at \(rate)")
            XCTAssertEqual(rig.tally.failures, before.failures, "\(rate)")
        }
    }

    /// The same when the batch closes first: with a light publish, and with a build of its own that ends later.
    func testAnEditWhoseBuildABatchReplacesIsOnePublicationWhenTheBatchClosesFirst() async throws {
        let rate = 96_000.0
        for heavy in [false, true] {
            let rig = try stereo(rate: rate)
            let before = rig.tally
            let gate = buildingEdit(rig, rate: rate)
            if !heavy { rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats }
            try rig.engine.batchingGraphPublishes { rig.session.setAnalyserTapsInstalled(true) }
            gate.signal()
            if heavy { gate.signal() }
            try await reported(rig)
            XCTAssertTrue(carriesTaps(rig))
            XCTAssertEqual(rig.tally.publications, before.publications + 1, "heavy batch: \(heavy)")
            XCTAssertEqual(rig.tally.failures, before.failures, "heavy batch: \(heavy)")
        }
    }

    /// The taps render the edit in step, another edit follows, and only then the first one's own build fails: two edits went out.
    func testAnEditTheTapsRenderedCountsEvenWhenItsOwnBuildFailsAfterAnotherEdit() async throws {
        let rate = 48_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        let gate = buildingEdit(rig, rate: rate)
        try await Task.sleep(for: .milliseconds(100))  // the build is at the gate, so it ends failed and not dropped unbuilt
        rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
        rig.session.setAnalyserTapsInstalled(true)
        XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate)))
        rig.host.deferredBuildFailureForTesting = Injected()
        gate.signal()
        try await reported(rig)
        XCTAssertEqual(rig.tally.publications, before.publications + 2)
        XCTAssertEqual(rig.tally.failures, before.failures)
    }

    /// G37: the edit's build fails, but only after the taps' build took its edit over; that one swaps in. A batch is open when
    /// the failure reports, another edit is held, the batch closes, and only then the taps' build reports. Two edits went out.
    func testAFailedBuildInABatchCountsWithTheBuildThatRenderedItsEdit() async throws {
        let rate = 48_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        let editGate = buildingEdit(rig, rate: rate)
        try await Task.sleep(for: .milliseconds(250))  // the edit's build is at its gate
        let tapsGate = DispatchSemaphore(value: 0)
        rig.host.deferredSwapGateForTesting = tapsGate
        rig.session.setAnalyserTapsInstalled(true)
        XCTAssertTrue(rig.host.beginPublishBatch())
        // From here to the end of the builds the main thread does not yield, so the reports queue in this order: the
        // failure, the block below, the taps' build.
        rig.host.deferredBuildFailureForTesting = Injected()
        editGate.signal()
        XCTAssertFalse(rig.host.waitForDeferredBuilds(timeout: 0.25), "the taps' build still waits")
        rig.host.deferredBuildFailureForTesting = nil
        let closed = expectation(description: "batch closed")
        let edit = snapshot(rate: rate, gain: 0.5)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                XCTAssertEqual(rig.session.heldGraphPublication?.counted, false, "the failure reported; the batch holds its repair")
                XCTAssertTrue(rig.session.publishForTesting(edit))
                XCTAssertEqual(rig.tally, before, "neither edit is counted yet")
                rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
                let held = rig.session.heldGraphPublication
                rig.session.endHeldPublication(held, Result { try rig.host.endPublishBatch() })
                XCTAssertEqual(rig.tally.publications, before.publications + 1, "the batch counts its own edit")
                closed.fulfill()
            }
        }
        tapsGate.signal()
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
        XCTAssertTrue(carriesTaps(rig), "the taps' build swapped in before the failure reported")
        await fulfillment(of: [closed], timeout: 10)
        try await reported(rig)
        XCTAssertEqual(rig.tally.publications, before.publications + 2)
        XCTAssertEqual(rig.tally.failures, before.failures)
    }

    /// G38: a publish that starts a build and is then refused by an attach check would be a build the ledger does not know.
    /// It cannot follow a build the ledger knows: that one attached the graph, and the same graph always attaches again.
    /// The app never detaches a running session's graph; the test does, so the check after the build began really runs.
    func testAPublishOverABuildInFlightIsNeverRefusedAfterItsOwnBuildBeganAtEveryRate() async throws {
        for rate in F.rates {
            let rig = try stereo(rate: rate)
            let before = rig.tally
            let graph = try XCTUnwrap(rig.host.rawGraph)
            let bridge = try XCTUnwrap(rig.session.bridgeForTesting)
            let gate = buildingEdit(rig, rate: rate)
            for detach in [false, true] {
                if detach {
                    XCTAssertTrue(N60RealtimeAudioBridgeSetUnifiedGraphLanes(bridge, nil, 0, rate, 2))
                    XCTAssertFalse(rig.session.unifiedGraphActive, "\(rate)")
                }
                XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, gain: detach ? 0.25 : 0.5)), "\(rate)")
                XCTAssertEqual(rig.tally, before, "it builds off the caller at \(rate)")
                XCTAssertTrue(rig.session.unifiedGraphActive, "\(rate)")
                XCTAssertEqual(rig.host.rawGraph, graph, "\(rate)")
            }
            for _ in 0..<3 { gate.signal() }
            try await reported(rig)
            XCTAssertEqual(rig.host.rawGraph, graph, "a swap keeps the graph object at \(rate)")
            XCTAssertEqual(rig.tally.publications, before.publications + 1, "only the last edit went out at \(rate)")
            XCTAssertEqual(rig.tally.failures, before.failures, "\(rate)")
        }
    }

    /// How a build off the caller ended, written on the build queue and read once it is done.
    private final class BuildOutcome: Sendable {
        private let stored = OSAllocatedUnfairLock<Result<UnifiedGraphApplyResult, Error>?>(initialState: nil)
        func set(_ outcome: Result<UnifiedGraphApplyResult, Error>) { stored.withLock { $0 = outcome } }
        var value: Result<UnifiedGraphApplyResult, Error>? { stored.withLock { $0 } }
    }

    /// A parameter-only edit in a batch builds off the caller; a host switch made meanwhile (the Levels page's input-over
    /// detector) makes the build stale, so the edit lands as a parameter post instead. It went out: one publication.
    func testABatchBuildThatLandsAsAParameterPostIsOnePublicationAtEveryRate() throws {
        try requireGraduated(.eqPageEnhancements, because: "the input-over detector is in the graph only with it")
        for rate in F.rates {
            let rig = try stereo(rate: rate)
            let before = rig.tally
            rig.host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            rig.host.deferredSwapGateForTesting = gate
            // As `AudioIOEngine.batchingGraphPublishes` does, with the build's own outcome kept.
            XCTAssertTrue(rig.host.beginPublishBatch())
            XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 5, gain: 0.5)))
            let held = rig.session.heldGraphPublication, ended = BuildOutcome()
            rig.session.endHeldPublication(held, Result { try rig.host.endPublishBatch { outcome, _ in ended.set(outcome) } })
            XCTAssertEqual(rig.tally, before, "still building at \(rate)")
            let changes = rig.host.graphChangeCount
            XCTAssertTrue(rig.host.setInputOverDetect(true), "\(rate)")
            gate.signal()
            XCTAssertTrue(rig.host.waitForDeferredBuilds())
            let outcome = try XCTUnwrap(ended.value, "\(rate)")
            if case .success(.posted) = outcome {} else { XCTFail("not a parameter post at \(rate): \(outcome)") }
            XCTAssertTrue(rig.session.finishHeldBuild(held, outcome), "\(rate)")
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, "the edit went out at \(rate)")
            XCTAssertEqual(rig.tally.publications, before.publications + 1, "\(rate)")
            XCTAssertEqual(rig.tally.failures, before.failures, "\(rate)")
        }
    }

    /// A batch build that ends with the graph unchanged (the dither it was built for was switched back meanwhile) sent
    /// nothing, so neither it nor the uncounted refresh after it is a publication.
    func testABatchBuildThatLeavesTheGraphUnchangedIsNoPublicationAtEveryRate() async throws {
        for rate in F.rates { for heavyTaps in [true, false] {
            let rig = try stereo(rate: rate)
            let before = rig.tally, dither = rig.host.currentDitherGroups
            rig.host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            rig.host.deferredSwapGateForTesting = gate
            try rig.engine.batchingGraphPublishes {
                XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 5)))
                try rig.host.setDither([OutputDitherGroup(bits: 16, laneMask: 0b11)])
            }
            let changes = rig.host.graphChangeCount
            try rig.host.setDither(dither)
            gate.signal()
            XCTAssertTrue(rig.host.waitForDeferredBuilds())
            XCTAssertEqual(rig.host.graphChangeCount, changes, "nothing went out at \(rate)")
            // Its report has not run yet when the taps start a build of their own, or go out in step.
            if !heavyTaps { rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats }
            rig.session.setAnalyserTapsInstalled(true)
            try await Task.sleep(for: .milliseconds(60))
            gate.signal()
            try await reported(rig)
            XCTAssertTrue(carriesTaps(rig), "\(rate)")
            XCTAssertEqual(rig.tally, before, "\(rate), heavy taps: \(heavyTaps)")
        } }
    }

    /// The build that replaced it fails, and the session's repair in step carries both: one publication, no failure.
    func testAnEditWhoseReplacementFailsIsCountedOnce() async throws {
        let rate = 48_000.0
        let rig = try stereo(rate: rate)
        let before = rig.tally
        let gate = buildingEdit(rig, rate: rate)
        rig.session.setAnalyserTapsInstalled(true)
        rig.host.deferredBuildFailureForTesting = Injected()  // both builds end in it; the repair publishes in step
        gate.signal()
        gate.signal()
        try await reported(rig)
        XCTAssertTrue(carriesTaps(rig))
        XCTAssertEqual(rig.tally.publications, before.publications + 1)
        XCTAssertEqual(rig.tally.failures, before.failures)
    }

    /// Edits that count themselves are not counted for the build they replaced, and a stopped session counts nothing for it.
    func testACountedReplacementAndAStoppedSessionAddNothing() async throws {
        let rate = 48_000.0
        var rig = try stereo(rate: rate)
        var before = rig.tally
        var gate = buildingEdit(rig, rate: rate)
        rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
        XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 2)))
        rig.session.setAnalyserTapsInstalled(true)
        gate.signal()
        try await reported(rig)
        XCTAssertEqual(rig.tally.publications, before.publications + 1, "the second edit counted; the first never rendered")

        // A build that did swap in before the uncounted refresh is its own publication, once.
        rig = try stereo(rate: rate)
        before = rig.tally
        gate = buildingEdit(rig, rate: rate)
        gate.signal()
        XCTAssertTrue(rig.host.waitForDeferredBuilds())  // swapped in; its report waits for the main actor
        rig.host.deferredSwapGateForTesting = nil
        rig.session.setAnalyserTapsInstalled(true)
        try await reported(rig)
        XCTAssertEqual(rig.tally.publications, before.publications + 1)

        rig = try stereo(rate: rate)
        before = rig.tally
        gate = buildingEdit(rig, rate: rate)
        rig.session.setAnalyserTapsInstalled(true)
        rig.session.stop(fadeOut: false)
        gate.signal()
        gate.signal()
        try await reported(rig)
        XCTAssertEqual(rig.tally, before, "stopped before anything went out")
    }

    // MARK: G36: a session that replaced the one a batch built for

    func testAReplacementSessionIsNotChargedForTheOldSessionsFailedBatchBuildAtEveryRate() async throws {
        for rate in F.rates {
            let old = try stereo(rate: rate)
            old.host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            old.host.deferredSwapGateForTesting = gate
            old.host.deferredBuildFailureForTesting = Injected()
            try old.engine.batchingGraphPublishes { XCTAssertTrue(old.session.publishForTesting(snapshot(rate: rate))) }
            // The engine stops that session and installs another, as a restart does, before the build fails.
            old.session.stop(fadeOut: false)
            let next = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
            defer { next.stop(fadeOut: false) }
            XCTAssertTrue(next.publishForTesting(snapshot(rate: rate, delayMs: 2)))
            next.markIOStartedForTesting()
            old.engine.transport.setSession(next)
            let host = try XCTUnwrap(next.unifiedGraphHostForTesting)
            let before = next.publicationTallyForTesting, spec = host.spec, changes = host.graphChangeCount
            gate.signal()
            try await reported(old)
            XCTAssertEqual(next.publicationTallyForTesting, before, "\(rate)")
            XCTAssertEqual(host.spec, spec, "nothing was republished on the new session at \(rate)")
            XCTAssertEqual(host.graphChangeCount, changes, "\(rate)")
            XCTAssertNil(old.engine.lastErrorDescription, "\(rate)")
            XCTAssertEqual(old.engine.lifecycleState, .running, "\(rate)")
        }
    }

    // MARK: G40: an edit still building when a batch holds only a dither change

    private static let sixteenBit = [OutputDitherGroup(bits: 16, laneMask: 0b11)]

    private func has(_ rig: Stereo, _ kind: n60_stage_kind) -> Bool {
        rig.host.spec.stages.contains { $0.kind == kind.rawValue }
    }

    /// `buildingEdit` took the late channel out; that edit and the new dither both reached the graph.
    private func assertEditAndDither(_ rig: Stereo, _ what: String) throws {
        XCTAssertFalse(has(rig, N60_STAGE_DELAY) || has(rig, N60_STAGE_FRAC_DELAY), "the edit is in the graph: \(what)")
        XCTAssertTrue(has(rig, N60_STAGE_DITHER), "so is the new dither: \(what)")
        try rig.play()
        XCTAssertEqual(rig.host.latencyFrames, 0, what)
        XCTAssertEqual(rig.shownLatency, 0, what)
    }

    /// The output's format changes (the follower calls `setDither`) in a batch that publishes nothing else, while an edit from
    /// before the batch still builds. The build ends after the close, or while the batch is open: one publish carries both.
    func testADitherChangeInABatchKeepsTheEditStillBuildingAtEveryRate() async throws {
        for rate in F.rates { for heavy in [false, true] { for closesFirst in [true, false] {
            let what = "\(rate), heavy close: \(heavy), closes first: \(closesFirst)"
            let rig = try stereo(rate: rate)
            let before = rig.tally, changes = rig.host.graphChangeCount
            let gate = buildingEdit(rig, rate: rate)
            if !closesFirst { try await Task.sleep(for: .milliseconds(60)) }  // at the gate
            if !heavy { rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats }
            try rig.engine.batchingGraphPublishes {
                try rig.host.setDither(Self.sixteenBit)
                guard !closesFirst else { return }
                gate.signal()
                XCTAssertTrue(rig.host.waitForDeferredBuilds(), what)
            }
            if closesFirst {
                XCTAssertEqual(rig.host.graphChangeCount, changes, "the build in flight brings the dither: \(what)")
                gate.signal()
            }
            gate.signal()  // for a build the close should not have started
            try await reported(rig)
            try assertEditAndDither(rig, what)
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, "one publish, one fade: \(what)")
            XCTAssertEqual(rig.tally.publications, before.publications + 1, what)
            XCTAssertEqual(rig.tally.failures, before.failures, what)
        } } }
    }

    /// With nothing building, the batch publishes the dither once at its close, as before; back to the old dither is nothing.
    func testADitherChangeAloneInABatchIsOnePublishAtItsClose() async throws {
        let rate = 96_000.0
        for heavy in [false, true] {
            let rig = try stereo(rate: rate)
            let before = rig.tally, changes = rig.host.graphChangeCount, dither = rig.host.currentDitherGroups
            if heavy { rig.host.offCallerBuildFloats = 0 }
            try rig.engine.batchingGraphPublishes {
                try rig.host.setDither(Self.sixteenBit)
                XCTAssertEqual(rig.host.graphChangeCount, changes, "nothing goes out while the batch is open")
            }
            try await reported(rig)
            XCTAssertTrue(has(rig, N60_STAGE_DITHER))
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1)
            try rig.engine.batchingGraphPublishes {
                try rig.host.setDither(dither)
                try rig.host.setDither(Self.sixteenBit)
            }
            try await reported(rig)
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1)
            XCTAssertEqual(rig.tally, before, "only `publishDSPGraph` counts")

            // A build that failed and that nothing repaired is no longer in flight, so the batch does not wait for it.
            rig.host.offCallerBuildFloats = 0
            rig.host.deferredBuildFailureForTesting = Injected()
            var spec = rig.host.spec
            spec.stages.removeAll { $0.kind == N60_STAGE_DELAY.rawValue || $0.kind == N60_STAGE_FRAC_DELAY.rawValue }
            XCTAssertEqual(try rig.host.applyOffCaller(spec), .building)
            XCTAssertTrue(rig.host.waitForDeferredBuilds())
            rig.host.deferredBuildFailureForTesting = nil
            try rig.engine.batchingGraphPublishes { try rig.host.setDither(dither) }
            try await reported(rig)
            XCTAssertFalse(has(rig, N60_STAGE_DITHER))
            XCTAssertEqual(rig.host.graphChangeCount, changes + 2)
        }
    }

    /// The edit's build fails, after the close or while the batch is open: the session's repair brings the edit and the dither.
    func testADitherChangeInABatchSurvivesTheFailureOfTheEditStillBuilding() async throws {
        for rate in F.rates { for heavy in [false, true] { for closesFirst in [true, false] {
            let what = "\(rate), heavy close: \(heavy), closes first: \(closesFirst)"
            let rig = try stereo(rate: rate)
            let before = rig.tally
            let gate = buildingEdit(rig, rate: rate)
            try await Task.sleep(for: .milliseconds(100))  // at the gate, so it ends failed and not dropped unbuilt
            if !heavy { rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats }
            rig.host.deferredBuildFailureForTesting = Injected()
            try rig.engine.batchingGraphPublishes {
                try rig.host.setDither(Self.sixteenBit)
                guard !closesFirst else { return }
                gate.signal()
                XCTAssertTrue(rig.host.waitForDeferredBuilds(), what)
                rig.host.deferredBuildFailureForTesting = nil
            }
            gate.signal()
            try await reported(rig)
            try assertEditAndDither(rig, what)
            XCTAssertEqual(rig.tally.publications, before.publications + 1, what)
            XCTAssertEqual(rig.tally.failures, before.failures, what)
            XCTAssertNil(rig.engine.lastErrorDescription, what)
        } } }
    }

    /// A later edit supersedes the build: in the batch after the dither change, or after the close. It carries both.
    func testADitherChangeInABatchSurvivesANewerEditOverTheOneStillBuilding() async throws {
        for rate in F.rates { for heavy in [false, true] { for inBatch in [true, false] {
            let what = "\(rate), heavy: \(heavy), in the batch: \(inBatch)"
            let rig = try stereo(rate: rate)
            let before = rig.tally, changes = rig.host.graphChangeCount
            let gate = buildingEdit(rig, rate: rate)
            if !heavy { rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats }
            let newer = snapshot(rate: rate, gain: 0.5)
            try rig.engine.batchingGraphPublishes {
                try rig.host.setDither(Self.sixteenBit)
                if inBatch { XCTAssertTrue(rig.session.publishForTesting(newer)) }
            }
            if !inBatch { XCTAssertTrue(rig.session.publishForTesting(newer)) }
            gate.signal()
            gate.signal()
            try await reported(rig)
            try assertEditAndDither(rig, what)
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, what)
            XCTAssertEqual(rig.tally.publications, before.publications + 1, what)
            XCTAssertEqual(rig.tally.failures, before.failures, what)
        } } }
    }

    /// Nested batches: the inner close publishes nothing, whether the build ends before or after the outer one closes.
    func testADitherChangeInANestedBatchKeepsTheEditStillBuilding() async throws {
        for rate in F.rates { for landsBetween in [false, true] {
            let what = "\(rate), lands between the closes: \(landsBetween)"
            let rig = try stereo(rate: rate)
            let before = rig.tally, changes = rig.host.graphChangeCount
            let gate = buildingEdit(rig, rate: rate)
            try await Task.sleep(for: .milliseconds(60))
            rig.host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats
            try rig.engine.batchingGraphPublishes {
                try rig.engine.batchingGraphPublishes { try rig.host.setDither(Self.sixteenBit) }
                XCTAssertEqual(rig.host.graphChangeCount, changes, what)
                guard landsBetween else { return }
                gate.signal()
                XCTAssertTrue(rig.host.waitForDeferredBuilds(), what)
            }
            gate.signal()
            try await reported(rig)
            try assertEditAndDither(rig, what)
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, what)
            XCTAssertEqual(rig.tally.publications, before.publications + 1, what)
            // A dither change does not outlive its batch: the next one, empty, publishes nothing.
            try rig.engine.batchingGraphPublishes {}
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, what)
        } }
    }

    /// The session stops in the batch, and in the other case a session at a new rate takes its place: nothing is published to
    /// either, and neither counts the edit that never played.
    func testADitherChangeInABatchWhoseSessionStopsOrChangesRatePublishesNothing() async throws {
        for rate in F.rates { for newRate in [nil, rate == 48_000 ? 96_000 : 48_000] as [Double?] {
            let what = "\(rate) to \(String(describing: newRate))"
            let rig = try stereo(rate: rate)
            let before = rig.tally, changes = rig.host.graphChangeCount
            let gate = buildingEdit(rig, rate: rate)
            var next: CoreAudioTransportSession?
            try rig.engine.batchingGraphPublishes {
                try rig.host.setDither(Self.sixteenBit)
                rig.session.stop(fadeOut: false)
                guard let newRate else { return }
                let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: newRate), sampleRate: newRate)
                addTeardownBlock { @MainActor in session.stop(fadeOut: false) }
                XCTAssertTrue(session.publishForTesting(snapshot(rate: newRate, delayMs: 5)), what)
                session.markIOStartedForTesting()
                rig.engine.transport.setSession(session)
                next = session
            }
            let started = next.map { ($0.publicationTallyForTesting, $0.unifiedGraphHostForTesting?.graphChangeCount) }
            gate.signal()
            try await reported(rig)
            XCTAssertEqual(rig.host.graphChangeCount, changes, what)
            XCTAssertEqual(rig.tally, before, what)
            XCTAssertNil(rig.engine.lastErrorDescription, what)
            guard let next, let started else { continue }
            XCTAssertEqual(next.publicationTallyForTesting, started.0, what)
            XCTAssertEqual(next.unifiedGraphHostForTesting?.graphChangeCount, started.1, what)
            XCTAssertEqual(next.unifiedGraphHostForTesting?.spec.sampleRate, newRate, what)
        } }
    }

    // MARK: G41: ear delays that land as a parameter post

    /// A running engine on a stereo session with the headphone profile on, both ears `delayMs` late.
    private func headphones(rate: Double, delayMs: Double) throws -> (Stereo, HeadphoneDeviceProfileConfiguration) {
        let engine = try idleEngine(rate: rate)
        let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
        addTeardownBlock { @MainActor in session.stop(fadeOut: false) }
        var profile = HeadphoneDeviceProfileConfiguration()
        profile.enabled = true
        profile.spatialMode = .stereo
        profile.left.delayMilliseconds = delayMs
        profile.right.delayMilliseconds = delayMs
        try session.configureHeadphoneDSP(N60HeadphoneDSPSnapshot(), profile: profile)
        XCTAssertTrue(session.publishForTesting(snapshot(rate: rate)), "\(rate)")
        session.markIOStartedForTesting()
        try engine.installTestingStereoSession(session)
        return (Stereo(engine: engine, session: session, host: try XCTUnwrap(session.unifiedGraphHostForTesting)), profile)
    }

    /// A heavy batch changes the ear delays; the input-over detector makes its build stale, so the delays are posted. The shown
    /// latency leaves the new delays out, and the readers that take the core's own figure have the new graph's.
    func testEarDelaysPostedByAHeavyBatchLeaveTheShownLatencyRightAtEveryRate() async throws {
        try requireGraduated(.eqPageEnhancements, because: "the input-over detector is in the graph only with it")
        for rate in F.rates { for toMs in [5.0, 0.5] {
            var (rig, profile) = try headphones(rate: rate, delayMs: 1)
            try rig.play()
            XCTAssertEqual(rig.shownLatency, 0, "\(rate)")
            let old = rig.host.latencyFrames
            rig.host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            rig.host.deferredSwapGateForTesting = gate
            profile.left.delayMilliseconds = toMs
            profile.right.delayMilliseconds = toMs
            let stages = rig.host.spec.stages.count, changes = rig.host.graphChangeCount
            try rig.engine.batchingGraphPublishes { try rig.session.applyLiveHeadphoneProfile(profile) }
            XCTAssertTrue(rig.host.setInputOverDetect(true), "\(rate)")
            XCTAssertEqual(rig.shownLatency, 0, "the old delays still play at \(rate)")
            gate.signal()
            try await reported(rig)
            try rig.play()
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, "\(rate)")
            XCTAssertEqual(rig.host.spec.stages.count, stages, "\(rate)")
            let delay = rig.host.latencyFrames
            XCTAssertEqual(Double(delay), toMs / 1_000 * rate, accuracy: 1, "the graph has the new delay at \(rate)")
            XCTAssertNotEqual(delay, old, "\(rate)")
            XCTAssertEqual(rig.shownLatency, 0, "\(rate), \(toMs) ms")
            let diagnostics = rig.engine.diagnosticsSnapshot()
            XCTAssertEqual(diagnostics.renderKernelDiagnostics?.latencyFrames, 0, "wireless note, Meters, report at \(rate)")
            XCTAssertEqual(diagnostics.unifiedGraph?.latencyFrames, delay, "\(rate)")
            XCTAssertEqual(rig.engine.lipSyncTotals()?.graphFrames, Int(delay), "Added delay and the driver's latency at \(rate)")
        } }
    }

    // MARK: Builds nobody counts that end over an older counted edit

    /// An older counted batch edit still waits when a newer uncounted batch (the headphone profile) replaces it, and that one's
    /// build lands as a parameter post. The post carries the older edit: one publication, whichever build reports first.
    func testAnUncountedBuildThatLandsAsAParameterPostCountsTheOlderEditItCarries() async throws {
        try requireGraduated(.eqPageEnhancements, because: "the input-over detector is in the graph only with it")
        for rate in F.rates { for olderReportsFirst in [true, false] {
            let what = "\(rate), older reports first: \(olderReportsFirst)"
            var (rig, profile) = try headphones(rate: rate, delayMs: 1)
            let before = rig.tally, changes = rig.host.graphChangeCount
            rig.host.offCallerBuildFloats = 0
            let older = DispatchSemaphore(value: 0), newer = DispatchSemaphore(value: 0)
            rig.host.deferredSwapGateForTesting = older
            let edit = snapshot(rate: rate, gain: 0.5)
            try rig.engine.batchingGraphPublishes { XCTAssertTrue(rig.session.publishForTesting(edit)) }
            try await Task.sleep(for: .milliseconds(100))  // at its gate
            rig.host.deferredSwapGateForTesting = newer
            profile.left.delayMilliseconds = 2
            profile.right.delayMilliseconds = 2
            try rig.engine.batchingGraphPublishes { try rig.session.applyLiveHeadphoneProfile(profile) }
            XCTAssertTrue(rig.host.setInputOverDetect(true), what)
            let stages = rig.host.spec.stages.count
            for gate in olderReportsFirst ? [older, newer] : [newer, older] {
                gate.signal()
                try await Task.sleep(for: .milliseconds(100))
            }
            try await reported(rig)
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, what)
            XCTAssertEqual(rig.host.spec.stages.count, stages, what)
            XCTAssertEqual(rig.tally.publications, before.publications + 1, what)
            XCTAssertEqual(rig.tally.failures, before.failures, what)
            try rig.play()
            XCTAssertEqual(rig.shownLatency, 0, what)
        } }
    }

    /// G42: an uncounted batch build ends unchanged before the older counted build it replaced reports, while the taps build.
    /// The older edit changed nothing that renders, so the taps' build must not be given its count: nothing is a publication.
    func testAnUncountedBuildThatEndsUnchangedSettlesTheOlderEditItReplaced() async throws {
        let rate = 48_000.0
        for tapsBeforeItsReport in [false, true] {
            let what = "taps start before its report: \(tapsBeforeItsReport)"
            let rig = try stereo(rate: rate)
            let before = rig.tally, dither = rig.host.currentDitherGroups
            rig.host.offCallerBuildFloats = 0
            let older = DispatchSemaphore(value: 0), newer = DispatchSemaphore(value: 0), taps = DispatchSemaphore(value: 0)
            rig.host.deferredSwapGateForTesting = older
            // The dither builds; the same snapshot published over it is a counted build that differs only by the dither.
            try rig.engine.batchingGraphPublishes { try rig.host.setDither(Self.sixteenBit) }
            XCTAssertTrue(rig.session.publishForTesting(snapshot(rate: rate, delayMs: 5)))
            try await Task.sleep(for: .milliseconds(100))
            rig.host.deferredSwapGateForTesting = newer
            try rig.engine.batchingGraphPublishes {
                rig.session.setAnalyserTapsInstalled(true)
                rig.session.setAnalyserTapsInstalled(false)
            }
            try await Task.sleep(for: .milliseconds(100))
            try rig.host.setDither(dither)
            let changes = rig.host.graphChangeCount
            newer.signal()
            if tapsBeforeItsReport {
                XCTAssertFalse(rig.host.waitForDeferredBuilds(timeout: 0.2), "the older build still waits")  // holds the main actor
            } else {
                try await Task.sleep(for: .milliseconds(200))
            }
            XCTAssertEqual(rig.host.graphChangeCount, changes, "nothing went out: \(what)")
            rig.host.deferredSwapGateForTesting = taps
            rig.session.setAnalyserTapsInstalled(true)
            older.signal()
            older.signal()
            try await Task.sleep(for: .milliseconds(200))
            taps.signal()
            try await reported(rig)
            XCTAssertTrue(carriesTaps(rig), what)
            XCTAssertEqual(rig.host.graphChangeCount, changes + 1, what)
            XCTAssertEqual(rig.tally, before, what)
        }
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

    /// G40 and G43: the dither changes in a batch that holds nothing while a Virtual Speakers edit builds, and the head turns
    /// meanwhile. The edit, the dither and the turn all reach the graph, also when the build fails and the session repairs it.
    func testADitherChangeInABatchKeepsAVirtualSpeakersEditAndTheHeadTurnMadeWhileItBuiltAtEveryRate() async throws {
        for rate in F.rates { for fails in [false, true] {
            let what = "\(rate), the build fails: \(fails)"
            let (engine, session, host) = try binaural(rate: rate)
            for state: AudioLifecycleState in [.creatingTap, .creatingAggregate, .openingOutput, .starting, .running] {
                try engine.setLifecycle(state)  // only a running engine repairs a failed build
            }
            let changes = host.graphChangeCount
            host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            try engine.batchingGraphPublishes { try edit(engine, output: -4, mono: true) }
            try await Task.sleep(for: .milliseconds(50))  // at the gate
            if fails { host.deferredBuildFailureForTesting = Injected() }
            XCTAssertTrue(session.postHeadPose(N60HeadPose(yawDegrees: -15, pitchDegrees: 0, rollDegrees: 0)), what)
            try engine.batchingGraphPublishes { try host.setDither(Self.sixteenBit) }
            XCTAssertEqual(host.graphChangeCount, changes, "the build in flight brings the dither: \(what)")
            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds(), what)
            for _ in 0..<200 where host.graphChangeCount == changes { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(engine.lastErrorDescription, what)
            XCTAssertEqual(host.graphChangeCount, changes + 1, what)
            XCTAssertTrue(host.spec.stages.contains { $0.kind == N60_STAGE_IMAGE.rawValue }, what)
            XCTAssertTrue(host.spec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue }, what)
            XCTAssertEqual(yaw(host), -15, what)
        } }
    }

    /// A gain edit builds in a Virtual Speakers batch; the head turns and `meanwhile` changes host state before it lands. Checks
    /// that the edit and the turn are both in the graph with one graph change, and returns how the build ended.
    private func landAfterAHeadTurn(
        rate: Double, before prepare: (UnifiedGraphHost) throws -> Void = { _ in },
        meanwhile: (AudioIOEngine, UnifiedGraphHost) throws -> Void
    ) async throws -> (UnifiedGraphApplyResult, UnifiedGraphHost) {
        let (engine, session, host) = try binaural(rate: rate)
        try edit(engine, output: -2, mono: true)
        try prepare(host)
        let before = host.spec, changes = host.graphChangeCount
        host.offCallerBuildFloats = 0
        let gate = DispatchSemaphore(value: 0)
        host.deferredSwapGateForTesting = gate
        // As `AudioIOEngine.batchingGraphPublishes` does, with the build's own outcome kept.
        XCTAssertTrue(host.beginPublishBatch())
        try edit(engine, output: -6, mono: true)
        let ended = BuildOutcome()
        XCTAssertEqual(try host.endPublishBatch { outcome, _ in ended.set(outcome) }, .building, "\(rate)")
        try await Task.sleep(for: .milliseconds(50))  // at the gate
        XCTAssertTrue(session.postHeadPose(N60HeadPose(yawDegrees: -15, pitchDegrees: 0, rollDegrees: 0)), "\(rate)")
        try meanwhile(engine, host)
        XCTAssertEqual(host.graphChangeCount, changes, "the edit still builds at \(rate)")
        gate.signal()
        XCTAssertTrue(host.waitForDeferredBuilds(), "\(rate)")
        XCTAssertEqual(host.graphChangeCount, changes + 1, "\(rate)")
        XCTAssertEqual(host.spec.stages.map(\.stageId), before.stages.map(\.stageId), "\(rate)")
        let edited = zip(before.stages, host.spec.stages).filter { old, new in
            old.params != new.params && new.stageId != N60_LSTAGE_BINAURAL && new.kind != N60_STAGE_DITHER.rawValue
        }
        XCTAssertFalse(edited.isEmpty, "the gain edit is in the graph at \(rate)")
        XCTAssertEqual(yaw(host), -15, "\(rate)")
        return (try XCTUnwrap(ended.value, "\(rate)").get(), host)
    }

    /// G43: a stage is shed while the edit builds, so the edit lands as parameters posted to the running graph.
    func testAHeadTurnSurvivesAVirtualSpeakersEditThatLandsAsAParameterPostAtEveryRate() async throws {
        for rate in F.rates {
            let shed: Set<UInt32> = [N60_STAGE_IMAGE.rawValue]
            let (outcome, host) = try await landAfterAHeadTurn(rate: rate) { _, host in
                try host.setShedKinds(shed)
                XCTAssertEqual(host.currentShedKinds, shed, "\(rate)")
            }
            guard case .posted = outcome else { XCTFail("not a parameter post at \(rate): \(outcome)"); continue }
            let image = try XCTUnwrap(host.spec.stages.first { $0.kind == N60_STAGE_IMAGE.rawValue })
            XCTAssertNotEqual(image.flags & UInt32(N60_STAGE_FLAG_SHED), 0, "still shed at \(rate)")
        }
    }

    /// G43: the graph has a dither stage already and its bit depth changes while the edit builds. The core takes no live change
    /// of bit depth, so the edit lands as a rebuild although the stages stay the same.
    func testAHeadTurnSurvivesAVirtualSpeakersEditThatLandsAsARebuildForANewBitDepthAtEveryRate() async throws {
        let twentyFourBit = Self.sixteenBit.map { group in var next = group; next.bits = 24; return next }
        for rate in F.rates {
            let (outcome, host) = try await landAfterAHeadTurn(rate: rate, before: { try $0.setDither(Self.sixteenBit) }) { engine, host in
                try engine.batchingGraphPublishes { try host.setDither(twentyFourBit) }
            }
            XCTAssertEqual(outcome, .published, "\(rate)")
            XCTAssertEqual(host.spec.stages.first { $0.kind == N60_STAGE_DITHER.rawValue }?.params, [24], "\(rate)")
        }
    }
}
