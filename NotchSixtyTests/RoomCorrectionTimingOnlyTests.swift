import XCTest
@testable import NotchSixty

/// E38 S4 (I2, notes 3, 4 and 7): timing-only room correction through the Swift model, built dark. Real core design and
/// synthesis at the eight standard rates; the planner's refusals with an injected plan.
final class RoomCorrectionTimingOnlyTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    /// Three coherent seats: a weak direct sound, a stronger reflection 1 ms later (a zero outside the unit circle, so
    /// excess phase) and a decaying 52 Hz mode. Each seat arrives a little later than the last.
    private func seats(rate: Double, count: Int = 3) -> [RoomCorrectionCore.SeatImpulseResponse] {
        (0..<count).map { seat in
            let frames = Int(0.5 * rate)
            var ir = [Float](repeating: 0, count: frames)
            let arrival = Int(0.004 * rate) + seat * Int(0.0002 * rate)
            ir[arrival] = 0.6
            ir[arrival + Int(0.001 * rate)] = 1.0
            let mode = 52.0 + Double(seat)
            for n in 0..<Int(0.3 * rate) {
                let t = Double(n) / rate
                ir[arrival + Int(0.003 * rate) + n] += Float(0.08 * exp(-t / 0.06) * sin(2 * .pi * mode * t))
            }
            return .init(samples: ir, arrivalFrames: Double(arrival), weight: seat == 0 ? 2 : 1)
        }
    }

    private func timingOnlyGrid(rate: Double = 48_000) throws -> RoomCorrectionGridDesign {
        try RoomCorrectionCore.designGrid(seats: seats(rate: rate), sampleRate: rate, mainSeat: 0, mode: .music50ms, kind: .timingOnly)
    }

    private func smoothGrid() throws -> RoomCorrectionGridDesign {
        let f = try RoomCorrectionCore.gridFrequencies()
        return RoomCorrectionGridDesign(
            correctionDB: f.map { -3 * exp(-pow(log2($0 / 120), 2) / 0.8) },
            correctionPhaseRadians: [Double](repeating: 0, count: f.count),
            coherence: [Double](repeating: 1, count: f.count), seatContribution: [])
    }

    private func worstLevelDB(_ stage: RoomCorrectionLaneStage, rate: Double, latency: UInt32) throws -> Double {
        let f = try RoomCorrectionCore.gridFrequencies().filter { $0 >= 20 && $0 <= min(20_000, 0.45 * rate) }
        let response = try RoomCorrectionCore.filterResponse(
            sampleRate: rate, taps: stage.taps, twoBand: stage.twoBand, declaredLatencyFrames: latency, frequencies: f)
        return response.magnitudeDB.map { abs($0) }.max() ?? .infinity
    }

    // MARK: Design (note 3)

    func testTimingOnlyDesignIsZeroDBWithTheMixedPhaseAtEveryRate() throws {
        for rate in Self.rates {
            let s = seats(rate: rate)
            let timing = try RoomCorrectionCore.designGrid(seats: s, sampleRate: rate, mainSeat: 0, mode: .music50ms, kind: .timingOnly)
            let mixed = try RoomCorrectionCore.designGrid(seats: s, sampleRate: rate, mainSeat: 0, mode: .music50ms)
            XCTAssertTrue(timing.correctionDB.allSatisfy { $0 == 0 }, "0 dB at \(rate)")
            XCTAssertEqual(timing.correctionPhaseRadians, mixed.correctionPhaseRadians, "same phase as mixed at \(rate)")
            XCTAssertEqual(timing.coherence, mixed.coherence, "same coherence at \(rate)")
            XCTAssertTrue(timing.correctionPhaseRadians.contains { abs($0) > 0.05 }, "corrects timing at \(rate)")
            XCTAssertTrue(mixed.correctionDB.contains { $0 != 0 }, "the level-and-timing design moves the level")
        }
    }

    func testTimingOnlyNeedsAMusicBudget() throws {
        XCTAssertThrowsError(
            try RoomCorrectionCore.designGrid(seats: seats(rate: 48_000), sampleRate: 48_000, mainSeat: 0, mode: .video, kind: .timingOnly)
        ) { XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .needsMusic) }
        let grid = try timingOnlyGrid()
        XCTAssertThrowsError(try RoomCorrectionCore.synthesize(grid, sampleRate: 48_000, mode: .video, kind: .timingOnly)) {
            XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .needsMusic)
        }
        XCTAssertEqual(try RoomCorrectionCorrectionKind.timingOnly.coreMode(for: .music50ms), UInt32(N60_CORRECT_MODE_EXCESS_PHASE_ONLY))
        XCTAssertEqual(try RoomCorrectionCorrectionKind.levelAndTiming.coreMode(for: .video), UInt32(N60_CORRECT_MODE_MIN_PHASE))
        XCTAssertEqual(try RoomCorrectionCorrectionKind.levelAndTiming.coreMode(for: .music50ms), UInt32(N60_CORRECT_MODE_MIXED_PHASE))
    }

    // MARK: Lane plans (note 4)

    func testLanePlanIsAnAllPassWithinTheBudgetAtEveryRateAndScheme() throws {
        let grid = try timingOnlyGrid()
        let design = RoomCorrectionMultiLaneDesign(
            latencyMode: .music50ms, laneCount: 2,
            lanes: [RoomCorrectionLaneDesign(lane: 0, grid: grid), RoomCorrectionLaneDesign(lane: 1, grid: grid)],
            correctionKind: .timingOnly)
        for scheme in [UnifiedGraphFIRScheme.uniform, UnifiedGraphFIRScheme.nonUniform] {
            let cache = RoomCorrectionRateCache()
            let plans = try RoomCorrectionTimingOnlyPlanner.plans(
                for: design, sampleRates: Self.rates, cache: cache, firScheme: scheme)
            XCTAssertEqual(plans.map(\.sampleRate), Self.rates)
            for plan in plans {
                let rate = plan.sampleRate
                XCTAssertEqual(Double(plan.declaredLatencyFrames), (0.05 * rate).rounded(), "50 ms at \(rate)")
                let stage = try XCTUnwrap(plan.stages.first)
                XCTAssertEqual(plan.stages.count, 1, "lanes with one grid share a stage")
                XCTAssertEqual(stage.laneMask, 0b11)
                XCTAssertLessThanOrEqual(
                    try worstLevelDB(stage, rate: rate, latency: plan.declaredLatencyFrames), 0.25, "all-pass at \(rate) (scheme \(scheme))")
                let check = try RoomCorrectionPredictionCheck.check(
                    stage: stage, grid: grid, sampleRate: rate, declaredLatencyFrames: plan.declaredLatencyFrames,
                    latencyMode: .music50ms, criteria: RoomCorrectionPostApplyCriteria(), kind: .timingOnly)
                XCTAssertTrue(check.passed, "post-apply at \(rate): \(check.reasons)")
            }
        }
    }

    func testRateChangeResynthesisesFromTheStoredZeroDBGridAndCachesPerKind() throws {
        let grid = try timingOnlyGrid()
        let timing = RoomCorrectionMultiLaneDesign(
            latencyMode: .music50ms, laneCount: 2, lanes: [RoomCorrectionLaneDesign(lane: 0, grid: grid)], correctionKind: .timingOnly)
        var level = timing
        level.correctionKind = .levelAndTiming
        let cache = RoomCorrectionRateCache()
        let a = try cache.plan(for: timing, sampleRate: 96_000, firScheme: UnifiedGraphFIRScheme.uniform)
        let b = try cache.plan(for: level, sampleRate: 96_000, firScheme: UnifiedGraphFIRScheme.uniform)
        XCTAssertEqual(cache.synthesisCount, 2, "the kind is part of the cache key")
        XCTAssertNotEqual(a.stages.first?.taps, b.stages.first?.taps, "mode 2 projects onto an all-pass; mode 1 does not")
        let again = try cache.plan(for: timing, sampleRate: 96_000, firScheme: UnifiedGraphFIRScheme.uniform)
        XCTAssertEqual(again, a)
        XCTAssertEqual(cache.synthesisCount, 2, "cached")
        let other = try cache.plan(for: timing, sampleRate: 44_100, firScheme: UnifiedGraphFIRScheme.uniform)
        XCTAssertLessThanOrEqual(try worstLevelDB(try XCTUnwrap(other.stages.first), rate: 44_100, latency: other.declaredLatencyFrames), 0.25)
    }

    /// Q11: lanes composed with the Bass step's magnitude keep their level correction in a timing-only design.
    func testBassComposedLanesStayLevelAndTiming() throws {
        let zero = try timingOnlyGrid()
        let bass = try smoothGrid()
        let design = RoomCorrectionMultiLaneDesign(
            latencyMode: .music50ms, laneCount: 3,
            lanes: [RoomCorrectionLaneDesign(lane: 0, grid: zero), RoomCorrectionLaneDesign(lane: 2, grid: bass)],
            correctionKind: .timingOnly)
        XCTAssertEqual(RoomCorrectionCorrectionKind.timingOnly.synthesisKind(for: zero), .timingOnly)
        XCTAssertEqual(RoomCorrectionCorrectionKind.timingOnly.synthesisKind(for: bass), .levelAndTiming)
        XCTAssertEqual(RoomCorrectionCorrectionKind.levelAndTiming.synthesisKind(for: zero), .levelAndTiming)
        for rate in [48_000.0, 192_000] {
            let plan = try RoomCorrectionRateCache().plan(for: design, sampleRate: rate, firScheme: UnifiedGraphFIRScheme.uniform)
            XCTAssertEqual(plan.stages.count, 2)
            let bassStage = try XCTUnwrap(plan.stages.first { $0.laneMask == 0b100 })
            let f = [60.0, 120.0, 240.0]
            let response = try RoomCorrectionCore.filterResponse(
                sampleRate: rate, taps: bassStage.taps, twoBand: bassStage.twoBand,
                declaredLatencyFrames: plan.declaredLatencyFrames, frequencies: f)
            XCTAssertEqual(response.magnitudeDB[1], -3, accuracy: 0.3, "the bass lane keeps its cut at \(rate)")
            let check = try RoomCorrectionPredictionCheck.check(
                stage: bassStage, grid: bass, sampleRate: rate, declaredLatencyFrames: plan.declaredLatencyFrames,
                latencyMode: .music50ms, criteria: RoomCorrectionPostApplyCriteria(), kind: .timingOnly)
            XCTAssertTrue(check.passed, "the bass lane is checked against its grid at \(rate): \(check.reasons)")
        }
    }

    // MARK: No fallback (notes 4 and 5, Q13)

    func testNoFallbackRefusesAndNeverAsksForAVideoPlan() throws {
        let grid = try timingOnlyGrid()
        let design = RoomCorrectionMultiLaneDesign(
            latencyMode: .music50ms, laneCount: 2, lanes: [RoomCorrectionLaneDesign(lane: 0, grid: grid)], correctionKind: .timingOnly)
        var asked: [(RoomCorrectionLatencyMode, Double)] = []
        func fake(_ refuseAt: Double, _ status: Int32) -> (RoomCorrectionMultiLaneDesign, Double) throws -> RoomCorrectionLanePlan {
            { d, rate in
                asked.append((d.latencyMode, rate))
                if rate == refuseAt { throw RoomCorrectionLanePlanError.synthesis(status) }
                return RoomCorrectionLanePlan(
                    designID: d.id, sampleRate: rate, stages: [RoomCorrectionLaneStage(laneMask: 1, taps: [1])],
                    declaredLatencyFrames: UInt32((0.05 * rate).rounded()), laneCount: 2)
            }
        }
        XCTAssertThrowsError(try RoomCorrectionTimingOnlyPlanner.plans(
            for: design, sampleRates: Self.rates, plan: fake(384_000, N60_CORRECT_ERR_NOT_ALLPASS))) {
            XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .notAllPass(sampleRate: 384_000))
        }
        XCTAssertThrowsError(try RoomCorrectionTimingOnlyPlanner.plans(
            for: design, sampleRates: Self.rates, plan: fake(352_800, N60_CORRECT_ERR_TOO_LONG))) {
            XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .doesNotFit(sampleRate: 352_800))
        }
        XCTAssertTrue(asked.allSatisfy { $0.0 == .music50ms }, "only Music 50 ms is ever asked for")

        // A plan whose latency overruns the budget at one rate does not fit.
        XCTAssertThrowsError(try RoomCorrectionTimingOnlyPlanner.plans(for: design, sampleRates: Self.rates) { d, rate in
            RoomCorrectionLanePlan(
                designID: d.id, sampleRate: rate, stages: [RoomCorrectionLaneStage(laneMask: 1, taps: [1])],
                declaredLatencyFrames: UInt32((0.05 * rate).rounded()) + (rate == 176_400 ? 1 : 0), laneCount: 2)
        }) { XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .doesNotFit(sampleRate: 176_400)) }

        // Other budgets and kinds are refused before anything is synthesised.
        asked = []
        for mode in [RoomCorrectionLatencyMode.video, .music20ms, .music100ms] {
            var other = design
            other.latencyMode = mode
            XCTAssertThrowsError(try RoomCorrectionTimingOnlyPlanner.plans(for: other, sampleRates: Self.rates, plan: fake(0, 0))) {
                XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .needsMusic)
            }
        }
        var level = design
        level.correctionKind = .levelAndTiming
        XCTAssertThrowsError(try RoomCorrectionTimingOnlyPlanner.plans(for: level, sampleRates: Self.rates, plan: fake(0, 0))) {
            XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .notTimingOnly)
        }
        XCTAssertTrue(asked.isEmpty)

        // The real cache never turns a timing-only design into a video (minimum-phase) plan.
        var video = design
        video.latencyMode = .video
        XCTAssertThrowsError(try RoomCorrectionRateCache().plan(for: video, sampleRate: 48_000)) {
            XCTAssertEqual($0 as? RoomCorrectionTimingOnlyError, .needsMusic)
        }
        XCTAssertEqual(RoomCorrectionTimingOnlyError.notAllPass(sampleRate: 44_100).errorDescription?.contains("44.1 kHz"), true)
        XCTAssertEqual(
            RoomCorrectionTimingOnlyError.doesNotFit(sampleRate: 96_000).errorDescription,
            "The timing correction does not fit the 50 ms budget at 96 kHz.")
    }

    // MARK: Storage (note 4)

    func testOldRecordsDecodeAsLevelAndTimingAndNewOnesRoundTrip() throws {
        let grid = try smoothGrid()
        let level = RoomCorrectionMultiLaneDesign(
            latencyMode: .music50ms, laneCount: 2, lanes: [RoomCorrectionLaneDesign(lane: 0, grid: grid)])
        let levelData = try JSONEncoder().encode(level)
        let levelObject = try XCTUnwrap(JSONSerialization.jsonObject(with: levelData) as? [String: Any])
        XCTAssertEqual(Set(levelObject.keys), ["id", "latencyMode", "laneCount", "lanes"], "a level design stores what it stored before")
        // A record written before S4 (the four keys only) decodes as level and timing.
        let decoded = try JSONDecoder().decode(RoomCorrectionMultiLaneDesign.self, from: levelData)
        XCTAssertEqual(decoded.correctionKind, .levelAndTiming)
        XCTAssertEqual(decoded, level)

        var timing = level
        timing.correctionKind = .timingOnly
        let timingData = try JSONEncoder().encode(timing)
        let timingObject = try XCTUnwrap(JSONSerialization.jsonObject(with: timingData) as? [String: Any])
        XCTAssertEqual(timingObject["correctionKind"] as? String, "timingOnly")
        XCTAssertEqual(try JSONDecoder().decode(RoomCorrectionMultiLaneDesign.self, from: timingData), timing)
    }

    // MARK: Post-apply check (note 7)

    func testPostApplyPassesATimingOnlyStageAndFailsOneWithAOneDBBump() throws {
        let grid = try timingOnlyGrid()
        for rate in Self.rates {
            let synth = try RoomCorrectionCore.synthesize(grid, sampleRate: rate, mode: .music50ms, kind: .timingOnly)
            let stage = RoomCorrectionLaneStage(laneMask: 1, taps: synth.taps)
            let pass = try RoomCorrectionTimingOnlyCheck.check(
                stage: stage, sampleRate: rate, declaredLatencyFrames: synth.declaredLatencyFrames, latencyMode: .music50ms)
            XCTAssertTrue(pass.passed, "\(rate): \(pass.reasons)")
            XCTAssertLessThanOrEqual(pass.rmsErrorDB, 0.25)

            // A 1 dB peaking bump at 1 kHz (RBJ, Q 2) on the same taps.
            let bumped = RoomCorrectionLaneStage(laneMask: 1, taps: peaking(synth.taps, hz: 1_000, gainDB: 1, q: 2, rate: rate))
            let fail = try RoomCorrectionTimingOnlyCheck.check(
                stage: bumped, sampleRate: rate, declaredLatencyFrames: synth.declaredLatencyFrames, latencyMode: .music50ms)
            XCTAssertFalse(fail.passed, "a 1 dB bump fails at \(rate)")
            XCTAssertTrue(fail.reasons.contains { $0.contains("changes the level") })
            XCTAssertEqual(fail.rmsErrorDB, 1, accuracy: 0.1)

            // Over budget and non-finite taps are named too.
            let late = try RoomCorrectionTimingOnlyCheck.check(
                stage: stage, sampleRate: rate, declaredLatencyFrames: synth.declaredLatencyFrames + UInt32(0.01 * rate),
                latencyMode: .music50ms)
            XCTAssertTrue(late.reasons.contains { $0.contains("budget") })
            if rate == 48_000 {
                var bad = synth.taps
                bad[10] = .nan
                let nonFinite = try RoomCorrectionTimingOnlyCheck.check(
                    stage: RoomCorrectionLaneStage(laneMask: 1, taps: bad), sampleRate: rate,
                    declaredLatencyFrames: synth.declaredLatencyFrames, latencyMode: .music50ms)
                XCTAssertTrue(nonFinite.reasons.contains { $0.contains("non-finite") })
                let video = try RoomCorrectionTimingOnlyCheck.check(
                    stage: stage, sampleRate: rate, declaredLatencyFrames: synth.declaredLatencyFrames, latencyMode: .video)
                XCTAssertFalse(video.passed, "a timing-only stage is never a video stage")
            }
        }
        // The level-and-timing check of the same zero-dB grid is unchanged (the kind defaults to level and timing).
        let synth = try RoomCorrectionCore.synthesize(grid, sampleRate: 48_000, mode: .music50ms, kind: .timingOnly)
        let check = try RoomCorrectionPredictionCheck.check(
            stage: RoomCorrectionLaneStage(laneMask: 1, taps: synth.taps), grid: grid, sampleRate: 48_000,
            declaredLatencyFrames: synth.declaredLatencyFrames, latencyMode: .music50ms, criteria: RoomCorrectionPostApplyCriteria())
        XCTAssertTrue(check.passed)
    }

    private func peaking(_ x: [Float], hz: Double, gainDB: Double, q: Double, rate: Double) -> [Float] {
        let a = pow(10, gainDB / 40), w0 = 2 * Double.pi * hz / rate, alpha = sin(w0) / (2 * q), c = cos(w0)
        let a0 = 1 + alpha / a
        let b0 = (1 + alpha * a) / a0, b1 = -2 * c / a0, b2 = (1 - alpha * a) / a0, a1 = -2 * c / a0, a2 = (1 - alpha / a) / a0
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        return x.map { v in
            let input = Double(v)
            let y = b0 * input + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = input; y2 = y1; y1 = y
            return Float(y)
        }
    }

    // MARK: Flag

    /// E38 S5 graduates the flag: listed, on by default, still switchable off.
    func testFlagIsListedAndGraduated() {
        XCTAssertTrue(FeatureFlag.all.contains(.timingOnlyCorrection))
        XCTAssertEqual(FeatureFlag.timingOnlyCorrection.id, "e38.timing-only-correction")
        XCTAssertEqual(FeatureFlag.timingOnlyCorrection.epic, "E38")
        XCTAssertTrue(FeatureFlag.timingOnlyCorrection.graduated)
        XCTAssertTrue(FeatureFlag.timingOnlyCorrection.resolvedDefault)
    }
}
