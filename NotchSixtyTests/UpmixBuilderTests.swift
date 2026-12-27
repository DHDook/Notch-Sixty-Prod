import XCTest
@testable import NotchSixty

/// E14 S2: the Swift add-stage rule for the UPMIX stage (`UnifiedGraphUpmix.plan`), its place in the program DSP
/// spec, a render through the real graph, the profile fields and the `e14.upmixer` flag.
final class UpmixBuilderTests: XCTestCase {
    // As in UnifiedGraphProgramDSPTests (G60): compare policy-free builds.
    @MainActor override func setUp() async throws {
        try await super.setUp()
        let off = FeatureFlags(
            defaults: try XCTUnwrap(UserDefaults(suiteName: testSuiteName("UPMIX-\(UUID().uuidString)"))), policy: .launchArgumentOnly,
            arguments: ["App", "-NotchSixtyFeatures", "-e9.output-protection"], environment: [:])
        UnifiedGraphOutputProtection.refresh(off)
    }

    @MainActor override func tearDown() async throws {
        UnifiedGraphOutputProtection.refresh()
        try await super.tearDown()
    }

    private func shape(_ layout: OutputProgramLayout) throws -> UnifiedGraphLayoutShape {
        try XCTUnwrap(UnifiedGraphLayoutShape(roles: layout.roles))
    }

    private func playback(enabled: Bool = true, strength: Double = 0.75) -> PlaybackControlConfiguration {
        var p = PlaybackControlConfiguration()
        p.upmixEnabled = enabled
        p.upmixStrength = strength
        return p
    }

    private func plan(_ layout: OutputProgramLayout, flag: Bool = true, playback p: PlaybackControlConfiguration? = nil,
                      virtualSpeakers: Bool = false, measuring: Bool = false) throws -> UnifiedGraphUpmix? {
        UnifiedGraphUpmix.plan(flagEnabled: flag, playback: p ?? playback(), shape: try shape(layout),
                               virtualSpeakers: virtualSpeakers, measuring: measuring)
    }

    private func config(rate: Double, layout: OutputProgramLayout, dsp: UnifiedGraphProgramDSP?) -> UnifiedGraphConfiguration {
        var configuration = UnifiedGraphTranslator.multichannelConfiguration(
            sampleRate: rate, programChannels: layout.roles.count, subwoofers: [])
        configuration.orderPolicy = .canonical
        configuration.programDSP = dsp
        return configuration
    }

    private func neutralStereo(_ rate: Double) -> UnifiedGraphConfiguration {
        UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
    }

    private func program(_ layout: OutputProgramLayout, rate: Double, upmix: UnifiedGraphUpmix?) throws -> UnifiedGraphProgramDSP {
        var dsp = UnifiedGraphProgramDSP(stereo: neutralStereo(rate), shape: try shape(layout), eqMode: .linked)
        dsp.upmix = upmix
        return dsp
    }

    // MARK: The add-stage rule

    func testPlanNeedsEveryCondition() throws {
        XCTAssertNotNil(try plan(.fiveOne))
        XCTAssertNil(try plan(.fiveOne, flag: false), "flag off")
        XCTAssertNil(try plan(.fiveOne, playback: playback(enabled: false)), "setting off")
        XCTAssertNil(try plan(.fiveOne, virtualSpeakers: true), "Virtual Speakers renders binaurally")
        XCTAssertNil(try plan(.fiveOne, measuring: true), "a measurement or calibration signal owns the graph")
        XCTAssertNil(try plan(.stereo), "no lane beyond the front pair")
        XCTAssertNil(try plan(.fiveOne, playback: playback(strength: 1.5)), "strength above range")
        XCTAssertNil(try plan(.fiveOne, playback: playback(strength: -0.1)), "strength below range")
        XCTAssertNil(try plan(.fiveOne, playback: playback(strength: .nan)), "strength not finite")
        XCTAssertNotNil(try plan(.threeOne), "3.1 has a centre")
        // 2.1: the front pair plus the LFE only has nothing to spread into.
        let five = try shape(.fiveOne)
        var twoOne = five
        let keep = [try XCTUnwrap(five.frontLeft), try XCTUnwrap(five.frontRight), try XCTUnwrap(five.lfeLane)]
        twoOne.roleCodes = keep.map { five.roleCodes[$0] }
        twoOne.laneCount = 3
        twoOne.frontLeft = 0
        twoOne.frontRight = 1
        twoOne.lfeLane = 2
        twoOne.centerLane = nil
        XCTAssertFalse(UnifiedGraphUpmix.isWide(twoOne))
        XCTAssertTrue(UnifiedGraphUpmix.isWide(five))
    }

    func testPlanParametersAndMask() throws {
        for layout in [OutputProgramLayout.fiveOne, .sevenOneFour, .nineOneSix] {
            let s = try shape(layout)
            let upmix = try XCTUnwrap(try plan(layout))
            XCTAssertEqual(upmix.strength, 0.75)
            XCTAssertEqual(upmix.roleCodes, s.roleCodes)
            XCTAssertEqual(upmix.params, [0.75, 14] + s.roleCodes.map { Float($0) })
            XCTAssertTrue(upmix.params.dropFirst(2).contains(Float(N60_ROLE_FRONT_LEFT.rawValue)), "role values, not bit patterns")
            XCTAssertEqual(upmix.laneMask.nonzeroBitCount, s.laneCount)
            XCTAssertEqual(upmix.laneMask, (UInt64(1) << UInt64(s.laneCount)) - 1)
        }
    }

    // MARK: The spec

    func testSpecAddsOneUpmixStageAfterTheInputMeterAndBeforeTheGain() throws {
        let rate = 48_000.0
        for layout in [OutputProgramLayout.fiveOne, .sevenOneFour] {
            let upmix = try XCTUnwrap(try plan(layout))
            let without = try config(rate: rate, layout: layout, dsp: try program(layout, rate: rate, upmix: nil)).makeSpec()
            let with = try config(rate: rate, layout: layout, dsp: try program(layout, rate: rate, upmix: upmix)).makeSpec()
            XCTAssertEqual(with.stages.count, without.stages.count + 1)
            XCTAssertEqual(with.stages.filter { $0.kind == N60_STAGE_UPMIX.rawValue }.count, 1)
            let index = try XCTUnwrap(with.stages.firstIndex { $0.kind == N60_STAGE_UPMIX.rawValue })
            let stage = with.stages[index]
            XCTAssertEqual(stage.stageId, UnifiedGraphUpmix.stageId)
            XCTAssertEqual(stage.laneMask, upmix.laneMask)
            XCTAssertEqual(stage.params, upmix.params)
            var rest = with.stages
            rest.remove(at: index)
            XCTAssertEqual(rest, without.stages, "every other stage unchanged")
            for (i, s) in with.stages.enumerated() where s.kind == N60_STAGE_METER_IN.rawValue {
                XCTAssertLessThan(i, index, "the input meter reads the source before the upmix")
            }
            for (i, s) in with.stages.enumerated() where s.kind == N60_STAGE_GAIN.rawValue {
                XCTAssertGreaterThan(i, index, "gain stages run after the upmix")
            }
            XCTAssertNoThrow(try UnifiedGraphHost(spec: with), "the core accepts the spec")
        }
    }

    func testProgramWithUpmixIsNotNeutral() throws {
        let upmix = try XCTUnwrap(try plan(.fiveOne))
        XCTAssertTrue(try program(.fiveOne, rate: 48_000, upmix: nil).isNeutral)
        XCTAssertFalse(try program(.fiveOne, rate: 48_000, upmix: upmix).isNeutral)
    }

    func testVirtualSpeakersProgramRejectsAnUpmix() throws {
        let rate = 48_000.0
        var spec = try config(rate: rate, layout: .fiveOne, dsp: nil).makeSpec()
        var dsp = UnifiedGraphProgramDSP(stereo: neutralStereo(rate), shape: try shape(.fiveOne), eqMode: .linked,
                                         virtualSpeakers: true)
        dsp.upmix = UnifiedGraphUpmix(strength: 0.5, roleCodes: try shape(.fiveOne).roleCodes)
        XCTAssertThrowsError(try dsp.apply(to: &spec))
    }

    // MARK: Render

    /// A correlated (centred) tone on the front pair reaches the centre lane; with the upmix off it does not.
    func testCentredToneReachesTheCentreThroughTheGraph() throws {
        let rate = 48_000.0
        let block = 512
        let s = try shape(.fiveOne)
        let centre = try XCTUnwrap(s.centerLane)
        let left = try XCTUnwrap(s.frontLeft)
        let right = try XCTUnwrap(s.frontRight)
        func render(_ upmix: UnifiedGraphUpmix?) throws -> [[Float]] {
            let spec = try config(rate: rate, layout: .fiveOne, dsp: try program(.fiveOne, rate: rate, upmix: upmix)).makeSpec()
            let host = try UnifiedGraphHost(spec: spec)
            var out = [[Float]](repeating: [], count: s.laneCount)
            var position = 0
            while position < Int(rate) / block * block {
                var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: s.laneCount)
                let tone = (0..<block).map { 0.2 * Float(sin(2.0 * .pi * 1_000.0 * Double(position + $0) / rate)) }
                input[left] = tone
                input[right] = tone
                let result = try host.processOffline(input: input, frames: block)
                for lane in 0..<s.laneCount { out[lane] += result[lane] }
                position += block
            }
            return out
        }
        func rms(_ x: [Float]) -> Double {
            let tail = x.suffix(x.count / 3)
            return sqrt(tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(tail.count))
        }
        let off = try render(nil)
        let on = try render(UnifiedGraphUpmix(strength: 1, roleCodes: s.roleCodes))
        XCTAssertLessThan(rms(off[centre]), 1e-6)
        XCTAssertGreaterThan(rms(on[centre]), 0.1, "the centred tone is steered to the centre")
        XCTAssertLessThan(rms(on[left]), rms(off[left]) * 0.5, "and taken out of the front pair")
        for lane in 0..<s.laneCount { XCTAssertTrue(on[lane].allSatisfy(\.isFinite)) }
    }

    // MARK: Profile

    func testProfileWithoutUpmixKeysDecodesOffAndRoundTrips() throws {
        let encoded = try JSONEncoder().encode(PlaybackSystemControlState())
        var legacy = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(legacy["upmixEnabled"])
        legacy.removeValue(forKey: "upmixEnabled")
        legacy.removeValue(forKey: "upmixStrength")
        let decoded = try JSONDecoder().decode(PlaybackSystemControlState.self,
                                               from: try JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(decoded.upmixEnabled)
        XCTAssertEqual(decoded.upmixStrength, PlaybackControlConfiguration.defaultUpmixStrength)
        XCTAssertEqual(decoded, PlaybackSystemControlState())

        let state = PlaybackSystemControlState(playback(enabled: true, strength: 0.3))
        let back = try JSONDecoder().decode(PlaybackSystemControlState.self, from: try JSONEncoder().encode(state))
        XCTAssertEqual(back, state)
        XCTAssertTrue(back.applying(to: PlaybackControlConfiguration()).upmixEnabled)
        XCTAssertEqual(back.applying(to: PlaybackControlConfiguration()).upmixStrength, 0.3)
    }

    // MARK: Flag

    /// E14 S4: graduated (available in release builds), still in `FeatureFlag.all`, and switched off by launch argument.
    @MainActor func testFlagIsGraduatedAndSwitchesOffByLaunchArgument() throws {
        XCTAssertTrue(FeatureFlag.all.contains(.upmixer))
        XCTAssertTrue(FeatureFlag.upmixer.graduated)
        XCTAssertTrue(FeatureFlag.upmixer.resolvedDefault)
        XCTAssertEqual(FeatureFlag.upmixer.id, "e14.upmixer")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("UPMIX-flag-\(UUID().uuidString)")))
        let plain = FeatureFlags(defaults: defaults, policy: .launchArgumentOnly, arguments: ["App"], environment: [:])
        XCTAssertTrue(plain.isEnabled(.upmixer))
        let off = FeatureFlags(defaults: defaults, policy: .launchArgumentOnly,
                               arguments: ["App", "-NotchSixtyFeatures", "-e14.upmixer"], environment: [:])
        XCTAssertFalse(off.isEnabled(.upmixer))
        // Graduated means available, never armed: the per-system upmix setting still defaults off (Q1).
        XCTAssertFalse(PlaybackControlConfiguration().upmixEnabled)
    }
}
