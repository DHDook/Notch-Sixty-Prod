import XCTest
@testable import NotchSixty

/// E35 S3: "Compare blind…" for 3D sound from two speakers through the E12 S26 comparison service. The level model at
/// the eight standard rates (exact on flat synthetic filters, matched within the E12 tolerance on real designs), the
/// sides, switching, restore on every exit, the page model and request, and the production wiring to the engine.
@MainActor
final class BlindSpeaker3DComparisonTests: XCTestCase {
    static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let on = Speaker3DSettings(enabled: true, strength: 0.8, halfAngleDegrees: 30, distanceMeters: 2)
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("blind3d-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    @MainActor
    final class FakeSpeaker3D: Speaker3DComparing {
        var settings: Speaker3DSettings
        var status: Speaker3DStatus = .active(predictedSeparationDB: 20, latencyMilliseconds: 45, headroomDB: 6)
        var parameters: [Float]?
        var storedSettings: Speaker3DSettings?
        var failApply = false
        private(set) var applied: [Speaker3DSettings] = []

        init(settings: Speaker3DSettings, parameters: [Float]?) {
            self.settings = settings
            self.parameters = parameters
            storedSettings = settings
        }

        func stageParameters(sampleRate: Double) -> [Float]? { parameters }
        func apply(_ settings: Speaker3DSettings) throws {
            if failApply { throw Speaker3DComparisonError.levelModel }
            applied.append(settings)
            self.settings = settings
        }
    }

    private final class Clock { var now = Date(timeIntervalSince1970: 9_000) }

    private var content: ContentABAuditionState {
        ContentABAuditionState(
            stereoEQ: StereoEQConfiguration(), inputPreampDB: 0, headroomAttenuationDB: 0, dynamics: DynamicsConfiguration())
    }

    /// A stage list whose filters are flat: own path a pure delay of `delay` taps, cross path `cross` times that delay.
    private func flatParameters(tapCount: Int = 64, delay: Int = 32, own: Float = 1, cross: Float) -> [Float] {
        var p: [Float] = [Float(tapCount), Float(delay), 1, 6]
        for (speaker, input) in [(0, 0), (0, 1), (1, 0), (1, 1)] {
            var taps = [Float](repeating: 0, count: tapCount)
            taps[delay] = speaker == input ? own : cross
            p += taps
        }
        return p
    }

    private func designParameters(_ rate: Double) throws -> [Float] {
        try CrosstalkCancellerDesign.model(sampleRate: rate, halfAngleDegrees: 30, distanceMeters: 2, strength: 1).parameters
    }

    // MARK: Level model

    func testFlatFiltersReadTheirExactPowerAtEightRates() throws {
        let p = flatParameters(cross: 0.5)
        for rate in Self.rates {
            // Strength 0: each speaker plays its own input delayed; a dry pair reads 2.
            let off = try XCTUnwrap(Speaker3DLevelModel.powerRatio(parameters: p, strength: 0, sampleRate: rate), "\(rate)")
            XCTAssertEqual(off, 2, accuracy: 1e-6, "\(rate)")
            // Strength 1: own 1 plus cross 0.25, added as power, per speaker.
            let full = try XCTUnwrap(Speaker3DLevelModel.powerRatio(parameters: p, strength: 1, sampleRate: rate), "\(rate)")
            XCTAssertEqual(full, 2.5, accuracy: 1e-6, "\(rate)")
            // Strength 0.5: the own path is (0.5 + 0.5) delay, the cross path 0.25.
            let half = try XCTUnwrap(Speaker3DLevelModel.powerRatio(parameters: p, strength: 0.5, sampleRate: rate), "\(rate)")
            XCTAssertEqual(half, 2 + 2 * 0.0625, accuracy: 1e-6, "\(rate)")
        }
    }

    func testMalformedListsAreRefused() {
        XCTAssertNil(Speaker3DLevelModel.powerRatio(parameters: [64, 32, 1], strength: 1, sampleRate: 48_000))
        XCTAssertNil(Speaker3DLevelModel.powerRatio(parameters: [64, 64, 1, 0] + [Float](repeating: 0, count: 256), strength: 1, sampleRate: 48_000))
        XCTAssertNil(Speaker3DLevelModel.powerRatio(parameters: flatParameters(cross: 0), strength: 1.5, sampleRate: 48_000))
        XCTAssertNil(Speaker3DLevelModel.powerRatio(parameters: Array(flatParameters(cross: 0).dropLast()), strength: 1, sampleRate: 48_000))
    }

    func testRealDesignsMatchWithinToleranceAndTrimTheLouderSideAtEightRates() throws {
        for rate in Self.rates {
            let speaker = FakeSpeaker3D(settings: on, parameters: try designParameters(rate))
            let match = try BlindLiveComparison.speaker3DMatch(speaker3D: speaker, content: content, sampleRate: rate)
            XCTAssertTrue(match.isElectricalModel, "\(rate)")
            XCTAssertFalse(match.isApproximate, "\(rate)")
            XCTAssertNotEqual(match.levelADB, match.levelBDB, accuracy: 0.01, "the canceller changes the level at \(rate)")
            XCTAssertLessThanOrEqual(match.remainingDifferenceDB, ComparisonLevelMatch.toleranceDB, "\(rate)")
            XCTAssertEqual(match.levelADB + match.trimADB, match.levelBDB + match.trimBDB, accuracy: ComparisonLevelMatch.toleranceDB, "\(rate)")
            let louder: ComparisonLevelMatch.Side = match.levelADB > match.levelBDB ? .a : .b
            XCTAssertEqual(match.trimmedSide, louder, "the louder side is turned down at \(rate)")
            XCTAssertLessThanOrEqual(max(match.gainA, match.gainB), 1, "nothing is raised at \(rate)")
            XCTAssertGreaterThan(min(match.trimADB, match.trimBDB), -24, "within the trim range at \(rate)")
        }
    }

    // MARK: Service

    private func service(
        _ speaker: FakeSpeaker3D, player: BlindLiveComparisonTests.FakePlayer, clock: Clock = Clock()
    ) throws -> BlindComparisonService {
        try BlindLiveComparison.makeSpeaker3DService(
            speaker3D: speaker, player: player, kind: .abx, trialCount: 12, initialAssignment: true,
            nextAssignment: { true }, clock: { clock.now })
    }

    func testSidesSwitchStrengthWithTheTrimAndRestoreOnClose() throws {
        let speaker = FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5))
        let player = BlindLiveComparisonTests.FakePlayer(current: content)
        let clock = Clock()
        let made = try service(speaker, player: player, clock: clock)
        XCTAssertEqual(made.match.trimmedSide, .a, "the cross path makes 3D sound on louder in the model")
        made.select(.b)
        XCTAssertEqual(speaker.settings.strength, 0, "B is strength 0")
        XCTAssertTrue(speaker.settings.enabled, "B keeps the stage, so the delay does not change")
        XCTAssertEqual(player.applied.last?.attenuation, 0)
        XCTAssertEqual(player.applied.last?.state, content)
        clock.now.addTimeInterval(1)
        made.refreshReadiness()
        made.select(.a)
        XCTAssertEqual(speaker.settings, on)
        XCTAssertEqual(try XCTUnwrap(player.applied.last?.attenuation), 10 * log10(2.0 / (2 * (1 + 0.8 * 0.8 * 0.25))), accuracy: 1e-6,
                       "strength 0.8: cross path 0.4, own path a delay")
        clock.now.addTimeInterval(1)
        made.refreshReadiness()
        made.select(.x)
        XCTAssertEqual(made.selection, .x, "X is published as X, never as its side")
        made.close()
        XCTAssertEqual(speaker.settings, on, "back to the stored settings")
        XCTAssertEqual(player.applied.last?.attenuation, 0)
        XCTAssertEqual(player.applied.last?.state, content)
    }

    func testRestoreFollowsAStoredChangeAndEndsTheTest() throws {
        let speaker = FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5))
        let player = BlindLiveComparisonTests.FakePlayer(current: content)
        let made = try service(speaker, player: player)
        made.select(.b)
        // The user edits the card meanwhile: the engine and the profile move to 50 %.
        var edited = on
        edited.strength = 0.5
        speaker.settings = edited
        speaker.storedSettings = edited
        made.refreshReadiness()
        XCTAssertEqual(made.phase, .ended("3D sound was changed elsewhere, so the comparison ended."))
        XCTAssertEqual(speaker.settings, edited, "the user's edit is kept, not overwritten by the test's start")
        XCTAssertEqual(player.applied.last?.attenuation, 0)
    }

    func testStoppedPlaybackAndRefusedCancellerEndTheTest() throws {
        let speaker = FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5))
        let player = BlindLiveComparisonTests.FakePlayer(current: content)
        let made = try service(speaker, player: player)
        made.select(.b)
        speaker.status = .refused(Speaker3DStatus.headphonesReason)
        made.refreshReadiness()
        XCTAssertEqual(made.phase, .ended(Speaker3DStatus.headphonesReason))
        XCTAssertEqual(speaker.settings, on)

        let second = FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5))
        let made2 = try service(second, player: player)
        made2.select(.b)
        player.unavailableReason = "Start playback with music to compare by ear."
        made2.refreshReadiness()
        XCTAssertEqual(made2.phase, .ended("Start playback with music to compare by ear."))
        XCTAssertEqual(second.settings, on)
        player.unavailableReason = nil
    }

    func testRefusedStarts() throws {
        let player = BlindLiveComparisonTests.FakePlayer(current: content)
        let off = FakeSpeaker3D(settings: Speaker3DSettings(), parameters: flatParameters(cross: 0.5))
        off.status = .off
        XCTAssertThrowsError(try service(off, player: player)) { XCTAssertEqual($0 as? Speaker3DComparisonError, .notRunning(Speaker3DStatus.off.text)) }
        let waiting = FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5))
        waiting.status = .waitingForPlayback
        XCTAssertThrowsError(try service(waiting, player: player)) {
            XCTAssertEqual($0 as? Speaker3DComparisonError, .notRunning(Speaker3DStatus.waitingForPlayback.text))
        }
        var zero = on
        zero.strength = 0
        XCTAssertThrowsError(try service(FakeSpeaker3D(settings: zero, parameters: flatParameters(cross: 0.5)), player: player)) {
            XCTAssertEqual($0 as? Speaker3DComparisonError, .noStrength)
        }
        XCTAssertThrowsError(try service(FakeSpeaker3D(settings: on, parameters: nil), player: player)) {
            XCTAssertEqual($0 as? Speaker3DComparisonError, .levelModel)
        }
        player.unavailableReason = "Start playback with music to compare by ear."
        XCTAssertThrowsError(try service(FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5)), player: player))
    }

    func testFailedSwitchEndsTheTestAndStillRestoresTheContent() throws {
        let speaker = FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5))
        let player = BlindLiveComparisonTests.FakePlayer(current: content)
        let made = try service(speaker, player: player)
        speaker.failApply = true
        made.select(.b)
        XCTAssertEqual(speaker.settings, on, "a refused strength leaves the canceller as it was")
        speaker.failApply = false
        made.close()
        XCTAssertEqual(player.applied.last?.attenuation, 0)
    }

    // MARK: Page model, request and card entry

    private func model(_ speaker: FakeSpeaker3D?) -> BlindLiveModel {
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        let player = BlindLiveComparisonTests.FakePlayer(current: content)
        return BlindLiveModel(
            profiles: profiles, history: BlindTestHistoryStore(url: root.appendingPathComponent("history.json")),
            player: player, speaker3D: speaker)
    }

    func testModelListsPrefillsStartsAndRefusesMixedSides() throws {
        let speaker = FakeSpeaker3D(settings: on, parameters: flatParameters(cross: 0.5))
        let page = model(speaker)
        XCTAssertTrue(page.candidates.contains { $0.kind == .speaker3DOn && $0.unavailableReason == nil })
        XCTAssertTrue(page.candidates.contains { $0.kind == .speaker3DOff })
        page.prefillFromRemote(target: .speaker3D)
        XCTAssertEqual(page.sideAID, ComparisonCandidates.speaker3DOnID)
        XCTAssertEqual(page.sideBID, ComparisonCandidates.speaker3DOffID)

        page.sideBID = "off"
        page.start()
        XCTAssertNil(page.service)
        XCTAssertEqual(page.error, Speaker3DComparisonError.mixedSides.localizedDescription)

        // Picker order does not matter: side A of the service is always 3D sound on.
        page.sideAID = ComparisonCandidates.speaker3DOffID
        page.sideBID = ComparisonCandidates.speaker3DOnID
        page.switchHold = 0
        page.start()
        let running = try XCTUnwrap(page.service, page.error ?? "no service")
        XCTAssertEqual(running.match.trimmedSide, .a)
        page.stop()
        XCTAssertEqual(speaker.settings, on)
    }

    func testSidesAreGreyedOrAbsentWhenNotRunningAndAbsentWithoutTheFlag() {
        let waiting = FakeSpeaker3D(settings: on, parameters: nil)
        waiting.status = .waitingForPlayback
        let page = model(waiting)
        XCTAssertEqual(page.candidates.first { $0.kind == .speaker3DOn }?.unavailableReason, "start playback first")
        page.prefillFromRemote(target: .speaker3D)
        page.start()
        XCTAssertNil(page.service)
        XCTAssertNotNil(page.error)

        let switchedOff = FakeSpeaker3D(settings: Speaker3DSettings(), parameters: nil)
        switchedOff.status = .off
        XCTAssertFalse(model(switchedOff).candidates.contains { $0.isSpeaker3DSide })
        // With `e35.speaker-3d` off the page passes no 3D sound comparer.
        let flagsOff = model(nil)
        XCTAssertFalse(flagsOff.candidates.contains { $0.isSpeaker3DSide })
        flagsOff.prefillFromRemote(target: .speaker3D)
        XCTAssertEqual(flagsOff.sideAID, "current")
    }

    private final class FakeEngine: Speaker3DEngine {
        var speaker3DSettings = Speaker3DSettings()
        var speaker3DStatus: Speaker3DStatus = .off
        func applySpeaker3D(_ settings: Speaker3DSettings) throws { speaker3DSettings = settings }
    }

    func testCardEntryAsksForTheSpeaker3DPairOnlyWhileRunning() {
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("p.json"))
        let engine = FakeEngine()
        let controller = Speaker3DController(engine: engine, profiles: profiles, roomGeometry: { nil })
        let request = BlindListeningRequest()
        XCTAssertFalse(controller.requestBlindComparison(request))
        XCTAssertFalse(request.pending)
        engine.speaker3DSettings = on
        engine.speaker3DStatus = .waitingForPlayback
        XCTAssertFalse(controller.canCompareBlind)
        engine.speaker3DStatus = .active(predictedSeparationDB: 20, latencyMilliseconds: 45, headroomDB: 6)
        XCTAssertTrue(controller.requestBlindComparison(request))
        XCTAssertTrue(request.pending)
        XCTAssertEqual(request.target, .speaker3D)
        request.take()
        engine.speaker3DSettings.strength = 0
        XCTAssertFalse(controller.canCompareBlind)
    }

    // MARK: Production wiring

    func testProductComparerReadsAndDrivesTheEngineAndTheStoredProfile() throws {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("wired.json"))
        let product = ProductSpeaker3DComparing(engine: engine, profiles: profiles)
        try engine.applySpeaker3D(on)
        XCTAssertEqual(product.settings, on)
        XCTAssertEqual(product.status, .waitingForPlayback)
        for rate in Self.rates {
            let parameters = try XCTUnwrap(product.stageParameters(sampleRate: rate), "\(rate)")
            XCTAssertEqual(parameters[2], Float(on.strength), accuracy: 1e-6, "\(rate)")
            XCTAssertNotNil(Speaker3DLevelModel.powerRatio(parameters: parameters, strength: on.strength, sampleRate: rate), "\(rate)")
        }
        var zero = on
        zero.strength = 0
        try product.apply(zero)
        XCTAssertEqual(engine.speaker3DSettings, zero, "a switch moves the engine")
        if profiles.selectedSystemProfile != nil {
            XCTAssertEqual(product.storedSettings, profiles.selectedSystemProfile?.state.systemArrangement?.speaker3D ?? Speaker3DSettings(),
                           "the stored side is the profile's, never written by the test")
        } else {
            XCTAssertNil(product.storedSettings)
        }
        // Not playing: the sides are listed greyed and a start is refused with the reason.
        try product.apply(on)
        let sides = ComparisonCandidates.speaker3DSides(current: content, speaker3D: product)
        XCTAssertEqual(sides.map(\.id), [ComparisonCandidates.speaker3DOnID, ComparisonCandidates.speaker3DOffID])
        XCTAssertEqual(sides.first?.unavailableReason, "start playback first")
    }
}
