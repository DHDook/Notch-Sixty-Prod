import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 I9 S30 (G127 to G130): the output-follow and paused-output starts, the profile-only preset select, the wide next-build
/// shape without a session, the Blind Listening preparation and the Bypass-during-switch case, each off the main actor with
/// supersession and a stall probe at the eight rates. (G131, the ControlService serialisation, is in `ControlServiceTests`;
/// the driver and coordinator sides of G127 are in `OutputFollowEventDriverTests` and `OutputFollowCoordinatorTests`.)
@MainActor
final class EQDesignOffMainS30Tests: XCTestCase {
    private static let rates = EQRenderHarness.rates

    private func device(_ uid: String, rate: Double, channels: UInt32 = 2) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: UInt32(9_600 + uid.utf8.count), uid: uid, name: uid, nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: channels)
    }

    /// An engine on output "a" (48 kHz) with a running stereo session, and a second output "b" at `rate`.
    private func engine(otherRate rate: Double, session: Bool = true) throws -> AudioIOEngine {
        let a = device("a", rate: 48_000)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [a, device("b", rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "a")
        if session {
            let made = try CoreAudioTransportSession(testingSelectedOutput: a, sampleRate: 48_000)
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

    // MARK: G127 output follow and paused start

    func testFollowPlanDesignsAtTheNewOutputsRateOffMainAtEveryRate() async throws {
        for rate in Self.rates {
            let engine = try engine(otherRate: rate)
            try engine.replaceStereoEQConfiguration(linear(4 + rate / 1e6))
            engine.eqFIRCache.removeAll()
            let plan = try XCTUnwrap(engine.eqFollowDesignPlan(toUID: "b", system: nil, requiresActive: true), "\(rate)")
            XCTAssertEqual(plan.sampleRate, rate)
            XCTAssertTrue(plan.designsMain)
            let syncBefore = engine.eqFIRSyncDesignCount
            let probe = MainThreadStallProbe()
            probe.start()
            await engine.prepareEQFollowDesign(plan)
            probe.stop()
            XCTAssertNil(probe.failure("follow design at \(Int(rate)) Hz"))
            XCTAssertTrue(engine.eqFIRCache.hasDesign(EQFIRProgramKey(plan.rendered, sampleRate: rate)), "\(rate)")
            XCTAssertNil(engine.eqFollowDesignPlan(toUID: "b", system: nil, requiresActive: true), "\(rate): nothing left to design")
            XCTAssertEqual(engine.eqFIRSyncDesignCount, syncBefore, "\(rate)")
        }
    }

    func testFollowPlanNeedsAnActiveEngineOnlyWhenAskedAndNeverForABypassedEQ() throws {
        let idle = try engine(otherRate: 96_000, session: false)
        try idle.replaceStereoEQConfiguration(linear(4))
        XCTAssertNil(idle.eqFollowDesignPlan(toUID: "b", system: nil, requiresActive: true), "an idle engine does not start")
        XCTAssertNotNil(idle.eqFollowDesignPlan(toUID: "b", system: nil, requiresActive: false), "a paused-output start does")
        XCTAssertNil(idle.eqFollowDesignPlan(toUID: "missing", system: nil, requiresActive: false))
        var bypassed = linear(4)
        bypassed.bypassed = true
        try idle.replaceStereoEQConfiguration(bypassed)
        XCTAssertNil(idle.eqFollowDesignPlan(toUID: "b", system: nil, requiresActive: false), "a bypassed EQ designs nothing")
    }

    func testProfileOnlyPresetSelectDesignsOffMainAndASupersededOneAppliesNothing() async throws {
        for rate in [48_000.0, 192_000, 384_000] {
            let a = device("a", rate: rate)
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [a]))
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: "a")
            let made = try CoreAudioTransportSession(testingSelectedOutput: a, sampleRate: rate)
            made.markIOStartedForTesting()
            addTeardownBlock { @MainActor in made.stop(fadeOut: false) }
            try engine.installTestingStereoSession(made)
            let product = profiles(engine)
            try await engine.applyEQConfigurationOffMain(linear(5))
            let preset = product.saveCurrentContentPreset(named: "Linear \(Int(rate))")
            try await engine.applyEQConfigurationOffMain(linear(-2, f: 300))
            let before = engine.stereoEQConfiguration
            engine.eqFIRCache.removeAll()
            let probe = MainThreadStallProbe()
            probe.start()
            // Superseded: another EQ request starts while the preset's design runs.
            engine.eqOffMain.designWillStart = {
                engine.eqOffMain.designWillStart = nil
                _ = engine.beginEQOffMainRequest(editBase: nil)
            }
            await product.selectContentPreset(preset)
            XCTAssertEqual(engine.stereoEQConfiguration, before, "\(rate): the superseded select applied nothing")
            await product.selectContentPreset(preset)
            probe.stop()
            XCTAssertNil(probe.failure("preset select at \(Int(rate)) Hz"))
            XCTAssertEqual(product.selectedContentPresetID, preset, "\(rate)")
            XCTAssertEqual(engine.eqFIRSyncDesignCount, 0, "\(rate)")
        }
    }

    // MARK: G128 the wide next-build shape

    private func fiveOneProfile(device uid: String) -> OutputDeviceProfileConfiguration {
        func endpoint(_ channel: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel) }
        let speakers = OutputProgramLayout.fiveOne.roles
            .filter { $0 != .lowFrequencyEffects }
            .enumerated()
            .map { SemanticSpeakerOutputAssignment(role: $1, destination: endpoint(UInt32($0)), calibration: nil) }
        return OutputDeviceProfileConfiguration(
            enabled: true, programLayout: .fiveOne, speakerAssignments: speakers,
            subwooferAssignments: [PhysicalSubwooferOutputAssignment(index: 0, destination: endpoint(6), calibration: nil)],
            synchronizationMode: .automatic, referenceDeviceUID: uid)
    }

    func testWideShapeWithoutASessionComesFromTheRoutePlanTheBuildMakes() throws {
        let avr = device("avr", rate: 96_000, channels: 16)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [avr]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "avr")
        XCTAssertNil(engine.eqGroupShapeForNextBuild, "no profile: a stereo build")
        var bass = BassManagementConfiguration()
        bass.enabled = true
        try engine.replaceBassManagementConfiguration(bass)
        let profile = fiveOneProfile(device: "avr")
        try engine.replaceOutputDeviceProfileConfiguration(profile)
        let plan = try profile.makeLivePlan(
            availableDevices: [avr], sampleRate: 96_000, selectedOutputUID: "avr", bassManagementEnabled: true)
        let expected = try XCTUnwrap(UnifiedGraphLayoutShape(roles: plan.programLayout.roles))
        XCTAssertEqual(engine.eqGroupShapeForNextBuild, expected)

        // A plan the build would refuse (its endpoints name a device that is not there) leaves nothing to prewarm.
        XCTAssertNil(engine.eqGroupShapeForBuild(
            output: avr, headphone: nil, routing: nil, profile: fiveOneProfile(device: "ghost"), bassManagementEnabled: true))
    }

    func testFollowPlanTakesTheIncomingSystemsWideShapeAndDesignsItsGroupFIRsOffMain() async throws {
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
        for rate in Self.rates {
            let avr = device("avr", rate: rate, channels: 16)
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [avr]))
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: "avr")
            var eq = linear(1.5 + rate / 1e6)
            eq.setGroupBands([EQBand(type: .peaking, frequencyHz: 200, gainDB: -4, q: 1)], for: .centre, roleCodes: shape.roleCodes)
            try engine.replaceStereoEQConfiguration(eq)
            var system = PlaybackSystemState()
            system.outputDeviceProfile = fiveOneProfile(device: "avr")
            system.bassManagement.enabled = true
            XCTAssertNil(engine.eqFollowDesignPlan(toUID: "avr", system: nil, requiresActive: false)?.groupShape, "\(rate): the current settings are stereo")
            let plan = try XCTUnwrap(engine.eqFollowDesignPlan(toUID: "avr", system: system, requiresActive: false), "\(rate)")
            XCTAssertNotNil(plan.groupShape, "\(rate)")
            EQGroupFIRCache.shared.removeAll()
            let before = EQGroupFIRCache.shared.designCount
            let probe = MainThreadStallProbe()
            probe.start()
            await engine.prepareEQFollowDesign(plan)
            probe.stop()
            XCTAssertNil(probe.failure("wide follow design at \(Int(rate)) Hz"))
            let designed = EQGroupFIRCache.shared.designCount
            XCTAssertGreaterThan(designed, before, "\(rate)")
            _ = try eq.groupCurves(shape: shape, sampleRate: rate)
            XCTAssertEqual(EQGroupFIRCache.shared.designCount, designed, "\(rate): the build designs nothing")
        }
    }

    // MARK: G129 Blind Listening preparation

    @MainActor private final class GatedPlayer: ContentAuditionPlaying {
        var unavailableReason: String?
        var isSwitching = false
        var outputSampleRate = 48_000.0
        var current: ContentABAuditionState
        var applied: [ContentABAuditionState] = []
        var prepared: [Int] = []
        var gate: CheckedContinuation<Void, Never>?
        init(current: ContentABAuditionState) { self.current = current }
        func currentContentState() -> ContentABAuditionState { current }
        func apply(_ state: ContentABAuditionState, attenuationDB: Double) throws { applied.append(state) }
        func restoreApplied() throws {}
        func eqDesignPending(for states: [ContentABAuditionState]) -> Bool { true }
        func prepareEQDesigns(for states: [ContentABAuditionState]) async {
            await withCheckedContinuation { gate = $0 }
            prepared.append(states.count)
        }
    }

    private func blindModel() throws -> (BlindLiveModel, GatedPlayer) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let product = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("p.json"))
        let band = EQBand(enabled: true, type: .peaking, frequencyHz: 1_000, gainDB: 6, q: 1, slope: .db12)
        let player = GatedPlayer(current: ContentABAuditionState(
            stereoEQ: StereoEQConfiguration(channelMode: .linked, editChannel: .linked, phaseMode: .linearPhase, bypassed: false, linkedBands: [band]),
            inputPreampDB: 0, headroomAttenuationDB: 0, dynamics: DynamicsConfiguration()))
        let model = BlindLiveModel(
            profiles: product, history: BlindTestHistoryStore(url: root.appendingPathComponent("h.json")), player: player)
        model.switchHold = 0
        return (model, player)
    }

    private func release(_ player: GatedPlayer) async {
        for _ in 0..<100_000 where player.gate == nil { await Task.yield() }
        let gate = player.gate
        player.gate = nil
        gate?.resume()
    }

    func testBlindPreparationBuildsTheTestWhenNothingChangedMeanwhile() async throws {
        let (model, player) = try blindModel()
        model.start()
        XCTAssertTrue(model.isPreparing)
        await release(player)
        await model.awaitPreparation()
        XCTAssertNotNil(model.service, model.error ?? "no test")
        XCTAssertFalse(model.isPreparing)
    }

    func testBlindPreparationDropsTheTestWhenTheSettingsChangedWhileDesigning() async throws {
        let (model, player) = try blindModel()
        model.start()
        var changed = player.current
        changed.inputPreampDB = -3  // the "current" side is something else by the time the designs are done
        player.current = changed
        await release(player)
        await model.awaitPreparation()
        XCTAssertNil(model.service, "a test is never built from sides captured before the change")
        XCTAssertNotNil(model.error)
        XCTAssertFalse(model.isPreparing)
    }

    func testBlindPreparationDropsTheTestWhenThePairChangedOrTheTestWasStopped() async throws {
        let (model, player) = try blindModel()
        model.start()
        model.sideBID = "everythingOff"
        await release(player)
        await model.awaitPreparation()
        XCTAssertNil(model.service)

        model.sideBID = "off"
        model.start()
        model.stop()  // cancels the preparation
        await release(player)
        await model.awaitPreparation()
        XCTAssertNil(model.service, "a stopped preparation builds nothing")
        XCTAssertNil(model.error)
        XCTAssertFalse(model.isPreparing)
    }

    func testPreparingEQDesignsStopsBetweenSidesWhenCancelled() async throws {
        let a = device("a", rate: 48_000)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [a]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "a")
        let made = try CoreAudioTransportSession(testingSelectedOutput: a, sampleRate: 48_000)
        made.markIOStartedForTesting()
        addTeardownBlock { @MainActor in made.stop(fadeOut: false) }
        try engine.installTestingStereoSession(made)
        let player = ProfileContentAuditionPlayer(profiles: profiles(engine))
        var first = player.currentContentState(), second = first
        first.stereoEQ = linear(3)
        second.stereoEQ = linear(-4, f: 400)
        var designsStarted = 0
        engine.eqOffMain.designWillStart = { designsStarted += 1 }
        let task = Task { @MainActor in await player.prepareEQDesigns(for: [first, second]) }
        task.cancel()
        await task.value
        XCTAssertLessThan(designsStarted, 2, "a cancelled preparation does not design every side")
        XCTAssertTrue(engine.eqFIRDesignNeeded(rendering: second.stereoEQ), "the second side was left alone")
    }

    // MARK: G130 Bypass pending during a system switch

    func testASystemSwitchDesignsForTheBypassStateItWillRenderWithAtEveryRate() async throws {
        for rate in Self.rates {
            let engine = try engine(otherRate: rate)
            let product = profiles(engine)
            try await engine.setGlobalDSPBypassedOffMain(true)
            try engine.replaceStereoEQConfiguration(linear(4 + rate / 1e6))  // changed while bypassed: not designed yet
            let other = product.saveCurrentSystemProfile(named: "Other \(Int(rate))")
            engine.eqFIRCache.removeAll()
            let syncBefore = engine.eqFIRSyncDesignCount
            // Leaving Bypass is requested, and the system switch is requested while it designs.
            var switched = false
            engine.eqOffMain.designWillStart = {
                engine.eqOffMain.designWillStart = nil
                Task { @MainActor in
                    await product.selectSystemProfileOffMain(other)
                    switched = true
                }
            }
            let probe = MainThreadStallProbe()
            probe.start()
            try await engine.setGlobalDSPBypassedOffMain(false)
            for _ in 0..<400_000 where !switched { await Task.yield() }
            probe.stop()
            XCTAssertTrue(switched, "\(rate)")
            XCTAssertNil(probe.failure("bypass and switch at \(Int(rate)) Hz"))
            XCTAssertFalse(engine.playbackControlConfiguration.globalBypassed, "\(rate)")
            XCTAssertEqual(product.selectedSystemProfileID, other, "\(rate)")
            XCTAssertEqual(engine.eqFIRSyncDesignCount, syncBefore, "\(rate): neither designed on the main actor")
        }
    }

    func testASwitchGatheredWhileABypassRequestIsPendingDesignsForThatRequest() async throws {
        let engine = try engine(otherRate: 48_000)
        let product = profiles(engine)
        try await engine.setGlobalDSPBypassedOffMain(true)
        try engine.replaceStereoEQConfiguration(linear(4))
        let other = product.saveCurrentSystemProfile(named: "Other")
        engine.eqFIRCache.removeAll()
        engine.eqOffMain.pendingBypass = false  // a request to leave Bypass is pending
        await product.prepareEQDesignOffMain(system: product.systemProfiles.first { $0.id == other }?.state)
        engine.eqOffMain.pendingBypass = nil
        XCTAssertFalse(engine.eqFIRDesignNeeded(rendering: engine.renderStereoEQConfiguration,
            playback: { var p = engine.playbackControlConfiguration; p.globalBypassed = false; return p }()),
            "the design was made for the Bypass state the request will leave")
    }
}
