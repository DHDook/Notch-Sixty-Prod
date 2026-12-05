import XCTest
@testable import NotchSixty

/// E23 S6 (G11): `UnifiedGraphHost.applyOffCaller` builds a topology change's snapshot on its build queue and swaps it in
/// (E23 S9 part 3, G109: the test-only async variant that ran on the cooperative pool is gone). At the eight standard rates it must render bit-identically to `apply` of the same spec (through warm-up, fade
/// and after), post parameter-only edits without a build, and let a later edit win over a build still in flight.
final class UnifiedGraphPreparedPublishTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let block = 256

    private func spec(_ rate: Double, gain: Float = 0.8, firTaps: Int = 0, firSeed: Float = 1) -> UnifiedGraphSpec {
        var stages = [
            UnifiedGraphStageSpec(kind: N60_STAGE_SANITISE.rawValue, stageId: 1, laneA: N60_LANE_ALL),
            UnifiedGraphStageSpec(kind: N60_STAGE_GAIN.rawValue, stageId: 3, laneA: N60_LANE_ALL, params: [gain]),
            UnifiedGraphStageSpec(kind: N60_STAGE_PEQ.rawValue, stageId: 5, laneA: N60_LANE_ALL, params: [0, 1000, 6, 1])
        ]
        if firTaps > 0 {
            var taps = [Float](repeating: 0, count: firTaps)
            taps[0] = 0.5
            for n in 1..<firTaps { taps[n] = 0.02 * firSeed * sinf(Float(n) * 0.37) * expf(-6 * Float(n) / Float(firTaps)) }
            stages.append(UnifiedGraphStageSpec(kind: N60_STAGE_FIR.rawValue, stageId: 9, laneA: N60_LANE_ALL, params: taps))
        }
        stages.append(UnifiedGraphStageSpec(kind: N60_STAGE_FINAL_METER.rawValue, stageId: 30, laneA: N60_LANE_ALL))
        return UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: UInt32(Self.block), inputChannels: 2, outputChannels: 2,
                                stages: stages, denoiserPark: nil, firScheme: UnifiedGraphFIRScheme.nonUniform)
    }

    private func input(_ index: Int) -> [[Float]] {
        (0..<2).map { lane in
            (0..<Self.block).map { n in sinf(Float(index * Self.block + n) * (0.013 + 0.007 * Float(lane))) * 0.25 }
        }
    }

    /// Renders both hosts with the same input until neither is rebuilding, plus `after` blocks; asserts every block matches.
    private func renderTogether(_ a: UnifiedGraphHost, _ b: UnifiedGraphHost, from: inout Int, after: Int,
                                rate: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        var quiet = 0
        var guardBlocks = 0
        while quiet < after, guardBlocks < 20_000 {
            let x = input(from)
            let outA = try a.processOffline(input: x, frames: Self.block)
            let outB = try b.processOffline(input: x, frames: Self.block)
            XCTAssertEqual(outA, outB, "block \(from) at \(rate) Hz", file: file, line: line)
            if outA != outB { return }
            _ = a.collect()
            _ = b.collect()
            from += 1
            guardBlocks += 1
            if a.rebuildState == 0, b.rebuildState == 0 { quiet += 1 }
        }
        XCTAssertLessThan(guardBlocks, 20_000, "rebuild never finished at \(rate) Hz", file: file, line: line)
    }

    /// `applyOffCaller` with every topology change built off the caller, awaiting its completion when it builds.
    private func applyBuilding(_ host: UnifiedGraphHost, _ next: UnifiedGraphSpec,
                               linearFade: Bool = false) async throws -> UnifiedGraphApplyResult {
        host.offCallerBuildFloats = 0
        return try await withCheckedThrowingContinuation { continuation in
            do {
                let immediate = try host.applyOffCaller(next, linearFade: linearFade) { continuation.resume(with: $0) }
                if immediate != .building { continuation.resume(returning: immediate) }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    func testBuildOffCallerRendersAsApplyAtStandardRates() async throws {
        for rate in Self.rates {
            let twin = try UnifiedGraphHost(spec: spec(rate))
            let host = try UnifiedGraphHost(spec: spec(rate))
            var index = 0
            try renderTogether(twin, host, from: &index, after: 4, rate: rate)

            // A new FIR is a topology change: built off the caller, then swapped.
            let next = spec(rate, firTaps: 4096)
            XCTAssertNotNil(try host.planPreparedPublish(next), "a topology change needs a build at \(rate) Hz")
            XCTAssertEqual(try twin.apply(next), .published)
            let result = try await applyBuilding(host, next)
            XCTAssertEqual(result, .published, "at \(rate) Hz")
            XCTAssertEqual(host.spec, twin.spec)
            XCTAssertEqual(host.latencyFrames, twin.latencyFrames)
            try renderTogether(twin, host, from: &index, after: 8, rate: rate)

            // A gain change is a parameter post: no build, the same result as apply.
            let posted = spec(rate, gain: 0.5, firTaps: 4096)
            XCTAssertNil(try host.planPreparedPublish(posted))
            XCTAssertEqual(try twin.apply(posted), .posted(count: 1))
            let postedResult = try await applyBuilding(host, posted)
            XCTAssertEqual(postedResult, .posted(count: 1))
            try renderTogether(twin, host, from: &index, after: 8, rate: rate)

            // The linear fade law travels with the plan.
            let linear = spec(rate, gain: 0.5, firTaps: 2048, firSeed: 2)
            XCTAssertEqual(try twin.apply(linear, linearFade: true), .published)
            let linearResult = try await applyBuilding(host, linear, linearFade: true)
            XCTAssertEqual(linearResult, .published)
            try renderTogether(twin, host, from: &index, after: 4, rate: rate)

            // Unchanged.
            let same = try await applyBuilding(host, linear)
            XCTAssertEqual(same, .unchanged)
            twin.release()
            host.release()
        }
    }

    func testLaterEditWinsOverABuildInFlight() throws {
        for rate in [48_000.0, 384_000.0] {
            let host = try UnifiedGraphHost(spec: spec(rate))
            let stale = try XCTUnwrap(try host.planPreparedPublish(spec(rate, firTaps: 4096)))
            let built = try UnifiedGraphPreparedPublish(stale)
            // A synchronous apply lands while the build runs: the build must not undo it.
            let later = spec(rate, gain: 0.3, firTaps: 1024, firSeed: 3)
            XCTAssertEqual(try host.apply(later), .published)
            XCTAssertEqual(try host.applyPrepared(built), .superseded)
            XCTAssertEqual(host.spec, later)

            // Two plans: only the newer swaps, and only once.
            let first = try XCTUnwrap(try host.planPreparedPublish(spec(rate, firTaps: 512)))
            let secondSpec = spec(rate, firTaps: 768)
            let second = try XCTUnwrap(try host.planPreparedPublish(secondSpec))
            let builtFirst = try UnifiedGraphPreparedPublish(first)
            let builtSecond = try UnifiedGraphPreparedPublish(second)
            XCTAssertEqual(try host.applyPrepared(builtFirst), .superseded)
            XCTAssertEqual(try host.applyPrepared(builtSecond), .published)
            XCTAssertEqual(host.spec, secondSpec)
            XCTAssertEqual(try host.applyPrepared(builtSecond), .superseded, "a plan swaps once")
            host.release()
        }
    }

    func testInvalidSpecFailsTheBuildAndLeavesTheGraph() async throws {
        let rate = 96_000.0
        let host = try UnifiedGraphHost(spec: spec(rate))
        var bad = spec(rate, firTaps: 256)
        bad.stages.append(UnifiedGraphStageSpec(kind: N60_STAGE_GAIN.rawValue, stageId: 3, laneA: N60_LANE_ALL, params: [0.5]))
        do {
            _ = try await applyBuilding(host, bad)
            XCTFail("a duplicate stage id must fail the build")
        } catch let error as UnifiedGraphError {
            guard case .coreStatus = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertEqual(host.spec, spec(rate))
        host.release()
    }
}
