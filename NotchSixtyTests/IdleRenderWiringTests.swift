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

    func testPolicyIsHeldOffOnlyByANotOptedInHost() throws {
        let s = try spec(.stereo, rate: 48_000)
        // A host that never opts in (measurement, export, offline) never idles, even with the flag on.
        let plain = try host(s, optedIn: false, flag: true)
        XCTAssertFalse(plain.idlePolicyOn)
        try silence(plain, seconds: 4, rate: 48_000)
        XCTAssertEqual(try XCTUnwrap(plain.idleStatus()).policy, 0)
        XCTAssertEqual(try XCTUnwrap(plain.idleStatus()).idleBlocks, 0)

        // A retained resource (the ANC lane feed) no longer holds the switch off: the core asks the feed itself.
        let live = try host(s, flag: true)
        live.retainedResource = NSObject()
        XCTAssertTrue(live.idlePolicyOn)
        XCTAssertEqual(try XCTUnwrap(live.idleStatus()).policy, 1)
    }

    // MARK: The stereo session's own wiring, with the Quiet Zone feed bound (E23 G126)

    /// The graph a live stereo speaker session builds: the engine's start snapshot, the hosted-feed lanes and guards
    /// (`UnifiedGraphAncActuators.stereoHosted`) and the feed bound through `ProfileAncFeed.bind(to:)`, holding the bypassed
    /// tonal snapshot the session publishes while Quiet Zone is off.
    @MainActor private func hostedStereo(rate: Double, flag: Bool) throws
        -> (host: UnifiedGraphHost, feed: ProfileAncFeed, configuration: UnifiedGraphConfiguration) {
        let output = AudioOutputDevice(
            deviceID: 9_524, uid: "e23idle-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "e23idle-out")
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        var configuration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
        configuration.ancActuators = .stereoHosted(
            sampleRate: rate, authorised: false, rearmRevision: 0, rackLatencyFrames: nil, hasRack: false)
        let host = try host(try configuration.makeSpec(), optedIn: false, flag: flag)
        let feed = try XCTUnwrap(ProfileAncFeed(stereoSampleRate: rate, peakLimit: 1, fadeInSeconds: 0.02))
        XCTAssertTrue(feed.bind(to: host))
        var off = N60ActiveQuietZoneSnapshotMakeBypassed()
        XCTAssertTrue(N60AncLaneFeedSetTonalSnapshot(feed.pointer, &off))
        host.enableIdleRender()
        return (host, feed, configuration)
    }

    /// Programme on the two mains, zeros on the anti-noise lanes (as the bridge feeds them).
    private func playMains(_ host: UnifiedGraphHost, rate: Double, from: Int, blocks: Int) throws -> (next: Int, out: [[Float]]) {
        var index = from
        var out: [[Float]] = []
        for _ in 0..<blocks {
            var input = music(lanes: Int(host.inputChannels), rate: rate, start: index, frames: Self.block)
            for lane in 2..<input.count { input[lane] = [Float](repeating: 0, count: Self.block) }
            out = try host.processOffline(input: input, frames: Self.block)
            index += Self.block
        }
        return (index, out)
    }

    private func silentBlock(_ host: UnifiedGraphHost) throws -> n60_idle_status {
        let zeros = [[Float]](repeating: [Float](repeating: 0, count: Self.block), count: Int(host.inputChannels))
        _ = try host.processOffline(input: zeros, frames: Self.block)
        return try XCTUnwrap(host.idleStatus())
    }

    /// The core publishes its hold length with the first block it renders.
    private func holdSeconds(_ host: UnifiedGraphHost, rate: Double) throws -> Double {
        _ = try silentBlock(host)
        return Double(try XCTUnwrap(host.idleStatus()).holdFrames) / rate + 0.25
    }

    @MainActor func testStereoSessionWithItsFeedBoundIdlesAndWakesAtEveryRate() throws {
        for rate in Self.rates {
            let on = try hostedStereo(rate: rate, flag: true)
            let off = try hostedStereo(rate: rate, flag: false)
            XCTAssertEqual(try XCTUnwrap(on.host.idleStatus()).policy, 1, "\(rate)")
            let a = try playMains(on.host, rate: rate, from: 0, blocks: 6)
            let b = try playMains(off.host, rate: rate, from: 0, blocks: 6)
            XCTAssertEqual(a.out, b.out, "\(rate)")
            let seconds = try holdSeconds(on.host, rate: rate)
            try silence(on.host, seconds: seconds, rate: rate)
            try silence(off.host, seconds: seconds, rate: rate)
            let idle = try XCTUnwrap(on.host.idleStatus())
            XCTAssertEqual(idle.idle, 1, "blockers \(idle.blockers), \(rate)")
            XCTAssertEqual(idle.blockers, 0, "\(rate)")
            XCTAssertGreaterThan(idle.idleBlocks, 0, "\(rate)")
            // Stay idle for a while, so the never-idled twin's counters run well ahead.
            try silence(on.host, seconds: 1, rate: rate)
            try silence(off.host, seconds: 1, rate: rate)
            var next = (a.next, b.next)
            for k in 0..<4 {
                let resumed = try playMains(on.host, rate: rate, from: next.0, blocks: 1)
                let twin = try playMains(off.host, rate: rate, from: next.1, blocks: 1)
                next = (resumed.next, twin.next)
                XCTAssertEqual(try XCTUnwrap(on.host.idleStatus()).idle, 0, "block \(k), \(rate)")
                var worst: Float = 0
                for (x, y) in zip(resumed.out, twin.out) { for (u, v) in zip(x, y) { worst = max(worst, abs(u - v)) } }
                XCTAssertLessThanOrEqual(worst, Self.bound, "block \(k) matches the never-idled render, \(rate)")
            }
        }
    }

    @MainActor func testEveryBusyFeedConditionWakesTheIdleGraphAndBlocksIt() throws {
        let rate = 48_000.0
        let (host, feed, _) = try hostedStereo(rate: rate, flag: true)
        let hold = try holdSeconds(host, rate: rate)
        var tone = N60ActiveQuietZoneToneSnapshot()
        tone.frequencyHz = 60; tone.leftReal = 0.05; tone.rightReal = 0.05
        var enabled = N60ActiveQuietZoneSnapshotMakeBypassed()
        XCTAssertTrue(N60ActiveQuietZoneSnapshotSet(&enabled, &tone, 1, 64, rate, true))
        enabled.armGeneration = 1
        var bypassed = N60ActiveQuietZoneSnapshotMakeBypassed()
        let p = feed.pointer
        let inner: N60AncLaneFeedInnerFn = { _, _, _, _, _ in 0 }
        var conditions: [(String, () -> Void, () -> Void)] = [
            ("armed", { N60AncLaneFeedArm(p) }, { N60AncLaneFeedDisarm(p) }),
            ("lease", { N60AncLaneFeedRenewLease(p, UInt64(rate * 600)) }, { N60AncLaneFeedReleaseLease(p) }),
            ("enabled snapshot", { _ = N60AncLaneFeedSetTonalSnapshot(p, &enabled) },
             { _ = N60AncLaneFeedSetTonalSnapshot(p, &bypassed) }),
            ("rack", { _ = N60AncLaneFeedSetInnerProcessor(p, inner, nil) },
             { _ = N60AncLaneFeedSetInnerProcessor(p, nil, nil) })
        ]
        for tap in [N60AncLaneFeedTapAmbient, N60AncLaneFeedTapQuietZone, N60AncLaneFeedTapSpeakerDrive] {
            conditions.append(("tap \(tap.rawValue)", { N60AncLaneFeedSetTapDemand(p, tap, true) },
                               { N60AncLaneFeedSetTapDemand(p, tap, false) }))
        }
        try silence(host, seconds: hold, rate: rate)
        XCTAssertEqual(try XCTUnwrap(host.idleStatus()).idle, 1)
        for (name, begin, end) in conditions {
            begin()
            let woken = try silentBlock(host)
            XCTAssertEqual(woken.idle, 0, "\(name) wakes the graph in the next block")
            XCTAssertNotEqual(woken.blockers & UInt32(N60_IDLE_BLOCK_EXTERNAL), 0, name)
            try silence(host, seconds: hold, rate: rate)
            XCTAssertEqual(try XCTUnwrap(host.idleStatus()).idle, 0, "\(name) keeps blocking")
            end()
            try silence(host, seconds: hold, rate: rate)
            XCTAssertEqual(try XCTUnwrap(host.idleStatus()).idle, 1, "idle again after \(name)")
        }
    }

    @MainActor func testArmingAnIdleSessionPlaysFromTheNextBlockAtEveryRate() throws {
        for rate in Self.rates {
            var (host, feed, configuration) = try hostedStereo(rate: rate, flag: true)
            try silence(host, seconds: try holdSeconds(host, rate: rate), rate: rate)
            XCTAssertEqual(try XCTUnwrap(host.idleStatus()).idle, 1, "\(rate)")
            // Arming as the session does it: the authorised republish (which by itself holds idle off), then the feed.
            // The core holds a rebuilt injector at zero until the re-arm revision moves, so a second post follows.
            configuration.ancActuators?.authorised = true
            configuration.ancActuators?.rearmRevision = 1
            try host.apply(try configuration.makeSpec())
            XCTAssertEqual(try silentBlock(host).idle, 0, "the republish wakes it, \(rate)")
            try silence(host, seconds: 0.2, rate: rate)
            configuration.ancActuators?.rearmRevision = 2
            try host.apply(try configuration.makeSpec())
            let authorised = try silentBlock(host)
            XCTAssertEqual(authorised.idle, 0, "\(rate)")
            XCTAssertNotEqual(authorised.blockers & UInt32(N60_IDLE_BLOCK_ANC), 0, "\(rate)")
            var tone = N60ActiveQuietZoneToneSnapshot()
            tone.frequencyHz = 60; tone.leftReal = 0.05; tone.rightReal = 0.05
            var enabled = N60ActiveQuietZoneSnapshotMakeBypassed()
            XCTAssertTrue(N60ActiveQuietZoneSnapshotSet(&enabled, &tone, 1, 64, rate, true))
            enabled.armGeneration = 1
            XCTAssertTrue(N60AncLaneFeedSetTonalSnapshot(feed.pointer, &enabled))
            N60AncLaneFeedArm(feed.pointer)
            N60AncLaneFeedRenewLease(feed.pointer, UInt64(rate * 600))
            let zeros = [[Float]](repeating: [Float](repeating: 0, count: Self.block), count: Int(host.inputChannels))
            var peak: Float = 0
            for _ in 0..<(Int(rate * 0.1) / Self.block + 2) {
                let out = try host.processOffline(input: zeros, frames: Self.block)
                XCTAssertEqual(try XCTUnwrap(host.idleStatus()).idle, 0, "\(rate)")
                peak = max(peak, out[0].map { abs($0) }.max() ?? 0)
            }
            XCTAssertGreaterThan(peak, 0, "the armed, leased feed is heard, \(rate)")
        }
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
        for flag in [false, true] { for opted in [false, true] {
            XCTAssertEqual(IdleRenderPolicy.policy(flag: flag, optedIn: opted), flag && opted)
        } }
    }

    @MainActor func testFlagIsGraduatedAndReadByRefresh() throws {
        XCTAssertTrue(FeatureFlag.all.contains(.idleRender))
        XCTAssertTrue(FeatureFlag.idleRender.graduated)
        XCTAssertTrue(FeatureFlag.idleRender.resolvedDefault)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("IdleRenderWiring-\(UUID().uuidString)")))
        let on = FeatureFlags(defaults: defaults, policy: .launchArgumentOnly,
                              arguments: ["App"], environment: [:])
        IdleRenderPolicy.refresh(on)
        XCTAssertTrue(IdleRenderPolicy.isEnabled, "graduated: on with no argument")
        let off = FeatureFlags(defaults: defaults, policy: .launchArgumentOnly,
                               arguments: ["App", "-NotchSixtyFeatures", "-e23.idle-render"], environment: [:])
        IdleRenderPolicy.refresh(off)
        XCTAssertFalse(IdleRenderPolicy.isEnabled, "a release user can switch it off")
    }
}
