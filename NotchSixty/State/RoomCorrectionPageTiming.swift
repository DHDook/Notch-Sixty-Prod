import Foundation

// E38 S6 (I3, design notes 2 and 3): timing correction on the Room Correction page, built dark behind
// `e38.page-timing-correction` (S7 adds the "Correct" picker and graduates it).
//
// The page's retained positions already keep each seat's impulse responses and direct arrivals. This file adds the
// design kind (level only, level and timing, timing only) and designs the two lane kinds from those seats with the
// guided step's core calls, then installs them through the existing `lanes` path. Everything here is off-thread design
// maths and value types: it allocates, takes no locks and never runs on an audio thread. The engine never reads the
// flag; Swift publishes the resulting lane plan through the normal snapshot path.

/// What a page design corrects. Stored on `RoomCorrectionDesign.kind`; a design without it is `.levelOnly`.
enum RoomCorrectionDesignKind: String, Codable, CaseIterable, Sendable {
    /// Today's minimum-phase design from the aggregate, installed as the stereo `filter`.
    case levelOnly
    /// Mixed-phase lanes in Music 50 ms (the guided step's design).
    case levelAndTiming
    /// Zero-dB all-pass lanes with the seats' excess phase (I2), Music 50 ms, never video.
    case timingOnly

    var isLaneKind: Bool { self != .levelOnly }

    /// The guided-step kind a lane design is made with.
    var correctionKind: RoomCorrectionCorrectionKind? {
        switch self {
        case .levelOnly: return nil
        case .levelAndTiming: return .levelAndTiming
        case .timingOnly: return .timingOnly
        }
    }

    var title: String {
        switch self {
        case .levelOnly: return "Level only"
        case .levelAndTiming: return "Level and timing"
        case .timingOnly: return "Timing only (keep my EQ)"
        }
    }
}

extension RoomCorrectionDesign {
    /// `kind`, with the designs stored before E38 S6 reading as level only.
    var effectiveKind: RoomCorrectionDesignKind { kind ?? .levelOnly }
}

/// Why a page lane design cannot be made or installed. The previous correction stays in place.
enum RoomCorrectionPageTimingError: Error, Equatable, LocalizedError {
    case needsRoomLanes
    case missingImpulseResponse(position: String)
    case missingArrival(position: String)
    case sampleRateMismatch(position: String)
    case layoutChanged
    case stale
    case doesNotFit(sampleRate: Double)
    case flagOff
    case checkedAtDeploy

    var errorDescription: String? {
        switch self {
        case .needsRoomLanes:
            return "Timing correction needs an enabled speaker profile on this output. Choose Level only instead."
        case .missingImpulseResponse(let name):
            return "Position \"\(name)\" has no stored impulse response, so only Level only is possible. "
                + "Measure it again to correct timing."
        case .missingArrival(let name):
            return "Position \"\(name)\" has no direct-arrival time, so only Level only is possible. "
                + "Measure it again to correct timing."
        case .sampleRateMismatch(let name):
            return "Position \"\(name)\" was measured at a different sample rate from the others."
        case .layoutChanged:
            return "The speaker layout changed since this design was made. Design the correction again."
        case .stale:
            return "The measurements changed since this design was made. Design the correction again."
        case .doesNotFit(let rate):
            let khz = rate / 1_000
            let text = khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz)
            return "The correction does not fit the 50 ms budget at \(text)."
        case .flagOff:
            return "Timing correction on this page is switched off."
        case .checkedAtDeploy:
            return "A timing design is checked when it is applied, not before."
        }
    }
}

/// The lane layout, output rates and plan source a page lane design is made and installed against. S7 builds it from
/// the selected output and speaker profile; tests inject it.
struct RoomCorrectionPageLaneEnvironment: Sendable {
    var frontLeftLane: Int?
    var frontRightLane: Int?
    var programLaneCount: Int
    var subwooferCount: Int
    /// Every rate the output exposes (the rate cache plans at each).
    var sampleRates: [Double]
    /// The rate cache's `plan(for:sampleRate:)` in production.
    var plan: @Sendable (RoomCorrectionMultiLaneDesign, Double) throws -> RoomCorrectionLanePlan

    init(
        frontLeftLane: Int?, frontRightLane: Int?, programLaneCount: Int, subwooferCount: Int, sampleRates: [Double],
        plan: @escaping @Sendable (RoomCorrectionMultiLaneDesign, Double) throws -> RoomCorrectionLanePlan
    ) {
        self.frontLeftLane = frontLeftLane
        self.frontRightLane = frontRightLane
        self.programLaneCount = programLaneCount
        self.subwooferCount = subwooferCount
        self.sampleRates = sampleRates
        self.plan = plan
    }

    /// From the unified graph's layout shape, as the guided step reads it.
    init(
        shape: UnifiedGraphLayoutShape, subwooferCount: Int, sampleRates: [Double],
        plan: @escaping @Sendable (RoomCorrectionMultiLaneDesign, Double) throws -> RoomCorrectionLanePlan
    ) {
        self.init(
            frontLeftLane: shape.frontLeft, frontRightLane: shape.frontRight, programLaneCount: shape.laneCount,
            subwooferCount: subwooferCount, sampleRates: sampleRates, plan: plan)
    }

    var laneCount: Int { programLaneCount + subwooferCount }

    /// The production environment: the enabled speaker profile on the selected output, its unified-graph lane shape
    /// and the output's rates (an output group's lanes and common rates, E39 S6b), planning through the engine's rate cache. Nil on the filter path (legacy kernel, no
    /// enabled profile, no front lane), so the page designs level only and says why. E38 S7 (G20).
    @MainActor
    static func current(profiles: ProductProfileController, engine: AudioIOEngine) -> RoomCorrectionPageLaneEnvironment? {
        guard let output = engine.measurementOutputDevice,
              let routePlan = (try? profiles.measurementLaneRoutePlan()) ?? nil,
              let shape = UnifiedGraphLayoutShape(roles: routePlan.programLayout.roles),
              shape.frontLeft != nil || shape.frontRight != nil else { return nil }
        let cache = engine.roomCorrectionRateCache
        let rates = engine.measurementCorrectionSampleRates
        return RoomCorrectionPageLaneEnvironment(
            shape: shape, subwooferCount: Int(routePlan.subwooferCount),
            sampleRates: rates.isEmpty ? [output.nominalSampleRate] : rates,
            plan: { design, rate in try cache.plan(for: design, sampleRate: rate) })
    }
}

/// The pure rules of the page's lane kinds.
enum RoomCorrectionPageTiming {
    /// Timing only needs this many included positions (Q10).
    static let minimumPositions = SystemSetupTimingOnly.minimumSeats

    /// The design's seats: included positions with weight, in project order.
    static func designPositions(_ positions: [RoomCorrectionMeasurementPosition]) -> [RoomCorrectionMeasurementPosition] {
        positions.filter { $0.included && $0.weight > 0 }
    }

    /// Why the positions cannot feed a lane design, or nil (note 2). A position without its impulse responses or
    /// arrivals allows level only.
    static func inputRefusal(_ positions: [RoomCorrectionMeasurementPosition]) -> RoomCorrectionPageTimingError? {
        let seats = designPositions(positions)
        for position in seats {
            for channel in [position.left, position.right] {
                guard !channel.impulseResponse.isEmpty else { return .missingImpulseResponse(position: position.name) }
                guard let arrival = channel.quality.directArrivalSeconds, arrival.isFinite, arrival >= 0 else {
                    return .missingArrival(position: position.name)
                }
            }
            if let first = seats.first, abs(position.sampleRate - first.sampleRate) >= 0.5 {
                return .sampleRateMismatch(position: position.name)
            }
        }
        return nil
    }

    /// Why `kind` cannot be designed from `positions`, or nil. Level only needs nothing beyond today's rules.
    static func refusal(
        kind: RoomCorrectionDesignKind, positions: [RoomCorrectionMeasurementPosition], hasLanes: Bool
    ) -> String? {
        guard kind.isLaneKind else { return nil }
        if !hasLanes { return RoomCorrectionPageTimingError.needsRoomLanes.errorDescription }
        if let error = inputRefusal(positions) { return error.errorDescription }
        // Q10 and the owner's G21 ruling (7 Dec 2026): both lane kinds need three included positions.
        return SystemSetupTimingOnly.seatRefusal(included: designPositions(positions).count)
    }

    /// The seats of one speaker's pass, ready for the core.
    static func seats(
        _ positions: [RoomCorrectionMeasurementPosition], pass: RoomCorrectionMeasurementPass
    ) -> [RoomCorrectionCore.SeatImpulseResponse] {
        designPositions(positions).map { position in
            let channel = pass == .left ? position.left : position.right
            return .init(
                samples: channel.impulseResponse,
                arrivalFrames: (channel.quality.directArrivalSeconds ?? 0) * position.sampleRate, weight: position.weight)
        }
    }

    /// The page's limits, smoothing and target mapped to the core's design parameters.
    static func options(
        _ parameters: RoomCorrectionDesignParameters, target: RoomCorrectionTargetCurve?
    ) -> RoomCorrectionCore.PageDesignOptions {
        .init(
            correctionLowHz: parameters.correctionLowHz, correctionHighHz: parameters.correctionHighHz,
            smoothingOctaves: parameters.smoothingOctaves, maximumBoostDB: parameters.maximumBoostDB,
            maximumCutDB: parameters.maximumCutDB, target: target?.points,
            strength: parameters.strength)
    }

    /// The post-apply check (note 3): the plan at every output rate. Timing only goes through the I2 planner and is
    /// refused when it does not fit; level and timing must fit Music 50 ms at every rate.
    static func check(_ install: RoomCorrectionLaneInstall, environment: RoomCorrectionPageLaneEnvironment) throws {
        let design = install.design
        if design.correctionKind == .timingOnly {
            _ = try RoomCorrectionTimingOnlyPlanner.plans(
                for: design, sampleRates: environment.sampleRates, plan: environment.plan)
            return
        }
        for rate in environment.sampleRates {
            let plan = try environment.plan(design, rate)
            guard RoomCorrectionLaneInstall.latencyFits(plan, mode: design.latencyMode) else {
                throw RoomCorrectionPageTimingError.doesNotFit(sampleRate: rate)
            }
        }
    }
}

extension RoomCorrectionProjectController {
    /// Designs `kind` from the retained positions and stores it as the selected design. Level only is `generateDesign`
    /// unchanged. A lane kind designs one grid per front lane over the positions' impulse responses (off the main
    /// actor), plans it at every output rate and stores the lanes with the design; deploy installs them.
    ///
    /// Level and timing falls back to level only with `laneDesignNotice` when the positions cannot feed it, the moving-mic
    /// source needs more sweep positions, or the plan does not fit Music 50 ms at every rate (Q22). Timing only never
    /// falls back: it throws the reason and nothing is stored (Q13).
    @discardableResult
    func generateKindDesign(
        kind requested: RoomCorrectionDesignKind,
        parameters rawParameters: RoomCorrectionDesignParameters,
        name: String = "Room Correction",
        createdAt: Date = Date()
    ) async throws -> RoomCorrectionDesign {
        let parameters = withProfileStrength(rawParameters)
        laneDesignNotice = nil
        let kind = pageTimingEnabled ? requested : .levelOnly
        let started = designInputsRevision
        guard kind.isLaneKind else {
            return try await generateDesignOffMain(parameters: parameters, name: name, createdAt: createdAt)
        }

        func fallback(_ reason: String) async throws -> RoomCorrectionDesign {
            // E10 S11: a fallback after the lanes were tried designs only what was asked for, never a project or
            // weights that changed meanwhile.
            guard !seatPresetsEnabled || started == designInputsRevision else {
                throw RoomCorrectionProjectControllerError.designInputsChanged
            }
            laneDesignNotice = "Level and timing was not possible, so this design corrects level only. \(reason)"
            return try await generateDesignOffMain(parameters: parameters, name: name, createdAt: createdAt)
        }
        func refuse(_ error: RoomCorrectionPageTimingError) async throws -> RoomCorrectionDesign {
            if kind == .levelAndTiming { return try await fallback(error.errorDescription ?? "") }
            throw error
        }

        let timingOnly = kind == .timingOnly
        guard let environment = laneEnvironment(),
              environment.frontLeftLane != nil || environment.frontRightLane != nil else {
            return try await refuse(.needsRoomLanes)
        }
        let project = try requiredProject()
        // E38 S23 (G89): the lanes are designed off the main actor, so they are stored only if the project and the
        // moving-mic source are still the ones read here.
        let revision = designInputsRevision
        let positions = try gatedPositions(project.measurements)
        let seats = RoomCorrectionPageTiming.designPositions(positions)
        if let error = RoomCorrectionPageTiming.inputRefusal(positions) { return try await refuse(error) }
        if seats.count < RoomCorrectionPageTiming.minimumPositions {
            let error = RoomCorrectionTimingOnlyError.needsThreeSeats(included: seats.count)
            if timingOnly { throw error }
            return try await fallback(error.errorDescription ?? "")
        }
        guard let target = project.target else { throw RoomCorrectionProjectControllerError.targetUnavailable }
        guard let rate = seats.first?.sampleRate else { throw RoomCorrectionProjectControllerError.aggregateUnavailable }

        // Q2: level and timing takes its magnitude from the moving-mic source above the split; timing only ignores it.
        let laneSource = timingOnly ? (use: nil, notice: nil) : laneDesignSource()
        if let use = laneSource.use,
           let reason = RoomCorrectionSourcePolicy.refusal(.mixedPhase, sweepPositions: seats.count, split: use.split) {
            return try await fallback(reason)
        }

        let mode = RoomCorrectionLatencyMode.defaultMusic
        let correctionKind: RoomCorrectionCorrectionKind = timingOnly ? .timingOnly : .levelAndTiming
        let options = timingOnly ? nil : RoomCorrectionPageTiming.options(parameters, target: target)
        let passes: [(RoomCorrectionMeasurementPass, Int?)] = [
            (.left, environment.frontLeftLane), (.right, environment.frontRightLane)
        ]
        var lanes: [RoomCorrectionLaneDesign] = []
        for (pass, lane) in passes {
            guard let lane else { continue }
            let laneSeats = RoomCorrectionPageTiming.seats(positions, pass: pass)
            let pair = laneSource.use.map { pass == .left ? $0.source.leftResponse : $0.source.rightResponse }
            let split = laneSource.use?.split
            let grid = try await offMain {
                if let pair, let split {
                    return try RoomCorrectionLaneSourceDesign.designGrid(
                        seats: laneSeats, sampleRate: rate, mode: mode, pair: pair, split: split, pageOptions: options).design
                }
                return try RoomCorrectionCore.designGrid(
                    seats: laneSeats, sampleRate: rate, mainSeat: 0, mode: mode, kind: correctionKind, pageOptions: options)
            }
            lanes.append(RoomCorrectionLaneDesign(lane: lane, grid: grid))
        }
        guard !lanes.isEmpty else { return try await refuse(.needsRoomLanes) }
        let laneDesign = RoomCorrectionMultiLaneDesign(
            latencyMode: mode, laneCount: environment.laneCount, lanes: lanes, correctionKind: correctionKind)
        let install = RoomCorrectionLaneInstall(
            name: timingOnly ? "Page \(SystemSetupTimingOnly.activeName)" : "Page \(target.name)", design: laneDesign,
            programLaneCount: environment.programLaneCount, subwooferCount: environment.subwooferCount)
        try install.validate()

        do {
            try await offMain {
                try RoomCorrectionPageTiming.check(install, environment: environment)
            }
        } catch {
            if timingOnly { throw error }
            return try await fallback(error.localizedDescription)
        }

        guard revision == designInputsRevision else { throw RoomCorrectionProjectControllerError.designInputsChanged }
        var updated = try requiredProject()
        let usedSource = laneSource.use?.source
        let design = RoomCorrectionDesign(
            name: name, createdAt: createdAt, sampleRate: rate, parameters: parameters, target: target,
            sourcePositions: seats.map { RoomCorrectionDesignSourcePosition(id: $0.id, weight: $0.weight) }
                + (usedSource.map { [RoomCorrectionDesignSourcePosition(id: $0.id, weight: 1)] } ?? []),
            effectiveCorrectionLowHz: parameters.correctionLowHz, effectiveCorrectionHighHz: parameters.correctionHighHz,
            filter: RoomCorrectionFilter(
                name: name, sampleRate: rate, leftTaps: [1], rightTaps: nil, declaredLatencyFrames: 0),
            predictedLeftResponse: nil, predictedRightResponse: nil, recommendedHeadroomDB: 0,
            algorithmVersion: Self.laneAlgorithmVersion, kind: kind, laneInstall: install,
            measurementContext: everydayEnabled ? measurementContextProvider() : nil)
        updated.designs.append(design)
        updated.selectedDesignID = design.id
        updated.modifiedAt = createdAt
        try persistAndPublish(updated)
        return design
    }

    static let laneAlgorithmVersion = "n60-page-lanes-1"

    /// Installs a lane design through the `lanes` path. The design must still match the positions and the speaker
    /// layout, and the plan is checked at every output rate again (cache hits in production); any refusal leaves the
    /// installed correction as it was.
    func deployLaneDesign(_ design: RoomCorrectionDesign) throws {
        guard pageTimingEnabled else { throw RoomCorrectionPageTimingError.flagOff }
        guard let install = design.laneInstall, design.effectiveKind.isLaneKind else {
            throw RoomCorrectionPageTimingError.checkedAtDeploy
        }
        guard let environment = laneEnvironment() else { throw RoomCorrectionPageTimingError.needsRoomLanes }
        guard environment.programLaneCount == install.programLaneCount,
              environment.subwooferCount == install.subwooferCount else {
            throw RoomCorrectionPageTimingError.layoutChanged
        }
        let current = try requiredProject()
        let seats = RoomCorrectionPageTiming.designPositions(try gatedPositions(current.measurements))
        let recorded = design.sourcePositions ?? []
        guard seats.allSatisfy({ seat in recorded.contains { $0.id == seat.id && $0.weight == seat.weight } }),
              recorded.count >= seats.count else {
            throw RoomCorrectionPageTimingError.stale
        }
        try RoomCorrectionPageTiming.check(install, environment: environment)
        let summary = try deploymentSummary(for: design)
        try profiles.replaceSelectedSystemRoomCorrection(
            RoomCorrectionConfiguration(enabled: true, lanes: install), calibrationSummary: summary)
        selectedDesignVerification = nil
        lastErrorDescription = nil
    }
}

/// What the page's "Correct" card shows for a design kind (note 4): the reason a kind is unavailable, the latency and
/// the group-delay curve. Pure functions so the card and its tests share them.
enum RoomCorrectionPageTimingPresentation {
    /// Every kind with the reason it is not available, or nil.
    static func availability(
        positions: [RoomCorrectionMeasurementPosition], hasLanes: Bool
    ) -> [(kind: RoomCorrectionDesignKind, reason: String?)] {
        RoomCorrectionDesignKind.allCases.map {
            ($0, RoomCorrectionPageTiming.refusal(kind: $0, positions: positions, hasLanes: hasLanes))
        }
    }

    /// Added latency of a lane design in milliseconds (its mode's budget, Music 50 ms); nil for level only.
    static func latencyMilliseconds(_ design: RoomCorrectionDesign) -> Double? {
        guard let install = design.laneInstall, design.effectiveKind.isLaneKind else { return nil }
        return install.design.latencyMode.budgetSeconds * 1_000
    }

    /// The mean group delay (ms, 20 Hz to the timing graph's top) of the lanes' phase correction. Nil without lanes.
    static func groupDelay(_ design: RoomCorrectionDesign) -> RoomCorrectionDiagnosticSeries? {
        guard let install = design.laneInstall, design.effectiveKind.isLaneKind,
              let frequencies = try? RoomCorrectionCore.gridFrequencies() else { return nil }
        let curves = install.design.lanes
            .map { SystemSetupTimingOnly.groupDelayMilliseconds(
                frequenciesHz: frequencies, phaseRadians: $0.grid.correctionPhaseRadians) }
            .filter { $0.count == frequencies.count }
        guard !curves.isEmpty else { return nil }
        let mean = MeasurementCore.columnMeans(curves)
        let band = frequencies.indices.filter { frequencies[$0] <= SystemSetupGraphBuilder.timingHighHz }
        return RoomCorrectionDiagnosticSeries(x: band.map { frequencies[$0] }, y: band.map { mean[$0] })
    }

    /// One line naming the installed correction's kind for the Overview, or nil for today's filter.
    static func installedKindLine(_ configuration: RoomCorrectionConfiguration) -> String? {
        guard let kind = configuration.lanes?.design.correctionKind else { return nil }
        switch kind {
        case .levelAndTiming: return "Corrects level and timing."
        case .timingOnly: return "Corrects timing only; your EQ is kept."
        }
    }
}
