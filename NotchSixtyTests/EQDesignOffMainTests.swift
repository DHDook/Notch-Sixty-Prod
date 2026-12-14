import XCTest
@testable import NotchSixty

/// E38 I9 S24 (G90): the EQ FIR is designed off the main actor on the engine's apply paths (undo, A/B, import, Bypass,
/// start, rate-change rebuilds), and a request superseded while it designs never lands. Supersession is driven by the
/// DEBUG `designWillStart` hook, which runs on the main actor as a design starts, so no test relies on task ordering
/// or sleeps. Sessions use the testing initialiser (IO not started), so nothing reaches Core Audio.
@MainActor
final class EQDesignOffMainTests: XCTestCase {
    private func output(_ rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_524, uid: "e38-s24", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 2)
    }

    private func engine(rate: Double = 48_000, session: Bool = true) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output(rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "e38-s24")
        if session {
            let made = try CoreAudioTransportSession(testingSelectedOutput: output(rate), sampleRate: rate)
            made.markIOStartedForTesting()  // the engine's own publish path runs; there are no IO procs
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

    // MARK: Replacement (undo, fit, paste) at every standard rate

    func testReplacementDesignsOffMainAndLandsAtEveryRate() async throws {
        for rate in EQRenderHarness.rates {
            let engine = try engine(rate: rate)
            let target = linear(5)
            try await engine.applyEQConfigurationOffMain(target)
            XCTAssertEqual(engine.stereoEQConfiguration, target, "\(rate)")
            XCTAssertEqual(engine.eqFIRSyncDesignCount, 0, "\(rate): nothing designed on the main actor")
            XCTAssertGreaterThan(engine.eqFIRDesignCount, 0, "\(rate): designed off main")
            XCTAssertTrue(engine.eqFIRCache.hasDesign(EQFIRProgramKey(target, sampleRate: rate)), "\(rate)")
            XCTAssertNil(engine.eqOffMain.pending, "\(rate)")
        }
    }

    // MARK: A stale design never wins

    func testSupersededRequestAppliesNothingAndTheNewerOneLands() async throws {
        let engine = try engine()
        let before = engine.stereoEQConfiguration
        let stale = linear(6), newer = linear(-6, f: 300)
        var newerRevision: Int?
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            newerRevision = engine.beginEQOffMainRequest(editBase: newer)  // a newer request starts while `stale` designs
        }
        let applied = try await engine.applyAfterEQDesignOffMain(storing: stale) {
            try engine.replaceStereoEQConfiguration(stale)
        }
        XCTAssertFalse(applied, "the superseded request reports it applied nothing")
        XCTAssertEqual(engine.stereoEQConfiguration, before, "the stale design never lands")
        XCTAssertEqual(engine.eqOffMain.pending, newer, "the newer request's base is kept")
        let revision = try XCTUnwrap(newerRevision)
        XCTAssertTrue(engine.isCurrentEQOffMainRequest(revision))
        engine.endEQOffMainRequest(revision)

        try await engine.applyEQConfigurationOffMain(newer)
        XCTAssertEqual(engine.stereoEQConfiguration, newer)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
    }

    func testCancelledPartnerPrewarmStoresNothing() async throws {
        let engine = try engine()
        let partner = linear(-4, f: 250)
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            engine.prewarmEQFIRPartner(nil)  // the comparison ended while the partner designed
        }
        engine.prewarmEQFIRPartner(partner)
        let task = try XCTUnwrap(engine.eqOffMain.partnerPrewarm, "the partner designs in the background")
        await task.value
        XCTAssertFalse(engine.eqFIRCache.hasDesign(EQFIRProgramKey(partner, sampleRate: 48_000)))
        XCTAssertNil(engine.eqOffMain.partnerPrewarm)
    }

    func testPartnerPrewarmDesignsOffMainAndSkipsACachedPartner() async throws {
        let engine = try engine()
        let partner = linear(-4, f: 250)
        engine.prewarmEQFIRPartner(partner)
        await engine.eqOffMain.partnerPrewarm?.value
        XCTAssertTrue(engine.eqFIRCache.hasDesign(EQFIRProgramKey(partner, sampleRate: 48_000)))
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
        engine.prewarmEQFIRPartner(partner)
        XCTAssertNil(engine.eqOffMain.partnerPrewarm, "a cached partner starts no task")
    }

    // MARK: Bypass

    func testLeavingBypassDesignsAnEQChangedWhileBypassedOffMain() async throws {
        let engine = try engine()
        try engine.setGlobalDSPBypassed(true)
        let target = linear(3)
        try engine.replaceStereoEQConfiguration(target)
        XCTAssertEqual(engine.eqFIRDesignCount, 0, "bypassed, nothing is designed")
        try await engine.toggleGlobalDSPBypassOffMain()
        XCTAssertFalse(engine.playbackControlConfiguration.globalBypassed)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
        XCTAssertGreaterThan(engine.eqFIRDesignCount, 0)
        XCTAssertNil(engine.eqOffMain.pendingBypass)
    }

    func testSupersededBypassRequestAppliesNothing() async throws {
        let engine = try engine()
        try engine.setGlobalDSPBypassed(true)
        try engine.replaceStereoEQConfiguration(linear(3))
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            engine.eqOffMain.playbackToken &+= 1  // a newer Bypass request started while this one designed
        }
        try await engine.setGlobalDSPBypassedOffMain(false)
        XCTAssertTrue(engine.playbackControlConfiguration.globalBypassed, "the stale request changed nothing")
    }

    func testASynchronousBypassMadeWhileDesigningWins() async throws {
        let engine = try engine()
        try engine.setGlobalDSPBypassed(true)
        try engine.replaceStereoEQConfiguration(linear(3))
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            try? engine.setGlobalDSPBypassed(true)  // e.g. automation, while the off-main un-bypass designs
        }
        try await engine.setGlobalDSPBypassedOffMain(false)
        XCTAssertTrue(engine.playbackControlConfiguration.globalBypassed, "the later synchronous request wins")
        XCTAssertNil(engine.eqOffMain.pendingBypass)
    }

    // MARK: Start and rebuilds

    func testNextStartPrewarmDesignsAtTheOutputRateOffMain() async throws {
        for rate in [44_100.0, 384_000] {
            let engine = try engine(rate: rate, session: false)
            let target = linear(4)
            try engine.replaceStereoEQConfiguration(target)
            XCTAssertNotNil(engine.eqFIRDesignPendingForNextBuild(refreshing: false))
            await engine.prepareEQFIRForNextStartOffMain()
            XCTAssertTrue(engine.eqFIRCache.hasDesign(EQFIRProgramKey(target, sampleRate: rate)), "\(rate)")
            XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
            XCTAssertNil(engine.eqFIRDesignPendingForNextBuild(refreshing: false), "\(rate): the start will hit the cache")
        }
    }

    func testRebuildRunsAtOnceWhenNothingNeedsDesigning() throws {
        let engine = try engine(session: false)
        var ran = 0
        let task = engine.rebuildAfterEQFIRDesignOffMain(stillWanted: { true }) { ran += 1 }
        XCTAssertNil(task)
        XCTAssertEqual(ran, 1)
    }

    func testRebuildWaitsForTheDesignAndHonoursStillWanted() async throws {
        let engine = try engine(session: false)
        try engine.replaceStereoEQConfiguration(linear(4))
        var ran = 0
        let dropped = try XCTUnwrap(engine.rebuildAfterEQFIRDesignOffMain(stillWanted: { false }) { ran += 1 })
        await dropped.value
        XCTAssertEqual(ran, 0, "a rebuild no longer wanted (stop, newer request) is dropped")
        try engine.replaceStereoEQConfiguration(linear(-2))
        let wanted = try XCTUnwrap(engine.rebuildAfterEQFIRDesignOffMain(stillWanted: { true }) { ran += 1 })
        XCTAssertEqual(ran, 0, "the rebuild waits for the design")
        await wanted.value
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
    }

    func testANewSessionKeepsOnlyDesignsAtItsRate() {
        var cache = EQFIRProgramCache()
        let design = EQFIRDesign(left: [1], right: nil, declaredLatencyFrames: 0, designInfo: nil)
        let at48 = EQFIRProgramKey(linear(1), sampleRate: 48_000)
        let at96 = EQFIRProgramKey(linear(1), sampleRate: 96_000)
        cache.insert(design, for: at48)
        cache.insert(design, for: at96)
        cache.protect(at48)
        cache.keepOnly(sampleRate: 96_000)
        XCTAssertFalse(cache.hasDesign(at48))
        XCTAssertTrue(cache.hasDesign(at96))
        XCTAssertEqual(cache.syncDesignCount, 0, "inserted designs are not main-actor designs")
        _ = cache.design(for: EQFIRProgramKey(linear(2), sampleRate: 96_000)) { design }
        XCTAssertEqual(cache.syncDesignCount, 1)
    }

    // MARK: A/B and import

    func testABSwitchToAnUncachedSlotDesignsOffMain() async throws {
        let engine = try engine()
        let product = profiles(engine)
        let comparison = product.eqComparison
        try await engine.applyEQConfigurationOffMain(linear(6))
        let b = linear(-5, f: 300)
        comparison.restore(.init(active: EQComparisonSlot.a.rawValue, other: b))
        engine.prewarmEQFIRPartner(nil)  // stop the background partner design: the switch itself must design B
        XCTAssertFalse(engine.eqFIRCache.hasDesign(EQFIRProgramKey(b, sampleRate: 48_000)))
        try await comparison.selectOffMain(.b, history: nil)
        XCTAssertEqual(comparison.activeSlot, .b)
        XCTAssertTrue(EQComparisonController.sameIgnoringBypass(engine.stereoEQConfiguration, b))
        XCTAssertFalse(comparison.isSwitching)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
        await engine.eqOffMain.partnerPrewarm?.value
        try await comparison.keepOffMain(.a, history: nil)
        XCTAssertFalse(comparison.isComparing)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
        withExtendedLifetime(product) {}
    }

    func testImportDesignsOffMainAndASupersededImportChangesNothing() async throws {
        let engine = try engine()
        let imported = PresetInterchangeImport(
            stereoEQ: linear(3), inputPreampDB: -2, dynamics: nil, suggestedName: "Imported", warnings: [])
        let preampBefore = engine.gainConfiguration.inputPreampDB
        engine.eqOffMain.designWillStart = {
            engine.eqOffMain.designWillStart = nil
            _ = engine.beginEQOffMainRequest(editBase: nil)
        }
        let first = try await PresetImportApplier.applyOffMain(imported, to: engine)
        XCTAssertFalse(first)
        XCTAssertEqual(engine.gainConfiguration.inputPreampDB, preampBefore, "a superseded import changes nothing")
        XCTAssertNotEqual(engine.stereoEQConfiguration, imported.stereoEQ)

        let second = try await PresetImportApplier.applyOffMain(imported, to: engine)
        XCTAssertTrue(second)
        XCTAssertEqual(engine.stereoEQConfiguration, imported.stereoEQ)
        XCTAssertEqual(engine.gainConfiguration.inputPreampDB, -2, accuracy: 1e-9)
        XCTAssertEqual(engine.eqFIRSyncDesignCount, 0)
    }
}
