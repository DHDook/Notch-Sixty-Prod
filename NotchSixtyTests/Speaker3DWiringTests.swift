import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E35 S3: "3D sound from two speakers" from the Speakers page to the graph. Stored settings (additive, clamped), the room
/// geometry conversion, the engine's design cache and refusal reasons, the CROSSTALK stage in the stereo start graph and in
/// the N-channel program at the eight standard rates, profile load and launch, the controller's revert, and screen fit.
@MainActor
final class Speaker3DWiringTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("speaker3d-\(UUID().uuidString)")
    }

    override func tearDown() {
        flags.resetOverrides()
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private let on = Speaker3DSettings(enabled: true, strength: 0.8, halfAngleDegrees: 30, distanceMeters: 2)

    private func stereoArrangement(_ speaker3D: Speaker3DSettings? = nil) -> SystemArrangement {
        let uid = "speaker3d-dac"
        return SystemArrangement(
            outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
            layout: .stereo, bass: .fullRange, subwooferCount: 0,
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 1)))],
            speaker3D: speaker3D)
    }

    // MARK: Settings

    func testSettingsRoundTripClampAndOlderFilesDecodeWithout() throws {
        let arrangement = stereoArrangement(on)
        let decoded = try JSONDecoder().decode(SystemArrangement.self, from: JSONEncoder().encode(arrangement))
        XCTAssertEqual(decoded.speaker3D, on)

        var plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stereoArrangement())) as! [String: Any]
        XCTAssertNil(plain["speaker3D"], "off is not written")
        XCTAssertNil(try JSONDecoder().decode(SystemArrangement.self, from: JSONSerialization.data(withJSONObject: plain)).speaker3D)

        plain["speaker3D"] = ["enabled": true, "strength": 4.0, "halfAngleDegrees": 89.0, "distanceMeters": 0.01]
        let clamped = try XCTUnwrap(
            try JSONDecoder().decode(SystemArrangement.self, from: JSONSerialization.data(withJSONObject: plain)).speaker3D)
        XCTAssertEqual(clamped, Speaker3DSettings(enabled: true, strength: 1, halfAngleDegrees: 60, distanceMeters: 0.3))

        XCTAssertNil(on.issue)
        XCTAssertEqual(Speaker3DSettings(enabled: true, strength: 2).issue, .strength(2))
        XCTAssertEqual(Speaker3DSettings(enabled: true, halfAngleDegrees: 70).issue, .angle(70))
        XCTAssertEqual(Speaker3DSettings(enabled: true, distanceMeters: .nan).issue?.errorDescription?.contains("distance"), true)
    }

    func testRoomGeometryGivesHalfAngleAndDistance() throws {
        func geometry(half: Double, distance: Double, skew: Double = 0) -> RoomGeometryModel {
            var model = RoomGeometryModel.template(projectID: UUID())
            let seat = RoomGeometryPoint3D(x: 2, y: 3.5, z: 1.1)
            model.listener = seat
            let a = (half + skew) * .pi / 180, b = (half - skew) * .pi / 180
            model.leftSpeaker = RoomGeometryPoint3D(x: seat.x - distance * sin(a), y: seat.y - distance * cos(a), z: 1.1)
            model.rightSpeaker = RoomGeometryPoint3D(x: seat.x + distance * sin(b), y: seat.y - distance * cos(b), z: 1.1)
            return model
        }
        for (half, distance) in [(30.0, 2.0), (10.0, 0.8), (45.0, 3.5)] {
            let found = try XCTUnwrap(Speaker3DSettings.positions(from: geometry(half: half, distance: distance)))
            XCTAssertEqual(found.halfAngleDegrees, half, accuracy: 0.051)
            XCTAssertEqual(found.distanceMeters, distance, accuracy: 0.0051)
        }
        // An off-centre seat gives the mean half angle.
        XCTAssertEqual(try XCTUnwrap(Speaker3DSettings.positions(from: geometry(half: 30, distance: 2, skew: 4))).halfAngleDegrees,
                       30, accuracy: 0.6)
        // Both speakers on one side, a speaker behind the seat, or an angle out of range give nothing.
        var stacked = geometry(half: 30, distance: 2)
        stacked.leftSpeaker = stacked.rightSpeaker
        XCTAssertNil(Speaker3DSettings.positions(from: stacked), "both speakers in one place")
        var seatOnPair = geometry(half: 30, distance: 2)
        seatOnPair.listener = RoomGeometryPoint3D(
            x: (seatOnPair.leftSpeaker.x + seatOnPair.rightSpeaker.x) / 2, y: seatOnPair.leftSpeaker.y, z: 1.1)
        XCTAssertNil(Speaker3DSettings.positions(from: seatOnPair), "seat on the speaker line")
        XCTAssertNil(Speaker3DSettings.positions(from: geometry(half: 75, distance: 2)))
        XCTAssertNil(Speaker3DSettings.positions(from: geometry(half: 30, distance: 9)))
    }

    // MARK: Engine

    func testRuntimeDesignsOncePerRateAndNamesEveryRefusal() throws {
        let runtime = Speaker3DRuntime()
        for rate in Self.rates {
            let staged = runtime.stage(on, sampleRate: rate, placement: .stereo(headphones: false))
            let parameters = try XCTUnwrap(staged.parameters, "\(rate)")
            let taps = Int(parameters[0])
            XCTAssertEqual(parameters.count, 4 + 4 * taps, "\(rate)")
            XCTAssertEqual(parameters[2], 0.8, "live strength at \(rate)")
            guard case .active(let separation, let latency, let headroom) = staged.status else {
                return XCTFail("\(rate): \(staged.status)")
            }
            XCTAssertEqual(latency, Double(256 + taps / 2) / rate * 1_000, accuracy: 1e-9, "\(rate)")
            XCTAssertGreaterThan(separation, 10, "\(rate)")
            XCTAssertEqual(Double(parameters[3]), headroom, accuracy: 1e-4, "\(rate)")
        }
        XCTAssertEqual(runtime.designCount, Self.rates.count)
        // A strength edit at a cached rate redesigns nothing and changes only parameter 2.
        var softer = on
        softer.strength = 0.25
        let before = try XCTUnwrap(runtime.stage(on, sampleRate: 384_000, placement: .stereo(headphones: false)).parameters)
        let after = try XCTUnwrap(runtime.stage(softer, sampleRate: 384_000, placement: .stereo(headphones: false)).parameters)
        XCTAssertEqual(runtime.designCount, Self.rates.count)
        XCTAssertEqual(after[2], 0.25)
        XCTAssertEqual(Array(after[3...]), Array(before[3...]))

        func reason(_ placement: Speaker3DPlacement) -> Speaker3DStatus { runtime.stage(on, sampleRate: 48_000, placement: placement).status }
        XCTAssertEqual(reason(.stereo(headphones: true)), .refused(Speaker3DStatus.headphonesReason))
        XCTAssertEqual(reason(.virtualSpeakers), .refused(Speaker3DStatus.virtualSpeakersReason))
        XCTAssertEqual(reason(.layout(mainSpeakers: 5, frontPair: true)), .refused(Speaker3DStatus.layoutReason(mainSpeakers: 5)))
        XCTAssertEqual(reason(.layout(mainSpeakers: 2, frontPair: false)), .refused(Speaker3DStatus.noFrontPairReason))
        if case .active = reason(.layout(mainSpeakers: 2, frontPair: true)) {} else { XCTFail("two-speaker layout runs it") }
        XCTAssertEqual(runtime.stage(Speaker3DSettings(), sampleRate: 48_000, placement: .stereo(headphones: false)).status, .off)
        // A rate the design refuses is named, never a silent fallback.
        if case .refused(let text) = runtime.stage(on, sampleRate: 8_000, placement: .stereo(headphones: false)).status {
            XCTAssertFalse(text.isEmpty)
        } else { XCTFail("8 kHz is refused") }
    }

    func testStereoStartGraphCarriesTheCrosstalkStageAtEveryRate() throws {
        let engine = AudioIOEngine()
        try engine.applySpeaker3D(on)
        XCTAssertEqual(engine.speaker3DSettings, on)
        XCTAssertEqual(engine.speaker3DStatus, .waitingForPlayback, "nothing playing")
        for rate in Self.rates {
            // What `buildStereoTransport` hands the session and the session adds after the stereo translation.
            let parameters = try XCTUnwrap(engine.speaker3DStereoParameters(sampleRate: rate), "\(rate)")
            var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
            var configuration = try UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: rate).get()
            configuration.stereoStages.crosstalk = parameters
            let spec = try configuration.makeSpec()
            let stage = try XCTUnwrap(spec.stages.first { $0.kind == N60_STAGE_CROSSTALK.rawValue }, "\(rate)")
            XCTAssertEqual(stage.laneA, 0)
            XCTAssertEqual(stage.laneB, 1)
            XCTAssertEqual(stage.params, parameters)
            let host = try UnifiedGraphHost(spec: spec)
            host.release()
        }
        try engine.applySpeaker3D(Speaker3DSettings())
        XCTAssertNil(engine.speaker3DStereoParameters(sampleRate: 48_000))
        XCTAssertEqual(engine.speaker3DStatus, .off)
        // Out of range throws and keeps the stored settings.
        XCTAssertThrowsError(try engine.applySpeaker3D(Speaker3DSettings(enabled: true, distanceMeters: 40)))
        XCTAssertEqual(engine.speaker3DSettings, Speaker3DSettings())
    }

    func testProgramDSPAddsItOnTwoSpeakerLayoutsOnly() throws {
        let engine = AudioIOEngine()
        var inputs = engine.currentLiveGraphInputs
        inputs.speaker3D = on
        let stereo = try XCTUnwrap(UnifiedGraphLayoutShape(roles: [.frontLeft, .frontRight]))
        let fiveOne = try XCTUnwrap(UnifiedGraphLayoutShape(
            roles: [.frontLeft, .frontRight, .frontCenter, .lowFrequencyEffects, .sideLeft, .sideRight]))
        for rate in Self.rates {
            let program = try XCTUnwrap(engine.makeUnifiedProgramDSP(
                sampleRate: rate, shape: stereo, virtualSpeakers: false, subwooferCount: 1, inputs: inputs))
            let parameters = try XCTUnwrap(program.stages.crosstalk, "\(rate)")
            XCTAssertEqual(parameters, engine.speaker3DRuntime.stage(on, sampleRate: rate, placement: .stereo(headphones: false)).parameters)
            let wide = try XCTUnwrap(engine.makeUnifiedProgramDSP(
                sampleRate: rate, shape: fiveOne, virtualSpeakers: false, inputs: inputs))
            XCTAssertNil(wide.stages.crosstalk, "five speakers: off at \(rate)")
        }
        // Virtual Speakers never gets it (and so never refuses the binaural graph for it).
        let binaural = try XCTUnwrap(engine.makeUnifiedProgramDSP(
            sampleRate: 48_000, shape: stereo, virtualSpeakers: true, inputs: inputs))
        XCTAssertNil(binaural.stages.crosstalk)
        // Off in the inputs: no stage.
        inputs.speaker3D = Speaker3DSettings()
        XCTAssertNil(try XCTUnwrap(engine.makeUnifiedProgramDSP(
            sampleRate: 48_000, shape: stereo, virtualSpeakers: false, inputs: inputs)).stages.crosstalk)
        // The engine's live inputs carry the applied settings.
        try engine.applySpeaker3D(on)
        XCTAssertEqual(engine.currentLiveGraphInputs.speaker3D, on)
    }

    // MARK: Profiles

    func testProfileLoadAndLaunchApplyTheStoredSettingsOnlyWithTheFlag() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        var arrangement = stereoArrangement(on)
        arrangement.outputs = SystemOutputs(deviceUID: OfflineSetupRig.outputUID, detectedChannelCount: 6, channelsInUse: 2)
        arrangement.speakers = [
            ArrangedSpeaker(role: .frontLeft, feed: .direct(PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: 0))),
            ArrangedSpeaker(role: .frontRight, feed: .direct(PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: 1))),
        ]
        try rig.profiles.replaceSelectedSystemArrangement(arrangement)

        flags.setEnabled(false, for: .speaker3D)
        try rig.profiles.applySelectedLayersNow()
        XCTAssertEqual(rig.engine.speaker3DSettings, Speaker3DSettings(), "flag off: stays off whatever the file says")

        flags.setEnabled(true, for: .speaker3D)
        try rig.profiles.applySelectedLayersNow()
        XCTAssertEqual(rig.engine.speaker3DSettings, on)
        try rig.engine.applySpeaker3D(Speaker3DSettings())
        let relaunched = ProductProfileController(engine: rig.engine, storageURL: rig.root.appendingPathComponent("profiles.json"))
        relaunched.restoreSelectedLayers()
        XCTAssertEqual(rig.engine.speaker3DSettings, on, "launch restore applies it too")

        // A profile without it turns it off.
        try rig.profiles.replaceSelectedSystemArrangement(nil)
        try rig.profiles.applySelectedLayersNow()
        XCTAssertEqual(rig.engine.speaker3DSettings, Speaker3DSettings())
    }

    // MARK: Controller

    private final class FakeEngine: Speaker3DEngine {
        var speaker3DSettings = Speaker3DSettings()
        var speaker3DStatus: Speaker3DStatus = .off
        var failure: Error?
        var applied: [Speaker3DSettings] = []
        func applySpeaker3D(_ settings: Speaker3DSettings) throws {
            if let failure, settings.enabled { throw failure }
            applied.append(settings)
            speaker3DSettings = settings
        }
    }

    private func controller(
        _ arrangement: SystemArrangement?, geometry: RoomGeometryModel? = nil
    ) throws -> (Speaker3DController, FakeEngine, ProductProfileController) {
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        try profiles.replaceSelectedSystemArrangement(arrangement)
        let engine = FakeEngine()
        return (Speaker3DController(engine: engine, profiles: profiles, roomGeometry: { geometry }), engine, profiles)
    }

    func testControllerStoresAppliesAndRevertsTogether() throws {
        let (c, engine, profiles) = try controller(stereoArrangement())
        XCTAssertTrue(c.canEdit)
        c.setEnabled(true)
        c.setStrength(0.5)
        c.setHalfAngle(200)
        c.setDistance(3)
        let expected = Speaker3DSettings(enabled: true, strength: 0.5, halfAngleDegrees: 60, distanceMeters: 3)
        XCTAssertEqual(engine.speaker3DSettings, expected)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.systemArrangement?.speaker3D, expected)
        XCTAssertNil(c.lastError)

        engine.failure = LiveNChannelTransportError.configurationChangeRequiresRestart
        c.setDistance(1)
        XCTAssertNotNil(c.lastError)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.systemArrangement?.speaker3D, expected, "stored state goes back")
        XCTAssertEqual(engine.speaker3DSettings, expected)

        let (none, noneEngine, _) = try controller(nil)
        XCTAssertFalse(none.canEdit)
        none.setEnabled(true)
        XCTAssertEqual(none.lastError, Speaker3DError.noSpeakerSetup.errorDescription)
        XCTAssertTrue(noneEngine.applied.isEmpty)
    }

    func testUseRoomPositionsTakesTheGeometry() throws {
        var model = RoomGeometryModel.template(projectID: UUID())
        let seat = model.listener
        model.leftSpeaker = RoomGeometryPoint3D(x: seat.x - 1.25 * sin(.pi / 9), y: seat.y - 1.25 * cos(.pi / 9), z: seat.z)
        model.rightSpeaker = RoomGeometryPoint3D(x: seat.x + 1.25 * sin(.pi / 9), y: seat.y - 1.25 * cos(.pi / 9), z: seat.z)
        let (c, engine, _) = try controller(stereoArrangement(on), geometry: model)
        c.useRoomPositions()
        XCTAssertEqual(engine.speaker3DSettings.halfAngleDegrees, 20, accuracy: 0.051)
        XCTAssertEqual(engine.speaker3DSettings.distanceMeters, 1.25, accuracy: 0.0051)
        XCTAssertTrue(c.positionsNote?.contains("20.0°") == true, c.positionsNote ?? "")

        let (missing, missingEngine, _) = try controller(stereoArrangement(on))
        missing.useRoomPositions()
        XCTAssertEqual(missing.positionsNote, Speaker3DController.noRoomPositionsNote)
        XCTAssertTrue(missingEngine.applied.isEmpty)
    }

    // MARK: Page

    private func makePage(size: CGSize) throws -> (AudioIOEngine, ProductProfileController, HostedPage) {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        try profiles.replaceSelectedSystemArrangement(stereoArrangement())
        return (engine, profiles, HostedPage(ProductionSpeaker3DView(engine: engine, profiles: profiles), size: size))
    }

    /// G8: the card lives on its own Playback page, with a sidebar row only while `e35.speaker-3d` is on, and the Speakers
    /// page no longer carries it.
    func testOwnPlaybackPageHasASidebarRowOnlyWithTheFlagAndSpeakersPageDropsTheCard() throws {
        let rows = { (flag: Bool) in ProductionSection.sidebarGroups(speaker3D: flag).first { $0.title == "Playback" }?.sections ?? [] }
        XCTAssertFalse(rows(false).contains(.speaker3D))
        XCTAssertEqual(rows(true), ProductionSection.playback + [.speaker3D])
        XCTAssertEqual(ProductionSection.sidebarGroups(signalPath: true, speaker3D: true).first?.sections.suffix(2), [.speaker3D, .signalPath])
        for flag in [false, true] {
            flags.setEnabled(flag, for: .speaker3D)
            let engine = AudioIOEngine()
            let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("p-\(flag).json"))
            try profiles.replaceSelectedSystemArrangement(stereoArrangement())
            let page = HostedPage(ProductionSpeakersView(engine: engine, profiles: profiles), size: CGSize(width: 1_280, height: 2_400))
            flags.setEnabled(!flag, for: .speaker3D)
            let other = HostedPage(ProductionSpeakersView(engine: engine, profiles: profiles), size: CGSize(width: 1_280, height: 2_400))
            XCTAssertEqual(page.controls(of: .toggle).count, other.controls(of: .toggle).count, "the flag no longer changes the Speakers page")
        }
    }

    func testPageSwitchReachesTheEngineAndTheProfile() throws {
        let (engine, profiles, page) = try makePage(size: CGSize(width: 1_280, height: 1_200))
        var found = false
        for index in page.controls(of: .toggle).indices {
            guard page.flip(page.controls(of: .toggle)[index]) else { continue }
            if engine.speaker3DSettings.enabled { found = true; break }
            page.flip(page.controls(of: .toggle)[index])
        }
        XCTAssertTrue(found, "the page's switch turns 3D sound on: \(page.outline)")
        XCTAssertEqual(profiles.selectedSystemProfile?.state.systemArrangement?.speaker3D?.enabled, true)
        XCTAssertNotNil(engine.speaker3DStereoParameters(sampleRate: 96_000), "the next stereo session builds with it")
    }

    func testPageFitsAtBothReferenceSizes() throws {
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let (_, _, page) = try makePage(size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "laid-out width at \(size.width)")
            XCTAssertFalse(page.controls.isEmpty)
            for control in page.controls where [.popup, .segmented, .toggle, .slider, .textField, .button].contains(control.kind) {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) starts left of the page at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) ends past the page at \(size.width)")
            }
        }
    }
}
