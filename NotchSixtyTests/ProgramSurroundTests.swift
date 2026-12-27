import XCTest
@testable import NotchSixty

/// E35 S3 part 5 (G6, flag `e35.speaker-3d`): surround from two speakers. The refusal reasons, the stored choice, the
/// capture channel map, the renderer built from a design at every standard rate, and the Program source card's
/// controller edits with the flag on and off.
@MainActor
final class ProgramSurroundTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func reference(_ name: String = "Imported set") -> BinauralProfileReference {
        BinauralProfileReference(assetID: UUID(), displayName: name, originalSourceName: nil, sampleRate: 48_000, tapCount: 256)
    }

    private func fold(_ render: ProgramSurroundRender?, profile: BinauralProfileReference?) -> ProgramFoldDown {
        var f = ProgramFoldDown()
        f.programSourceDeviceUID = "rx"
        f.surround = render
        f.virtualSpeakerProfile = profile
        return f
    }

    /// A horizontal ring of measurements every 15 degrees: an onset whose ear and delay follow the azimuth.
    private func asset(rate: Double, taps: Int = 96) -> BinauralProfileAsset {
        let measurements = stride(from: -180.0, to: 180.0, by: 15.0).map { azimuth -> BinauralMeasurement in
            var left = [Float](repeating: 0, count: taps), right = left
            let side = Float(sin(azimuth * .pi / 180))
            left[8 + Int(max(0, -side) * 10)] = 0.5 + 0.4 * max(0, side)
            right[8 + Int(max(0, side) * 10)] = 0.5 + 0.4 * max(0, -side)
            left[40] = 0.05
            right[40] = 0.05
            return BinauralMeasurement(
                azimuthDegrees: azimuth, elevationDegrees: 0, distanceMeters: 1.5, leftIR: left, rightIR: right)
        }
        return BinauralProfileAsset(
            displayName: "Fixture", originalSourceName: "fixture", sampleRate: rate, tapCount: taps,
            declaredLatencyFrames: 0, kind: .hrtf, measurements: measurements)
    }

    // MARK: Decision

    func testRefusalReasonsNameWhyTheProgrammeIsFolded() {
        XCTAssertNil(ProgramSurroundDecision.refusal(
            foldDown: fold(nil, profile: nil), layout: .sevenOne, cancellerActive: false), "the fold refuses nothing")
        XCTAssertEqual(ProgramSurroundDecision.refusal(
            foldDown: fold(.virtualSpeakers, profile: reference()), layout: .sevenOne, cancellerActive: false),
            ProgramSurroundStatus.cancellerOffReason)
        XCTAssertEqual(ProgramSurroundDecision.refusal(
            foldDown: fold(.virtualSpeakers, profile: nil), layout: .sevenOne, cancellerActive: true),
            ProgramSurroundStatus.profileMissingReason)
        let generic = BinauralProfileReference(
            assetID: GenericHRTF.assetID, displayName: GenericHRTF.displayName, originalSourceName: nil, sampleRate: 48_000, tapCount: 256)
        XCTAssertEqual(ProgramSurroundDecision.refusal(
            foldDown: fold(.virtualSpeakers, profile: generic), layout: .fiveOne, cancellerActive: true),
            ProgramSurroundStatus.genericProfileReason, "never the generic head model")
        XCTAssertNil(ProgramSurroundDecision.refusal(
            foldDown: fold(.virtualSpeakers, profile: reference()), layout: .sevenOneFour, cancellerActive: true))
    }

    func testStatusTextNamesProfileDelayAndTrim() {
        XCTAssertTrue(ProgramSurroundStatus.folding("Because.").text.hasPrefix("Because."))
        let active = ProgramSurroundStatus.active(profileName: "KU100", latencyMilliseconds: 2.75, gainDB: -6.02).text
        XCTAssertTrue(active.contains("KU100") && active.contains("2.8 ms") && active.contains("-6.0 dB"), active)
        XCTAssertFalse(ProgramSurroundStatus.active(profileName: "A", latencyMilliseconds: 1, gainDB: 0).text.contains("trim"))
    }

    func testStoredChoiceIsAdditiveToOlderFoldDownFiles() throws {
        let old = try JSONDecoder().decode(ProgramFoldDown.self, from: JSONEncoder().encode(ProgramFoldDown()))
        XCTAssertNil(old.surround)
        XCTAssertNil(old.virtualSpeakerProfile)
        let chosen = fold(.virtualSpeakers, profile: reference("Mine"))
        XCTAssertEqual(try JSONDecoder().decode(ProgramFoldDown.self, from: JSONEncoder().encode(chosen)), chosen)
    }

    // MARK: Capture map and renderer

    func testSourceChannelsFollowTheStreamRolesAndNeverGuess() throws {
        let layout = OutputProgramLayout.sevenOne
        XCTAssertEqual(VirtualSpeakerSurroundDesign.sourceChannels(layout: layout, streamRoles: layout.roles),
                       (0..<UInt32(layout.roles.count)).map { $0 })
        let reversed = Array(layout.roles.reversed())
        let map = try XCTUnwrap(VirtualSpeakerSurroundDesign.sourceChannels(layout: layout, streamRoles: reversed))
        for (c, s) in map.enumerated() { XCTAssertEqual(reversed[Int(s)], layout.roles[c]) }
        XCTAssertNil(VirtualSpeakerSurroundDesign.sourceChannels(layout: layout, streamRoles: Array(layout.roles.dropLast())))
        var duplicated = layout.roles
        duplicated[1] = duplicated[0]
        XCTAssertNil(VirtualSpeakerSurroundDesign.sourceChannels(layout: layout, streamRoles: duplicated))
    }

    func testRendererFromADesignRendersEachSpeakerToBothEarsAtEveryStandardRate() throws {
        let layout = OutputProgramLayout.sevenOne
        for rate in Self.rates {
            XCTAssertNil(VirtualSpeakerSurroundDesign.make(
                asset: asset(rate: 48_000), layout: layout, sampleRate: rate == 48_000 ? 96_000 : rate,
                peakSafe: false, profileName: "x"), "an asset at another rate is refused (\(rate))")
            let design = try XCTUnwrap(VirtualSpeakerSurroundDesign.make(
                asset: asset(rate: rate), layout: layout, sampleRate: rate, peakSafe: true, profileName: "Fixture"))
            let map = try XCTUnwrap(VirtualSpeakerSurroundDesign.sourceChannels(layout: layout, streamRoles: layout.roles))
            let renderer = try XCTUnwrap(VirtualSpeakerSurroundRenderer(design: design, sourceChannels: map))
            XCTAssertEqual(
                renderer.latencyFrames, UInt32(N60_GRAPH_BINAURAL_PARTITION_FRAMES) + design.responses.declaredLatency)
            XCTAssertLessThanOrEqual(renderer.gain, 1)
            XCTAssertGreaterThan(renderer.gain, 0)

            // An impulse on the front-left speaker and one on the front-right reach the ears as mirror images, and
            // each reaches one ear clearly louder than the other.
            func render(_ role: OutputProgramRole) throws -> [Float] {
                let frames = 2_048, channels = layout.roles.count
                var input = [Float](repeating: 0, count: frames * channels)
                input[try XCTUnwrap(layout.roles.firstIndex(of: role))] = 1
                var out = [Float](repeating: 0, count: frames * 2)
                input.withUnsafeBufferPointer { buffer in
                    let base = buffer.baseAddress!
                    let pointers: [UnsafePointer<Float>?] = (0..<channels).map { base + $0 }
                    let strides = [UInt32](repeating: UInt32(channels), count: channels)
                    pointers.withUnsafeBufferPointer { p in
                        strides.withUnsafeBufferPointer { s in
                            out.withUnsafeMutableBufferPointer { o in
                                n60_xtc_surround_process(
                                    renderer.pointer, p.baseAddress, s.baseAddress, UInt32(frames), o.baseAddress)
                            }
                        }
                    }
                }
                return out
            }
            let out = try render(.frontLeft)
            let mirror = try render(.frontRight)
            let left = stride(from: 0, to: out.count, by: 2).map { abs(out[$0]) }
            let right = stride(from: 1, to: out.count, by: 2).map { abs(out[$0]) }
            let (l, r) = (left.max() ?? 0, right.max() ?? 0)
            XCTAssertGreaterThan(max(l, r), min(l, r) * 1.2, "one ear louder (\(rate))")
            for k in stride(from: 0, to: out.count, by: 2) {
                XCTAssertEqual(out[k], mirror[k + 1], accuracy: 1e-5)
                XCTAssertEqual(out[k + 1], mirror[k], accuracy: 1e-5)
            }
            XCTAssertTrue(out.allSatisfy(\.isFinite))
            XCTAssertLessThanOrEqual(out.map(abs).max() ?? 0, 1.0001, "peak-safe never exceeds full scale (\(rate))")
            XCTAssertEqual(left.prefix(Int(renderer.latencyFrames)).max() ?? 0, 0, "nothing before the render delay (\(rate))")
        }
    }

    // MARK: Controller

    private final class FakeEngine: ProgramFoldDownEngine {
        var applied: [ProgramFoldDownPlan?] = []
        var status: ProgramSurroundStatus = .fold
        var profiles: [BinauralProfileReference] = []
        var programSourceCandidates: [AudioOutputDevice] { [] }
        var programSourceSelectedOutput: AudioOutputDevice? { nil }
        func applyProgramFoldDown(_ plan: ProgramFoldDownPlan?) throws { applied.append(plan) }
        var programSurroundStatus: ProgramSurroundStatus { status }
        func loadProgramSurroundProfiles() -> [BinauralProfileReference] { profiles }
    }

    private func flags(on: Bool) throws -> FeatureFlags {
        let suite = testSuiteName("E35S3p5-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return FeatureFlags(
            known: FeatureFlag.all, defaults: defaults, policy: .launchArgumentOnly,
            arguments: ["-NotchSixtyFeatures", on ? "e35.speaker-3d" : "-e35.speaker-3d"])
    }

    private func make(flagOn: Bool) throws -> (ProgramSourceController, FakeEngine, ProductProfileController) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        var arrangement = SystemSetupArrangementPlanner.arrangement(
            deviceUID: "dac", detectedChannelCount: 8, channelsInUse: 2,
            choices: .init(layout: .sevenOne, bass: .downstreamReceiver, subwooferCount: 1))
        var f = ProgramFoldDown()
        f.programSourceDeviceUID = "rx"
        arrangement.foldDown = f
        try profiles.replaceSelectedSystemArrangement(arrangement)
        let engine = FakeEngine()
        return (ProgramSourceController(engine: engine, profiles: profiles, flags: try flags(on: flagOn)), engine, profiles)
    }

    func testFlagOffOffersNothingAndStoresNothing() throws {
        let (c, engine, profiles) = try make(flagOn: false)
        engine.profiles = [reference()]
        XCTAssertFalse(c.surroundOffered)
        c.refreshSurroundProfiles()
        XCTAssertTrue(c.surroundProfiles.isEmpty)
        c.setSurround(.virtualSpeakers)
        c.setSurroundProfile(reference())
        XCTAssertNil(profiles.selectedSystemProfile?.state.systemArrangement?.foldDown?.surround)
        XCTAssertTrue(engine.applied.isEmpty)
    }

    func testFlagOnStoresTheChoiceAndProfileAndAppliesAPlan() throws {
        let (c, engine, profiles) = try make(flagOn: true)
        let mine = reference("Mine")
        engine.profiles = [mine]
        c.refreshSurroundProfiles()
        XCTAssertEqual(c.surroundProfiles, [mine])
        XCTAssertTrue(c.isVisible)
        XCTAssertTrue(c.foldApplies)
        c.setSurround(.virtualSpeakers)
        XCTAssertNil(c.lastError)
        XCTAssertEqual(c.surround, .virtualSpeakers)
        XCTAssertEqual(c.surroundStatusText, ProgramSurroundStatus.folding(ProgramSurroundStatus.profileMissingReason).text)
        c.setSurroundProfile(mine)
        let stored = try XCTUnwrap(profiles.selectedSystemProfile?.state.systemArrangement?.foldDown)
        XCTAssertEqual(stored.surround, .virtualSpeakers)
        XCTAssertEqual(stored.virtualSpeakerProfile, mine)
        XCTAssertEqual(engine.applied.last??.foldDown.virtualSpeakerProfile, mine)
        XCTAssertTrue(c.surroundStatusText.contains("next playback"))
        engine.status = .active(profileName: "Mine", latencyMilliseconds: 3, gainDB: 0)
        XCTAssertEqual(c.surroundStatusText, engine.status.text)

        let generic = BinauralProfileReference(
            assetID: GenericHRTF.assetID, displayName: GenericHRTF.displayName, originalSourceName: nil, sampleRate: 48_000, tapCount: 256)
        c.setSurroundProfile(generic)
        XCTAssertEqual(c.lastError, ProgramSurroundStatus.genericProfileReason)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.systemArrangement?.foldDown?.virtualSpeakerProfile, mine)

        c.setSurround(.fold)
        XCTAssertNil(profiles.selectedSystemProfile?.state.systemArrangement?.foldDown?.surround, "fold stores nil")
    }
}
