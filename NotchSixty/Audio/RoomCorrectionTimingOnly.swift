import Foundation

// E38 S4 (I2, design notes 3, 4 and 7): timing-only room correction, built dark behind `e38.timing-only-correction`
// (S5 wires it into the guided "Correct the room" step).
//
// A timing-only design is the multi-seat excess-phase correction of the mixed-phase design with the magnitude
// correction at exactly 0 dB (`N60_CORRECT_MODE_EXCESS_PHASE_ONLY`, correct ABI 10). The deployed filter is an
// all-pass FIR in the existing ROOM_FIR lanes; the user's EQ is not read or changed. Everything here is off-thread
// design maths and value types: it allocates, takes no locks and never runs on an audio thread. The engine never reads
// the flag; Swift publishes the resulting lane plan through the normal snapshot path.

/// What a room-correction design corrects. Stored with `RoomCorrectionMultiLaneDesign`; records without it are
/// `.levelAndTiming`.
enum RoomCorrectionCorrectionKind: String, Codable, CaseIterable, Sendable {
    /// Magnitude and excess phase (every design before E38 S4).
    case levelAndTiming
    /// Excess phase only: an all-pass that leaves the level, and so the user's EQ, in charge of tone.
    case timingOnly

    /// The core design and synthesis mode for a latency mode. Timing only needs a music (mixed-phase) budget: a video
    /// (minimum-phase) filter of a 0 dB grid would do nothing.
    func coreMode(for latencyMode: RoomCorrectionLatencyMode) throws -> UInt32 {
        switch self {
        case .levelAndTiming:
            return latencyMode.designMode
        case .timingOnly:
            guard latencyMode.isMixedPhase else { throw RoomCorrectionTimingOnlyError.needsMusic }
            return UInt32(N60_CORRECT_MODE_EXCESS_PHASE_ONLY)
        }
    }

    /// Whether a lane of a design of this kind is synthesised as timing only. Lanes the guided step composed with the
    /// Bass step's magnitude (Q11) carry a non-zero grid and stay level-and-timing lanes.
    func synthesisKind(for grid: RoomCorrectionGridDesign) -> RoomCorrectionCorrectionKind {
        self == .timingOnly && Self.isZeroDB(grid) ? .timingOnly : .levelAndTiming
    }

    /// A grid whose magnitude correction is exactly 0 dB at every point.
    static func isZeroDB(_ grid: RoomCorrectionGridDesign) -> Bool {
        !grid.correctionDB.isEmpty && grid.correctionDB.allSatisfy { $0 == 0 }
    }
}

/// Why a timing-only design cannot be applied. Apply fails with the reason and leaves the previous correction in place.
enum RoomCorrectionTimingOnlyError: Error, Equatable, LocalizedError {
    /// Timing only runs in Music with the 50 ms budget (Q13); never video.
    case needsMusic
    /// The design is not a timing-only design.
    case notTimingOnly
    /// The filter does not fit the 50 ms budget, or no stage can carry it, at this rate.
    case doesNotFit(sampleRate: Double)
    /// The synthesized filter at this rate is not an all-pass within 0.25 dB.
    case notAllPass(sampleRate: Double)
    /// Another synthesis failure at this rate.
    case synthesis(sampleRate: Double, status: Int32)
    /// E38 S5 (Q10): fewer than three included seats; one seat makes the coherence trivially 1.
    case needsThreeSeats(included: Int)
    /// E38 S5: no lane-plan path (no enabled speaker profile on the unified graph), so there are no room lanes to
    /// carry the all-pass. Timing only never falls back to the stereo minimum-phase filter.
    case needsRoomLanes

    var errorDescription: String? {
        switch self {
        case .needsMusic:
            return "Timing-only correction needs the Music listening mode (50 ms)."
        case .notTimingOnly:
            return "This design corrects level as well as timing."
        case .doesNotFit(let rate):
            return "The timing correction does not fit the 50 ms budget at \(Self.rateText(rate))."
        case .notAllPass(let rate):
            return "At \(Self.rateText(rate)) the timing correction would change the level by more than 0.25 dB."
        case .synthesis(let rate, let status):
            return "The timing correction failed at \(Self.rateText(rate)): \(String(cString: n60_correct_status_name(status)))."
        case .needsThreeSeats(let included):
            return "Timing-only correction needs at least three measured seats (\(included) measured). Measure more seats "
                + "or choose Level and timing."
        case .needsRoomLanes:
            return "Timing-only correction needs an enabled speaker profile on this output. Choose Level and timing instead."
        }
    }

    private static func rateText(_ rate: Double) -> String {
        let khz = rate / 1_000
        return khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz)
    }
}

/// The no-fallback rule of design note 4: a timing-only design is planned at every output rate in Music 50 ms, or
/// refused. It never yields a video (minimum-phase) plan.
enum RoomCorrectionTimingOnlyPlanner {
    /// The only latency budget timing only uses (Q13).
    static let latencyMode = RoomCorrectionLatencyMode.music50ms

    /// One plan per rate, or the first refusal. `plan` is the rate cache's `plan(for:sampleRate:)` in production;
    /// tests inject it.
    static func plans(
        for design: RoomCorrectionMultiLaneDesign, sampleRates: [Double],
        plan: (RoomCorrectionMultiLaneDesign, Double) throws -> RoomCorrectionLanePlan
    ) throws -> [RoomCorrectionLanePlan] {
        guard design.correctionKind == .timingOnly else { throw RoomCorrectionTimingOnlyError.notTimingOnly }
        guard design.latencyMode == latencyMode else { throw RoomCorrectionTimingOnlyError.needsMusic }
        var result: [RoomCorrectionLanePlan] = []
        for rate in sampleRates {
            let lanePlan: RoomCorrectionLanePlan
            do {
                lanePlan = try plan(design, rate)
            } catch RoomCorrectionLanePlanError.synthesis(let status) {
                switch status {
                case N60_CORRECT_ERR_NOT_ALLPASS: throw RoomCorrectionTimingOnlyError.notAllPass(sampleRate: rate)
                case N60_CORRECT_ERR_TOO_LONG, N60_CORRECT_ERR_SIZE: throw RoomCorrectionTimingOnlyError.doesNotFit(sampleRate: rate)
                default: throw RoomCorrectionTimingOnlyError.synthesis(sampleRate: rate, status: status)
                }
            } catch RoomCorrectionTimingOnlyError.needsMusic {
                throw RoomCorrectionTimingOnlyError.needsMusic
            }
            let budget = (latencyMode.budgetSeconds * rate).rounded()
            guard lanePlan.declaredLatencyFrames > 0, Double(lanePlan.declaredLatencyFrames) <= budget,
                  lanePlan.stages.allSatisfy({ fitsStage($0) }) else {
                throw RoomCorrectionTimingOnlyError.doesNotFit(sampleRate: rate)
            }
            result.append(lanePlan)
        }
        return result
    }

    /// The production plans: every rate through `cache`.
    static func plans(
        for design: RoomCorrectionMultiLaneDesign, sampleRates: [Double], cache: RoomCorrectionRateCache,
        firScheme: UInt32 = UnifiedGraphFIRScheme.current()
    ) throws -> [RoomCorrectionLanePlan] {
        try plans(for: design, sampleRates: sampleRates) { design, rate in
            try cache.plan(for: design, sampleRate: rate, firScheme: firScheme)
        }
    }

    private static func fitsStage(_ stage: RoomCorrectionLaneStage) -> Bool {
        guard let part = stage.twoBand else { return stage.taps.count <= Int(N60_CORRECT_STAGE_TAPS_LONG) }
        return stage.taps.count <= RoomCorrectionRateCache.maximumSingleBandTaps
            && part.lowTaps.count <= RoomCorrectionRateCache.maximumSingleBandTaps
    }
}

/// Design note 7: the post-apply prediction check of a timing-only stage, in place of agreement with a dB grid that is
/// all zero. Finite taps, a declared latency within the budget, the main tap within the latency, and a stage magnitude
/// within 0.25 dB of 0 dB over the correction range (20 Hz to 20 kHz, at most 0.45 fs) on the 1/48-octave grid.
enum RoomCorrectionTimingOnlyCheck {
    static let limitDB = N60_CORRECT_ALLPASS_LIMIT_DB
    static let lowHz = 20.0
    static let highHz = 20_000.0

    static func check(
        stage: RoomCorrectionLaneStage, sampleRate: Double, declaredLatencyFrames: UInt32,
        latencyMode: RoomCorrectionLatencyMode
    ) throws -> RoomCorrectionPredictionCheck {
        var reasons: [String] = []
        if !stage.taps.allSatisfy({ $0.isFinite }) || !(stage.twoBand?.lowTaps.allSatisfy { $0.isFinite } ?? true) {
            reasons.append("The filter contains non-finite taps.")
        }
        if !latencyMode.isMixedPhase || Double(declaredLatencyFrames) > latencyMode.budgetSeconds * sampleRate + 1 {
            reasons.append("The declared latency exceeds the \(latencyMode) budget.")
        }
        if stage.twoBand == nil, let peak = stage.taps.indices.max(by: { abs(stage.taps[$0]) < abs(stage.taps[$1]) }),
           Double(peak) > Double(declaredLatencyFrames) + 1 {
            reasons.append("The main tap sits after the declared latency.")
        }
        let top = min(highHz, 0.45 * sampleRate)
        let frequencies = try RoomCorrectionCore.gridFrequencies().filter { $0 >= lowHz && $0 <= top }
        let response = try RoomCorrectionCore.filterResponse(
            sampleRate: sampleRate, taps: stage.taps, twoBand: stage.twoBand, declaredLatencyFrames: declaredLatencyFrames,
            frequencies: frequencies)
        let worst = response.magnitudeDB.map { $0.isFinite ? abs($0) : .infinity }.max() ?? 0
        if !(worst <= limitDB) {
            reasons.append("The timing correction changes the level by \(String(format: "%.2f", worst)) dB.")
        }
        return RoomCorrectionPredictionCheck(passed: reasons.isEmpty, rmsErrorDB: worst, reasons: reasons)
    }
}
