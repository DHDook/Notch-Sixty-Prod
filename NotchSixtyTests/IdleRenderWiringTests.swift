import Foundation
import XCTest
@testable import NotchSixty

/// E23 S5b: the idle render path through the production host. Swift posts one switch (`IdleRenderPolicy`); the core decides
/// from the snapshot. Every case renders offline through `UnifiedGraphHost.processOffline` (the same `n60_graph_process` the
/// bridges call), with the production layout builders for stereo, 5.1 and the 5.1 binaural renderer, at the eight rates.
final class IdleRenderWiringTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let block = 1024
    private static let bound: Float = 1.0 / 16_777_216  // 2^-24

    override func tearDown() {
        IdleRenderPolicy.setEnabledForTesting(false)
        super.tearDown()
    }

    private enum Setup: CaseIterable { case stereo, fiveOne, binauralFiveOne }

    private func spec(_ setup: Setup, rate: Double) throws -> UnifiedGraphSpec {
        switch setup {
        case .stereo:
            return try UnifiedGraphTranslator.layoutSpec(
                layoutIdentifier: UInt32(N60_LAYOUT_STEREO.rawValue), sampleRate: rate, maxBlockFrames: UInt32(Self.block))
        case .fiveOne:
            return try UnifiedGraphTranslator.layoutSpec(
                layoutIdentifier: UInt32(N60_LAYOUT_5_1.rawValue), sampleRate: rate, maxBlockFrames: UInt32(Self.block))
        case .binauralFiveOne:
            let taps = 4
            var responses = [Float](repeating: 0, count: 6 * 2 * taps)
            for lane in 0..<6 { for ear in 0..<2 { responses[(lane * 2 + ear) * taps] = 0.4 } }
            return try UnifiedGraphTranslator.layoutSpec(
                layoutIdentifier: UInt32(N60_LAYOUT_5_1.rawValue), sampleRate: rate,
                binaural: UnifiedGraphTranslator.BinauralProfile(taps: UInt32(taps), equalEarChannel: 3, responses: responses),
                maxBlockFrames: UInt32(Self.block))
        }
    }

    /// Deterministic programme: a sine per lane with a different frequency, so lanes differ.
    private func music(lanes: Int, rate: Double, start: Int, frames: Int) -> [[Float]] {
        (0..<lanes).map { lane in
            (0..<frames).map { i in 0.25 * Float(sin(2 * Double.pi * (220 + 130 * Double(lane)) * Double(start + i) / rate)) }
        }
    }

    private func host(_ spec: UnifiedGraphSpec, optedIn: Bool = true, flag: Bool) throws -> UnifiedGraphHost {
        IdleRenderPolicy.setEnabledForTesting(flag)
        let host = try UnifiedGraphHost(spec: spec)
        if optedIn { host.enableIdleRender() }
        return host
    }

    /// Renders `blocks` blocks of programme; returns the next frame index and the last block.
    private func play(_ host: UnifiedGraphHost, rate: Double, from: Int, blocks: Int) throws -> (next: Int, last: [[Float]]) {
        var index = from
        var last: [[Float]] = []
        for _ in 0..<blocks {
            last = try host.processOffline(
                input: music(lanes: Int(host.inputChannels), rate: rate, start: index, frames: Self.block), frames: Self.block)
            index += Self.block
        }
        return (index, last)
    }

    private func silence(_ host: UnifiedGraphHost, seconds: Double, rate: Double) throws {
        let zeros = [[Float]](repeating: [Float](repeating: 0, count: Self.block), count: Int(host.inputChannels))
        let blocks = Int((seconds * rate / Double(Self.block)).rounded(.up))
        for _ in 0..<blocks { _ = try host.processOffline(input: zeros, frames: Self.block) }
    }

    func testSilenceEntersIdleAndMusicResumesWithinBoundAtEveryRateAndLayout() throws {
        for setup in Setup.allCases {
            for rate in Self.rates {
                let label = "\(setup) \(rate)"
                let s = try spec(setup, rate: rate)
                let off = try host(s, flag: false)
                let on = try host(s, flag: true)
                XCTAssertEqual(try XCTUnwrap(on.idleStatus()).policy, 1, label)
                XCTAssertEqual(try XCTUnwrap(off.idleStatus()).policy, 0, label)
                let a = try play(on, rate: rate, from: 0, blocks: 6)
                let b = try play(off, rate: rate, from: 0, blocks: 6)
                XCTAssertEqual(a.last, b.last, "before silence the two renders are identical, \(label)")
                guard let st = on.idleStatus() else { return XCTFail("status \(label)") }
                let seconds = Double(st.holdFrames) / rate + 0.25
                try silence(on, seconds: seconds, rate: rate)
                try silence(off, seconds: seconds, rate: rate)
                let idle = try XCTUnwrap(on.idleStatus())
                XCTAssertEqual(idle.idle, 1, "idle after \(seconds) s of silence, \(label)")
                XCTAssertEqual(idle.entries, 1, label)
                XCTAssertEqual(idle.refusedTail, 0, label)
                XCTAssertGreaterThan(idle.idleBlocks, 0, label)
                XCTAssertEqual(try XCTUnwrap(off.idleStatus()).idle, 0, "flag off never idles, \(label)")
                XCTAssertEqual(try XCTUnwrap(off.idleStatus()).idleBlocks, 0, label)
                // Resume: the first block renders in full, within 2^-24 of the render that never idled.
                let resumed = try play(on, rate: rate, from: a.next, blocks: 3)
                let twin = try play(off, rate: rate, from: b.next, blocks: 3)
                XCTAssertEqual(try XCTUnwrap(on.idleStatus()).idle, 0, "the first non-silent block wakes it, \(label)")
                var worst: Float = 0
                for (x, y) in zip(resumed.last, twin.last) { for (u, v) in zip(x, y) { worst = max(worst, abs(u - v)) } }
                XCTAssertLessThanOrEqual(worst, Self.bound, "resume matches the flag-off render, \(label)")
            }
        }
    }

    func testPolicyIsHeldOffByANotOptedInHostAnAncFeedAndAHold() throws {
        let s = try spec(.stereo, rate: 48_000)
        // A host that never opts in (measurement, export, offline) never idles, even with the flag on.
        let plain = try host(s, optedIn: false, flag: true)
        XCTAssertFalse(plain.idlePolicyOn)
        try silence(plain, seconds: 4, rate: 48_000)
        XCTAssertEqual(try XCTUnwrap(plain.idleStatus()).policy, 0)
        XCTAssertEqual(try XCTUnwrap(plain.idleStatus()).idleBlocks, 0)

        // A bound ANC lane feed (the host's retained resource) holds the switch off; releasing it lets it on.
        let live = try host(s, flag: true)
        live.retainedResource = NSObject()
        XCTAssertFalse(live.idlePolicyOn)
        XCTAssertEqual(try XCTUnwrap(live.idleStatus()).policy, 0)
        try silence(live, seconds: 4, rate: 48_000)
        XCTAssertEqual(try XCTUnwrap(live.idleStatus()).idleBlocks, 0, "a Quiet Zone feed keeps every block rendering")
        live.retainedResource = nil
        XCTAssertTrue(live.idlePolicyOn)
        XCTAssertEqual(try XCTUnwrap(live.idleStatus()).policy, 1)

        // An explicit hold (a measurement session on the live path).
        live.setIdleHeldOff(true)
        XCTAssertFalse(live.idlePolicyOn)
        XCTAssertEqual(try XCTUnwrap(live.idleStatus()).policy, 0)
        live.setIdleHeldOff(false)
        XCTAssertEqual(try XCTUnwrap(live.idleStatus()).policy, 1)
    }

    func testRunningGeneratorKeepsTheGraphRendering() throws {
        let rate = 48_000.0
        let s = UnifiedGraphSpec(
            sampleRate: rate, maxBlockFrames: UInt32(Self.block), inputChannels: 2, outputChannels: 2,
            stages: [
                UnifiedGraphStageSpec(kind: N60_STAGE_SANITISE.rawValue, stageId: 1, laneA: N60_LANE_ALL),
                UnifiedGraphStageSpec(kind: N60_STAGE_GAIN.rawValue, stageId: 3, laneA: N60_LANE_ALL, params: [0.8]),
                UnifiedGraphStageSpec(kind: N60_STAGE_GENERATOR.rawValue, stageId: 20, laneA: N60_LANE_ALL,
                                      params: [3, -20, -6, 1000, 0, 0, 0, 0, 0, 1, 60]),
                UnifiedGraphStageSpec(kind: N60_STAGE_PEQ.rawValue, stageId: 5, laneA: N60_LANE_ALL, params: [0, 1000, 6, 1])
            ],
            denoiserPark: nil, firScheme: UnifiedGraphFIRScheme.nonUniform)
        let h = try host(s, flag: true)
        try silence(h, seconds: 6, rate: rate)
        let st = try XCTUnwrap(h.idleStatus())
        XCTAssertEqual(st.idle, 0, "the generator is a blocker")
        XCTAssertEqual(st.idleBlocks, 0)
        XCTAssertNotEqual(st.blockers & UInt32(N60_IDLE_BLOCK_GENERATOR), 0)
    }

    func testPolicyTable() {
        for flag in [false, true] { for opted in [false, true] { for feed in [false, true] { for held in [false, true] {
            XCTAssertEqual(IdleRenderPolicy.policy(flag: flag, optedIn: opted, ancFeedBound: feed, heldOff: held),
                           flag && opted && !feed && !held)
        } } } }
    }

    @MainActor func testFlagIsDarkAndReadByRefresh() throws {
        XCTAssertTrue(FeatureFlag.all.contains(.idleRender))
        XCTAssertFalse(FeatureFlag.idleRender.resolvedDefault)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "IdleRenderWiring-\(UUID().uuidString)"))
        let on = FeatureFlags(defaults: defaults, policy: .launchArgumentOnly,
                              arguments: ["App", "-NotchSixtyFeatures", "e23.idle-render"], environment: [:])
        IdleRenderPolicy.refresh(on)
        XCTAssertTrue(IdleRenderPolicy.isEnabled)
        let none = FeatureFlags(defaults: defaults, policy: .launchArgumentOnly, arguments: ["App"], environment: [:])
        IdleRenderPolicy.refresh(none)
        XCTAssertFalse(IdleRenderPolicy.isEnabled)
    }
}
