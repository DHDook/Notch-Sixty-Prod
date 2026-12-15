import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 I9 S29 (G124, G125, G126): the remaining synchronous EQ FIR design callers run off the main actor (the system
/// switch, snapshot restore, Listen, the Blind Listening sides), a wide build's group FIRs are prewarmed at the new rate
/// before a start or rebuild, and the supersession and stall cases S24 left untested are covered. Supersession is driven
/// by the DEBUG `designWillStart` hook (main actor, as a design starts), so nothing relies on sleeps or task ordering.
@MainActor
final class EQDesignOffMainResidualTests: XCTestCase {
    private static let rates = EQRenderHarness.rates

    private struct NeverReached: Error {}

    private func output(_ rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_529, uid: "e38-s29", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 2)
    }

    private func engine(rate: Double = 48_000, session: Bool = true) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output(rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "e38-s29")
        if session {
            let made = try CoreAudioTransportSession(testingSelectedOutput: output(rate), sampleRate: rate)
            made.markIOStartedForTesting()
            addTeardownBlock { @MainActor in made.stop(fadeOut: false) }
            try engine.installTestingStereoSession(made)
        }
        return engine
    }

    private func linear(_ gain: Double, f: Double = 1_000) -> StereoEQConfiguration {
        var configuration = EQRenderHarness.peakConfiguration(gainDB: gain, frequency: f)
        configuration.phaseMode = .linearPhase
        return configuration
    }

    private func profiles(_ engine: AudioIOEngine) -> ProductProfileController {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
    }

    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<200_000 where !condition() { await Task.yield() }
        guard condition() else { throw NeverReached() }
        for _ in 0..<200 { await Task.yield() }  // let the task that was waiting on the design run to its end
    }

    // MARK: G124 system switch

    func testSystemSwitchDesignsTheLiveEQOffMainAtEveryRate() async throws {
        for rate in Self.rates {
            let engine = try engine(rate: rate)
            let product = profiles(engine)
            try await engine.applyEQConfigurationOffMain(linear(4))
            let other = product.saveCurrentSystemProfile(named: "Other \(Int(rate))")
            engine.eqFIRCache.removeAll()  // the live design was evicted: a switch's republish would design it on the main actor
            let syncBefore = engine.eqFIRSyncDesignCount
            await product.selectSystemProfileOffMain(other)
            XCTAssertEqual(product.selectedSystemProfileID, other, "\(rate)")
            XCTAssertEqual(engine.eqFIRSyncDesignCount, syncBefore, "\(rate): nothing designed on the main actor")
            XCTAssertTrue(engine.eqFIRCache.hasDesign(EQFIRProgramKey(engine.renderStereoEQConfiguration, sampleRate: rate)), "\(rate)")
        }
    }

    func testASupersededSystemSwitchSelectsNothing() async throws {
        let engine = try engine()
        let product = profiles(engine)
        let first = product.selectedSystemProfileID
        let other = product.saveCurrentSystemProfile(named: "Other")
        product.selectSystemProfile(first ?? other)
        try await engine.applyEQConfigurationOffMain(linear(4))
        engine.eqFIRCache.removeAll()
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            product.systemSwitchRevision &+= 1  // a newer switch started while this one designed
        }
        await product.selectSystemProfileOffMain(other)
        XCTAssertEqual(product.selectedSystemProfileID, first, "the stale switch applies nothing")
    }

    // MARK: G124 snapshot restore

    func testSnapshotRestoreDesignsItsEQOffMain() async throws {
        let engine = try engine()
        let product = profiles(engine)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json"))
        let service = ConfigurationSnapshotService(engine: engine, profiles: product, store: store)
        let target = linear(5)
        try await engine.applyEQConfigurationOffMain(target)
        let saved = service.save(named: "Linear")
        try await engine.applyEQConfigurationOffMain(linear(-3, f: 300))
        engine.eqFIRCache.removeAll()
        let syncBefore = engine.eqFIRSyncDesignCount
        try await service.restoreOffMain(saved.id)
        XCTAssertEqual(engine.stereoEQConfiguration, target)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, syncBefore, "the restore designed nothing on the main actor")
    }

    func testASupersededSnapshotRestoreApplyNothing() async throws {
        let engine = try engine()
        let product = profiles(engine)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let service = ConfigurationSnapshotService(
            engine: engine, profiles: product, store: ConfigurationSnapshotStore(url: root.appendingPathComponent("s.json")))
        try await engine.applyEQConfigurationOffMain(linear(5))
        let saved = service.save(named: "Linear")
        let other = linear(-3, f: 300)
        try await engine.applyEQConfigurationOffMain(other)
        engine.eqFIRCache.removeAll()
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            product.selectSystemProfile(product.selectedSystemProfileID ?? UUID())  // a switch lands meanwhile
        }
        do {
            _ = try await service.restoreOffMain(saved.id)
            XCTFail("the superseded restore should not complete")
        } catch is CancellationError {}
        XCTAssertEqual(engine.stereoEQConfiguration, other)
    }

    func testASystemSwitchSupersededByASyncSelectApplyNothing() async throws {
        let engine = try engine()
        let product = profiles(engine)
        let first = try XCTUnwrap(product.selectedSystemProfileID)
        try await engine.applyEQConfigurationOffMain(linear(4))
        let other = product.saveCurrentSystemProfile(named: "Other")
        product.selectSystemProfile(first)
        engine.eqFIRCache.removeAll()
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            product.selectSystemProfile(first)
        }
        await product.selectSystemProfileOffMain(other)
        XCTAssertEqual(product.selectedSystemProfileID, first)
    }

    // MARK: G124 Listen

    func testListenStopDesignsTheStoredEQOffMainAndAStartSupersedesIt() async throws {
        let engine = try engine()
        let audition = EQAuditionController(engine: engine)
        try await engine.applyEQConfigurationOffMain(linear(4))
        audition.start(band: EQBand(type: .peaking, frequencyHz: 1_000, gainDB: 4, q: 1))
        await audition.pendingTask?.value
        XCTAssertNotNil(engine.eqAudition)
        engine.eqFIRCache.removeAll()
        let syncBefore = engine.eqFIRSyncDesignCount
        audition.stop()
        await audition.pendingTask?.value
        XCTAssertNil(engine.eqAudition, "the audition ended once the stored EQ's design was ready")
        XCTAssertEqual(engine.eqFIRSyncDesignCount, syncBefore)

        // A start made while the stop designs wins: the stale stop ends nothing.
        audition.start(band: EQBand(type: .peaking, frequencyHz: 1_000, gainDB: 4, q: 1))
        await audition.pendingTask?.value
        engine.eqFIRCache.removeAll()
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            audition.start(band: EQBand(type: .peaking, frequencyHz: 2_000, gainDB: 3, q: 1))
        }
        audition.stop()
        await audition.pendingTask?.value
        XCTAssertNotNil(engine.eqAudition, "a newer start superseded the stop")
        audition.stop()
        await audition.pendingTask?.value
    }

    // MARK: G124 Blind Listening sides and the audition override

    func testBlindSidesDesignOffMainThenSwitchWithoutDesigningOnMain() async throws {
        for rate in [44_100.0, 192_000, 384_000] {
            let engine = try engine(rate: rate)
            let product = profiles(engine)
            let player = ProfileContentAuditionPlayer(profiles: product)
            var a = product.captureContentState(), b = a
            a.stereoEQ = linear(3)
            b.stereoEQ = linear(-4, f: 400)
            let sides = [ContentABAuditionState(contentState: a), ContentABAuditionState(contentState: b)]
            XCTAssertTrue(player.eqDesignPending(for: sides), "\(rate)")
            await player.prepareEQDesigns(for: sides)
            XCTAssertFalse(player.eqDesignPending(for: sides), "\(rate)")
            let syncBefore = engine.eqFIRSyncDesignCount
            try player.applySide(content: sides[0], attenuationDB: 0, override: nil)
            try player.applySide(content: sides[1], attenuationDB: -1, override: nil)
            XCTAssertEqual(engine.eqFIRSyncDesignCount, syncBefore, "\(rate): both sides switched from the cache")
        }
    }

    // MARK: G125 wide builds

    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    private func wideEngine(rate: Double) throws -> AudioIOEngine {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: 7, programPhysicalChannels: [5, 4, 3, N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED, 1, 0],
            subwooferPhysicalChannels: [6], subwooferCount: 1, bassManagementEnabled: true,
            speakerCalibrations: [:], subwooferCalibrations: [nil])
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bass)
        let descriptions = Self.labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bass))
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "fixture")
        try engine.replaceBassManagementConfiguration(bass)
        try engine.installTestingNChannelSession(session)
        addTeardownBlock { @MainActor in engine.removeTestingNChannelSession() }
        return engine
    }

    func testWideStartPrewarmDesignsGroupFIRsOffMainAtEveryRate() async throws {
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
        for rate in Self.rates {
            let engine = try wideEngine(rate: rate)
            var eq = linear(1.5 + rate / 1e6)
            eq.setGroupBands([EQBand(type: .peaking, frequencyHz: 200, gainDB: -4, q: 1)], for: .centre, roleCodes: shape.roleCodes)
            try await engine.applyEQConfigurationOffMain(eq)
            XCTAssertNotNil(engine.eqGroupDesignPendingForNextBuild(), "\(rate)")
            EQGroupFIRCache.shared.removeAll()
            let before = EQGroupFIRCache.shared.designCount
            await engine.prepareEQFIRForNextStartOffMain()
            let designed = EQGroupFIRCache.shared.designCount
            XCTAssertGreaterThan(designed, before, "\(rate): the group list was designed before the start")
            _ = try eq.groupCurves(shape: shape, sampleRate: rate)  // what the build does on the main actor
            XCTAssertEqual(EQGroupFIRCache.shared.designCount, designed, "\(rate): the build designs nothing")
        }
    }

    func testAStereoBuildHasNoGroupDesignPending() throws {
        let engine = try engine()
        try engine.replaceStereoEQConfiguration(linear(2))
        XCTAssertNil(engine.eqGroupDesignPendingForNextBuild())
    }

    func testWideRebuildWaitsForTheGroupDesign() async throws {
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
        let engine = try wideEngine(rate: 96_000)
        var eq = linear(2.25)
        eq.setGroupBands([EQBand(type: .peaking, frequencyHz: 250, gainDB: -3, q: 1)], for: .fronts, roleCodes: shape.roleCodes)
        try await engine.applyEQConfigurationOffMain(eq)
        EQGroupFIRCache.shared.removeAll()
        var ran = 0
        var started = false
        engine.eqOffMain.groupDesignWillStart = { started = true }
        let task = try XCTUnwrap(engine.rebuildAfterEQFIRDesignOffMain(stillWanted: { true }) { ran += 1 })
        XCTAssertEqual(ran, 0, "the rebuild waits for the design")
        await task.value
        XCTAssertTrue(started)
        XCTAssertEqual(ran, 1)
    }

    // MARK: G126 supersession

    func testContentPresetSelectSupersededDuringItsDesignAppliesNothing() async throws {
        let engine = try engine()
        let product = ProductController(audioEngine: engine)
        let target = linear(5)
        try await engine.applyEQConfigurationOffMain(target)
        let preset = product.profiles.saveCurrentContentPreset(named: "Linear 5")
        try await engine.applyEQConfigurationOffMain(linear(-2, f: 300))
        let before = engine.stereoEQConfiguration
        let selectedBefore = product.profiles.selectedContentPresetID
        engine.eqFIRCache.removeAll()
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            _ = engine.beginEQOffMainRequest(editBase: nil)  // an edit or another preset starts meanwhile
        }
        try await product.selectContentPreset(preset)
        XCTAssertEqual(engine.stereoEQConfiguration, before, "the superseded select applied nothing")
        XCTAssertEqual(product.profiles.selectedContentPresetID, selectedBefore)

        try await product.selectContentPreset(preset)
        XCTAssertEqual(product.profiles.selectedContentPresetID, preset)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
    }

    func testContentABAuditionSupersededDuringItsDesignAppliesNothing() async throws {
        let engine = try engine()
        let product = ProductController(audioEngine: engine)
        let ab = product.abComparison
        try await engine.applyEQConfigurationOffMain(linear(5))
        ab.capture(.a)
        try await engine.applyEQConfigurationOffMain(linear(-2, f: 300))
        ab.capture(.b)
        let live = engine.stereoEQConfiguration
        engine.eqFIRCache.removeAll()
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            _ = engine.beginEQOffMainRequest(editBase: nil)
        }
        await ab.audition(.a)
        XCTAssertNil(ab.activeSlot, "the superseded audition switched nothing")
        XCTAssertEqual(engine.stereoEQConfiguration, live)
        XCTAssertFalse(ab.isSwitching)
    }

    /// The rebuild work items: replaced, cancelled, or the session stopped while the design ran: the rebuild never runs.
    private func pendingRebuildEngine() async throws -> AudioIOEngine {
        let engine = try engine()
        try await engine.applyEQConfigurationOffMain(linear(4))
        engine.eqFIRCache.removeAll()
        return engine
    }

    func testAReplacedOrCancelledReconfigurationIsDropped() async throws {
        for variant in ["replaced", "cancelled", "stopped"] {
            let engine = try await pendingRebuildEngine()
            try engine.setLifecycle(.reconfiguring)
            let item = DispatchWorkItem {}
            engine.recovery.scheduleReconfiguration(item)
            let key = EQFIRProgramKey(engine.renderStereoEQConfiguration, sampleRate: 48_000)
            let handled = engine.recovery.sampleRateChangesHandled
            engine.eqOffMain.designWillStart = {
                engine.eqOffMain.designWillStart = nil
                switch variant {
                case "replaced": engine.recovery.scheduleReconfiguration(DispatchWorkItem {})
                case "cancelled": item.cancel()
                default: try? engine.setLifecycle(.stopping)
                }
            }
            engine.performSampleRateReconfigurationAfterEQDesign(countsAsSampleRateChange: true)
            try await settle { engine.eqFIRCache.hasDesign(key) }
            XCTAssertEqual(engine.recovery.sampleRateChangesHandled, handled, variant)
            XCTAssertNotEqual(engine.lifecycleState, .running, variant)
            if variant != "stopped" { XCTAssertEqual(engine.lifecycleState, .reconfiguring, "\(variant): the rebuild never ran") }
        }
    }

    func testAReplacedOrCancelledRecoveryAttemptIsDropped() async throws {
        for variant in ["replaced", "cancelled", "stopped"] {
            let engine = try await pendingRebuildEngine()
            try engine.setLifecycle(.recoveringOutput)
            let generation = engine.recovery.beginRecoveryGeneration()
            let item = DispatchWorkItem {}
            engine.recovery.scheduleRecovery(item)
            let key = EQFIRProgramKey(engine.renderStereoEQConfiguration, sampleRate: 48_000)
            let attempts = engine.recovery.recoveryAttempts
            engine.eqOffMain.designWillStart = {
                engine.eqOffMain.designWillStart = nil
                switch variant {
                case "replaced": engine.recovery.scheduleRecovery(DispatchWorkItem {})
                case "cancelled": item.cancel()
                default: try? engine.setLifecycle(.stopping)
                }
            }
            engine.performRecoveryAttemptAfterEQDesign(generation: generation)
            try await settle { engine.eqFIRCache.hasDesign(key) }
            XCTAssertEqual(engine.recovery.recoveryAttempts, attempts, "\(variant): no attempt ran")
        }
    }

    // MARK: G126 stall probe

    func testStartAndRebuildPathsDoNotStallTheMainThreadAtEveryRate() async throws {
        for rate in Self.rates {
            let label = "\(Int(rate)) Hz"
            let engine = try engine(rate: rate, session: false)
            try engine.replaceStereoEQConfiguration(linear(4))
            let probe = MainThreadStallProbe()
            probe.start()
            await engine.prepareEQFIRForNextStartOffMain()  // a user start
            probe.stop()
            XCTAssertNil(probe.failure("start prewarm at \(label)"))
            XCTAssertNil(engine.eqFIRDesignPendingForNextBuild(refreshing: false), label)

            // A rebuild at a new rate: the session's cache is for another rate, the rebuild designs off main first.
            let session = try CoreAudioTransportSession(testingSelectedOutput: output(rate), sampleRate: rate)
            session.markIOStartedForTesting()
            defer { session.stop(fadeOut: false) }
            engine.eqFIRCache.removeAll()
            let rebuildProbe = MainThreadStallProbe()
            rebuildProbe.start()
            var ran = false
            let task = try XCTUnwrap(engine.rebuildAfterEQFIRDesignOffMain(stillWanted: { true }) { ran = true }, label)
            await task.value
            rebuildProbe.stop()
            XCTAssertNil(rebuildProbe.failure("rebuild at \(label)"))
            XCTAssertTrue(ran, label)
            XCTAssertEqual(engine.eqFIRSyncDesignCount, 0, label)
        }
    }
}
