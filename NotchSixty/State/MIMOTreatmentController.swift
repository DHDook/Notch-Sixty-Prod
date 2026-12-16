import Combine
import Foundation

/// E19 S8: one speaker or sub the treatment can use, as the engine's running layout names it.
struct MIMOTreatmentSourceInfo: Equatable, Sendable {
    var source: MultichannelCalibrationSource
    /// Graph lane: program lanes first, then sub lanes.
    var lane: Int
    var name: String
    /// E19 S9: for a routed speaker, the names of the ways that play in the default treatment range (design note 10); empty when unrouted.
    var inBandWays: [String] = []
}

/// What the Room Treatment screen's controller needs from the engine. `AudioIOEngine` conforms in
/// `AudioIOEngine+MIMOTreatmentHost.swift`; tests pass a fake. Nothing here arms by itself: `requestArm` is the one user action
/// and keeps its gates (`MIMOGraphTreatment`), and live treatment keeps `LiveTreatmentArm` and the written permit path.
@MainActor
protocol MIMOTreatmentHost: AnyObject {
    var treatment: MIMOGraphTreatment { get }
    var sampleRate: Double? { get }
    func treatmentContext() -> MIMOGraphTreatment.Context
    func treatmentSources() -> [MIMOTreatmentSourceInfo]
    /// The graph the stage will join (headroom model, chain digest); nil when audio is not running.
    func treatmentGraphConfiguration() -> UnifiedGraphConfiguration?
    /// Stages the design, live when the graph is running (a restage disarms; it never arms).
    func stageTreatment(_ stage: UnifiedGraphMIMOStage, configuration: UnifiedGraphConfiguration) throws
    func issueTreatmentPermit(
        verification: MIMOTreatmentVerificationResult?, acceptance: MIMORoomTreatmentHardwareAcceptance?,
        selfQualification: MIMOTreatmentSelfQualificationEvidence?
    ) -> Result<MIMOGraphTreatment.Permit, MIMOTreatmentPermitRefusal>
    /// E19 S12c-ui-b: the one-shot ticket for the treated measurement (SQ1 to SQ4 on the evidence). Never arms.
    func issueTreatmentProbeTicket(
        evidence: MIMOTreatmentSelfQualificationEvidence
    ) -> Result<MIMOTreatmentProbeTicket, MIMOTreatmentProbeRefusal>
    /// E19 S12c-ui-b (D14): re-validates a stored self-qualified permit against the current design and evidence.
    func restoreTreatmentPermit(
        _ record: MIMOTreatmentPersistedPermit, evidence: MIMOTreatmentSelfQualificationEvidence?
    ) -> MIMOTreatmentPermitRestore
    func requestTreatmentArm() async throws
    func disarmTreatment()
    /// E15 S4 (G8): disarms with a named reason so the record does not read as a user bypass (default: a user disarm).
    func disarmTreatment(reason: LiveTreatmentDisarmReason)
    /// The held stage readback; reading it resets nothing (E19 G27).
    func treatmentReadback() -> n60_mimo_readback?
    func hardwareAcceptance() -> MIMORoomTreatmentHardwareAcceptance?
    /// E19 S10: the active speaker routing (nil when unrouted). A routed session is designed per speaker, over its in-band ways.
    func treatmentRouting() -> SpeakerRoutingConfiguration?
    /// E19 S10 (G36): the raw per-way captures of the routed speakers, one per in-band way and seat.
    func treatmentWayCaptures() -> [MIMORoutedWayCapture]
    /// E19 S10b (G38): the user's support overrides by speaker, for the speaker list and the permit's class key.
    func setTreatmentSupportOverrides(_ overrides: [UUID: ClosedRange<Double>])
}

extension MIMOTreatmentHost {
    func disarmTreatment(reason: LiveTreatmentDisarmReason) { disarmTreatment() }
}

/// E19 S10b (G36): the production source and driver of per-way captures (the E24 seat flow). The controller asks it what is
/// missing, runs the way pass on the user's action and reads the stored captures for the routed design.
@MainActor
protocol TreatmentWayMeasuring: AnyObject {
    /// One line per missing (speaker, way, seat), by name; empty when the routed design has every capture.
    func missingWayNotes(overrides: [UUID: ClosedRange<Double>], excluded: Set<UUID>) -> [String]
    /// Plays and captures every missing in-band way; returns how many captures were stored. Playback stops for it.
    func measureMissingWays(overrides: [UUID: ClosedRange<Double>], excluded: Set<UUID>) async throws -> Int
    func wayCaptures() -> [MIMORoutedWayCapture]
    /// E24 S13: the dropout watch of the way pass, for its retake notice; nil when the measurer has none.
    var dropoutWatcher: MeasurementDropoutWatcher? { get }
}

extension TreatmentWayMeasuring {
    var dropoutWatcher: MeasurementDropoutWatcher? { nil }
}

extension MIMOTreatmentHost {
    func treatmentRouting() -> SpeakerRoutingConfiguration? { nil }
    func setTreatmentSupportOverrides(_ overrides: [UUID: ClosedRange<Double>]) {}
    func treatmentWayCaptures() -> [MIMORoutedWayCapture] { [] }
}

/// E19 S8: the Room Treatment screen's model. It turns the user's settings and the stored seat measurements into a design
/// request, runs the designer and the headroom checks, stages the result, shows the predicted decay per seat before and after,
/// asks for a permit (refusals shown by name) and forwards the Arm and Bypass buttons. Control plane, main actor.
@MainActor
final class MIMOTreatmentController: ObservableObject {
    struct SourceRow: Identifiable, Equatable {
        var id: Int { lane }
        let lane: Int
        let source: MultichannelCalibrationSource
        let name: String
        var included = true
        var supportLowHz = 25.0
        var supportHighHz = 150.0
        /// True once the user set the range; until then a design derives it from the captures' -10 dB point (G34).
        var supportEdited = false
        /// Ways of a routed speaker that receive the treatment delta; empty when unrouted. Other ways get exactly zero.
        var inBandWays: [String] = []
    }

    enum DecayTarget: Equatable {
        /// The room's 500 Hz to 1 kHz T30 clamped to 0.15 to 0.4 s (owner decision D2).
        case automatic
        case seconds(Double)
    }

    enum Phase: Equatable {
        case idle
        case designing
        case designed
        case failed(String)
    }

    struct SeatDecay: Identifiable, Equatable {
        var id: Int
        var name: String
        /// Median third-octave T30 (T20 when T30 is not reliable) from 25 to 160 Hz; nil when none was reliable.
        var beforeSeconds: Double?
        var afterSeconds: Double?
    }

    struct SourceReadout: Identifiable, Equatable {
        var id: Int
        var name: String
        var included: Bool
        /// The gain this source's output may add (dB), after the chain headroom budget.
        var headroomBudgetDB: Double?
        var designedPeakGainDB: Double?
        var designedThermalDB: Double?
        /// Live, since the stage was armed: worst delta over program power ratio (dB) and the peak delta (dBFS).
        var liveBoundRatioDB: Double?
        var livePeakDeltaDBFS: Double?
    }

    struct GateLine: Identifiable, Equatable {
        var id: String { name }
        var name: String
        var passed: Bool
    }

    static let tauRangeMilliseconds = 0.0...20.0
    static let decayRangeSeconds = 0.05...2.0

    @Published private(set) var rows: [SourceRow] = []
    @Published var tauMilliseconds = MIMOTreatmentRealisationLimits.recommendedTauSeconds * 1_000
    @Published var decayTarget: DecayTarget = .automatic
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var seatDecays: [SeatDecay] = []
    /// E12 S20: the decay after a repeat measurement of the treated room, per seat (empty until one exists).
    @Published private(set) var measuredSeatDecays: [SeatDecay] = []
    /// E12 S20: arm, disarm, guard trip and bypass in plain words, for the session event history.
    var onSessionEvent: (@MainActor (String) -> Void)?
    private var wasArmed = false
    private var bypassRequested = false
    @Published private(set) var readout: [SourceReadout] = []
    @Published private(set) var gates: [GateLine] = []
    @Published private(set) var designAdvice: [String] = []
    @Published private(set) var permitRefusals: [String] = []
    @Published private(set) var armMessage: String?
    @Published private(set) var designedDecaySeconds: Double?
    @Published private(set) var isArmed = false
    @Published private(set) var armStateLabel = "Off"
    /// E19 S10b (G39): outputs fed only by raw ROUTE entries; they get no treatment ("add as a speaker to include").
    @Published private(set) var matrixOnlyOutputs: [String] = []
    /// E19 S10b (G36): the driver captures a routed design still needs, one line each; empty when complete or unrouted.
    @Published private(set) var missingWayNotes: [String] = []
    @Published private(set) var wayMeasureStatus: String?
    @Published private(set) var isMeasuringWays = false

    private let host: MIMOTreatmentHost
    private let flags: FeatureFlags
    private let seatsProvider: () -> [MultichannelCalibrationSeat]
    private let baselineProvider: () -> [MultichannelCalibrationMeasurement]
    private let treatedProvider: () -> [MultichannelCalibrationMeasurement]
    private let wayMeasurer: TreatmentWayMeasuring?
    /// Routed designs: the per-speaker baseline the permit's spatial check reads (the sum of the way plants at each seat).
    private var routedBaseline: [MultichannelCalibrationMeasurement] = []
    private let limits: MIMOTreatmentRealisationLimits
    private let taps: Int
    private var designedSeatIDs: [UUID] = []
    private var designedSources: [MultichannelCalibrationSource] = []
    private var baselineLow: [[Float]] = []
    private var predictedLow: [[Float]] = []
    /// Sample rate of the decay analysis responses (the low rate times `analysisUpsample`).
    private var lowRate = 0.0
    private var analysisUpsample = 1
    private var designedBudgets: [Int: Double] = [:]
    /// Routed designs: graph lane of a speaker's source to its row in the stage (empty when unrouted).
    private var designedRoutedSlots: [Int: Int] = [:]
    private var designedPeaks: [Int: Double] = [:]
    private var designedThermal: [Int: Double] = [:]
    /// E19 S12c-ui-a (G48): what the last unrouted design left for the self-qualification evidence (nil when routed or not designed),
    /// the predicted decay it was judged on, and the evidence built from it. Evidence exists only with `e19.self-qualification` on.
    private var designRecord: MIMOTreatmentDesignRecord?
    private var predictedDecayResult: MIMOTreatmentVerificationResult?
    @Published private(set) var selfQualificationEvidence: MIMOTreatmentSelfQualificationEvidence?
    private var evidenceGeneration = 0
    /// E19 S12c-ui-b (D14): where a self-qualified permit is kept between launches (nil: not kept), and what happened to the one
    /// found at load.
    private let permitStore: MIMOTreatmentPermitStoring?
    /// E19 S12c-ui-b: the guided self-qualification flow, set by the app after construction (the flow needs this controller).
    var selfQualificationFlow: MIMOTreatmentSelfQualificationFlow?
    @Published private(set) var permitRestoreNote: String?
    /// The design's predicted treated response per designed seat at the low rate, summed over the sources (not upsampled).
    private var predictedTreatedLowRate: [[Float]] = []
    private var designedLowRateHz = 0.0
    private var calibrationObservation: AnyCancellable?

    init(
        host: MIMOTreatmentHost, flags: FeatureFlags,
        seats: @escaping () -> [MultichannelCalibrationSeat],
        baseline: @escaping () -> [MultichannelCalibrationMeasurement],
        treated: @escaping () -> [MultichannelCalibrationMeasurement] = { [] },
        wayMeasurer: TreatmentWayMeasuring? = nil,
        limits: MIMOTreatmentRealisationLimits = .standard, taps: Int = MIMOTreatmentRequest.defaultTaps,
        calibrationChanges: AnyPublisher<Void, Never>? = nil, permitStore: MIMOTreatmentPermitStoring? = nil
    ) {
        self.permitStore = permitStore
        self.wayMeasurer = wayMeasurer
        self.limits = limits
        self.taps = taps
        self.host = host
        self.flags = flags
        seatsProvider = seats
        baselineProvider = baseline
        treatedProvider = treated
        // G48: a seat, weight, include or baseline capture change moves the evidence digest, which voids a self-qualified permit.
        // Hopped to the next main-queue turn so the providers read the new values (a published property emits before it changes).
        calibrationObservation = calibrationChanges?.receive(on: DispatchQueue.main).sink { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.refreshSelfQualificationEvidence() }
        }
    }

    var isAvailable: Bool { flags.isEnabled(.mimoTreatment) }

    /// The note for a bass time target below 10 ms (E19 G14): recommends 15 ms.
    var shortTauNote: String? { MIMOTreatmentRealisationLimits.shortTauNote(tau: tauMilliseconds / 1_000) }

    var canDesign: Bool { isAvailable && phase != .designing && rows.contains { $0.included } }
    /// Arm and Bypass work only with a permit for the staged design; the gates then decide the arm itself.
    var permitHeld: Bool { host.treatment.permit != nil }
    var canArm: Bool { isAvailable && permitHeld && !isArmed }
    var canBypass: Bool { isAvailable && isArmed }

    // MARK: Settings

    /// Rebuilds the source list from the running layout, keeping the user's edits for sources that remain.
    func refreshSources() {
        let routing = host.treatmentRouting().flatMap { $0.enabled ? $0 : nil }
        let infos: [MIMOTreatmentSourceInfo]
        if routing != nil {
            // A routed speaker is measured per way, so its rows do not depend on per-source measurements (E19 S10b).
            infos = host.treatmentSources().filter { !$0.inBandWays.isEmpty }.sorted { $0.lane < $1.lane }
        } else {
            let measured = Set(baselineProvider().map(\.source))
            infos = host.treatmentSources().filter { measured.contains($0.source) }.sorted { $0.lane < $1.lane }
        }
        let old = Dictionary(uniqueKeysWithValues: rows.map { ($0.lane, $0) })
        rows = infos.map { info in
            if var existing = old[info.lane], existing.source == info.source {
                existing.inBandWays = info.inBandWays
                return existing
            }
            return SourceRow(lane: info.lane, source: info.source, name: info.name, inBandWays: info.inBandWays)
        }
        matrixOnlyOutputs = routing.map { routing in
            MIMORoutedTreatmentPlanner.matrixOnlyOutputs(of: routing).map {
                "Output \($0.channelIndex + 1) on \($0.deviceUID) is fed by routing entries only, so it gets no treatment. Add it as a speaker to include it."
            }
        } ?? []
        refreshMissingWays()
    }

    /// E19 S10b (G36, G38): the user's support edits and exclusions by speaker, as the planner and the permit's class key read them.
    private func routedSettings(_ routing: SpeakerRoutingConfiguration) -> (overrides: [UUID: ClosedRange<Double>], excluded: Set<UUID>) {
        let programLanes = host.treatmentSources().filter { if case .speaker = $0.source { return true } else { return false } }.count
        var overrides: [UUID: ClosedRange<Double>] = [:]
        var excluded: Set<UUID> = []
        for speaker in routing.speakers {
            let lane = speaker.source.kind == .program ? speaker.source.index : programLanes + speaker.source.index
            guard let row = rows.first(where: { $0.lane == lane }) else { continue }
            if !row.included { excluded.insert(speaker.id) }
            if (row.supportLowHz != 25 || row.supportHighHz != 150), row.supportHighHz > row.supportLowHz {
                overrides[speaker.id] = row.supportLowHz...row.supportHighHz
            }
        }
        return (overrides, excluded)
    }

    private func pushSupportOverrides() {
        guard let routing = host.treatmentRouting(), routing.enabled else { return }
        host.setTreatmentSupportOverrides(routedSettings(routing).overrides)
    }

    private func refreshMissingWays() {
        guard let routing = host.treatmentRouting(), routing.enabled, let wayMeasurer else { missingWayNotes = []; return }
        let settings = routedSettings(routing)
        missingWayNotes = wayMeasurer.missingWayNotes(overrides: settings.overrides, excluded: settings.excluded)
    }

    /// Plays and captures the drivers the routed design still needs, at every included seat (the user's action; playback stops
    /// for it). The design then reads the stored captures. Never arms anything.
    /// E24 S13: the way pass's dropout watch (retake notice and kept-with-warning text).
    var wayDropoutWatcher: MeasurementDropoutWatcher? { wayMeasurer?.dropoutWatcher }

    func measureWays() async {
        guard isAvailable, let wayMeasurer, let routing = host.treatmentRouting(), routing.enabled, !isMeasuringWays else { return }
        isMeasuringWays = true
        wayMeasureStatus = "Measuring drivers. Playback is stopped for the measurement; start it again before designing."
        let settings = routedSettings(routing)
        do {
            let count = try await wayMeasurer.measureMissingWays(overrides: settings.overrides, excluded: settings.excluded)
            wayMeasureStatus = "Stored \(count) driver capture\(count == 1 ? "" : "s"). Start audio processing, then design."
        } catch {
            wayMeasureStatus = Self.describe(error)
        }
        isMeasuringWays = false
        refreshMissingWays()
    }

    func setIncluded(_ included: Bool, lane: Int) {
        update(lane) { $0.included = included }
        refreshMissingWays()
    }
    func setSupport(lowHz: Double, highHz: Double, lane: Int) {
        update(lane) { $0.supportLowHz = lowHz; $0.supportHighHz = highHz; $0.supportEdited = true }
        pushSupportOverrides()
        refreshSources()
    }

    private func update(_ lane: Int, _ body: (inout SourceRow) -> Void) {
        guard let index = rows.firstIndex(where: { $0.lane == lane }) else { return }
        body(&rows[index])
    }

    func setTau(milliseconds: Double) {
        tauMilliseconds = min(max(milliseconds, Self.tauRangeMilliseconds.lowerBound), Self.tauRangeMilliseconds.upperBound)
    }

    // MARK: Design

    enum InputError: Error, Equatable, LocalizedError {
        case audioNotRunning
        case noSeats
        case noSources
        case sampleRateMismatch(measured: Double, engine: Double)
        case missingMeasurement(source: String, seat: String)
        case headroom(String)
        case plantModel(String)

        var errorDescription: String? {
            switch self {
            case .audioNotRunning: return "Start audio processing first: the design reads the output headroom from the running graph."
            case .noSeats: return "No included seat has measurements."
            case .noSources: return "Include at least one measured speaker or subwoofer."
            case .sampleRateMismatch(let measured, let engine):
                return String(format: "The seats were measured at %.1f kHz but audio runs at %.1f kHz. Re-measure at the running rate.", measured / 1_000, engine / 1_000)
            case .missingMeasurement(let source, let seat): return "\(source) has no measurement at \(seat)."
            case .headroom(let text): return text
            case .plantModel(let text): return "The downstream chain or program feed could not be built: \(text)"
            }
        }
    }

    /// The decay target as a T60 for the request: the owner's D2 default from the room, or the user's value.
    static func automaticDecaySeconds(baselineByIR: [[Float]], sampleRate: Double) -> Double {
        var values: [Double] = []
        for ir in baselineByIR {
            guard let bands = try? MeasurementCore.analyzeDecay(
                impulseResponse: ir, sampleRate: sampleRate, bandsPerOctave: 1, minCentreHz: 500, maxCentreHz: 1_000) else { continue }
            values += bands.filter { $0.flags & UInt32(N60_MEASURE_DECAY_FLAG_T30_RANGE) == 0 && $0.t30Seconds > 0 }.map(\.t30Seconds)
        }
        guard !values.isEmpty else { return 0.3 }
        let median = n60_mimo_upper_median(values, UInt64(values.count))
        return median.isNaN ? 0.3 : min(max(median, 0.15), 0.4)
    }

    func design() async {
        guard isAvailable else { phase = .failed(MIMORoomTreatmentCoreDesignError.featureOff.localizedDescription); return }
        // E39 S7: refused at design on a group that is not on one clock (checked again at arm).
        if let reason = host.treatmentContext().outputGroupClockRefusal { phase = .failed(reason); return }
        phase = .designing
        permitRefusals = []
        armMessage = nil
        do {
            try await runDesign()
            phase = .designed
        } catch {
            phase = .failed(Self.describe(error))
        }
        refreshReadout()
    }

    /// E29 S7: set under `e29.room-model`; throws `RoomModelAccessError` for an estimated or stale seat. Nil: no check.
    var roomModelGate: (([UUID]) throws -> Void)?

    private func runDesign() async throws {
        guard let configuration = host.treatmentGraphConfiguration(), let rate = host.sampleRate else { throw InputError.audioNotRunning }
        let seats = seatsProvider().filter { $0.included && $0.weight > 0 }
        // E29 S7 (`e29.room-model`): the plant is designed from measured seats only, never an estimate or a stale path.
        try roomModelGate?(seats.map(\.id))
        if let routing = host.treatmentRouting(), routing.enabled {
            try await runRoutedDesign(routing: routing, configuration: configuration, rate: rate, seats: seats)
            return
        }
        let measurements = baselineProvider()
        var active = rows
        guard !active.isEmpty else { throw InputError.noSources }
        guard !seats.isEmpty else { throw InputError.noSeats }
        if let off = measurements.first(where: { abs($0.sampleRate - rate) > 0.5 }) {
            throw InputError.sampleRateMismatch(measured: off.sampleRate, engine: rate)
        }
        // G33: the plant is the raw capture through the lane's known chain downstream of the stage, with the arrival onset
        // (G6); the prediction uses the real programme feed at the stage. G34: unedited ranges come from the -10 dB point.
        var raw: [[[Float]]] = []
        for row in active {
            var perSeat: [[Float]] = []
            for seat in seats {
                guard let found = measurements.last(where: { $0.seatID == seat.id && $0.source == row.source }),
                      !found.channel.impulseResponse.isEmpty
                else { throw InputError.missingMeasurement(source: row.name, seat: seat.name) }
                perSeat.append(found.channel.impulseResponse)
            }
            raw.append(perSeat)
        }
        let rowLanes = active.map(\.lane)
        let model: PlantModel
        do {
            model = try await Task.detached(priority: .userInitiated) {
                try Self.buildPlantModel(raw: raw, lanes: rowLanes, configuration: configuration, rate: rate)
            }.value
        } catch {
            throw InputError.plantModel(String(describing: error))
        }
        for (index, row) in active.enumerated() where !row.supportEdited {
            rows[index].supportLowHz = model.support[index].lowerBound
            rows[index].supportHighHz = model.support[index].upperBound
        }
        active = rows
        let floatPlants = model.plants
        var plants: [[MIMOTreatmentPlant?]] = []
        for (s, perSeat) in floatPlants.enumerated() {
            plants.append(perSeat.enumerated().map { MIMOTreatmentPlant(program: $1, injection: nil, arrivalSeconds: model.arrivals[s][$0]) })
        }
        let seatBaselines = (0..<seats.count).map { seat in Self.sum(floatPlants.map { $0[seat] }) }
        let decay: Double
        switch decayTarget {
        case .automatic: decay = Self.automaticDecaySeconds(baselineByIR: seatBaselines, sampleRate: rate)
        case .seconds(let seconds): decay = min(max(seconds, Self.decayRangeSeconds.lowerBound), Self.decayRangeSeconds.upperBound)
        }
        var request = MIMOTreatmentRequest(
            sampleRate: rate,
            sources: active.map {
                var spec = MIMOTreatmentSourceSpec()
                spec.excluded = !$0.included
                spec.supportLowHz = $0.supportLowHz
                spec.supportHighHz = $0.supportHighHz
                return spec
            },
            seats: seats.map { MIMOTreatmentSeatSpec(included: true, weight: $0.weight) }, plants: plants)
        request.tauSeconds = tauMilliseconds / 1_000
        request.decaySeconds = decay
        request.taps = taps
        let lanes = active.map(\.lane)
        let preBudget = request
        do {
            request = try await MIMOGraphHeadroom.budgetedRequest(request, configuration: configuration, sourceLanes: lanes)
        } catch let failure as MIMOGraphHeadroom.Failure {
            throw InputError.headroom(Self.describe(failure))
        }
        let designRequest = request
        let designLimits = limits
        let result = try await Task.detached(priority: .userInitiated) {
            try MIMORoomTreatmentCoreDesigner.designUnchecked(designRequest, limits: designLimits)
        }.value
        var stage = try UnifiedGraphMIMOStage(filters: result.filters, sourceLanes: lanes)
        stage.supportRangesHz = active.flatMap { [$0.supportLowHz, $0.supportHighHz] }
        do {
            try await MIMOGraphHeadroom.verifyDesignedStage(configuration: configuration, stage: stage)
        } catch let failure as MIMOGraphHeadroom.Failure {
            throw InputError.headroom(Self.describe(failure))
        }
        try host.stageTreatment(stage, configuration: configuration)

        designRecord = nil
        selfQualificationEvidence = nil
        designedDecaySeconds = decay
        designAdvice = result.summary.advice
        designedSeatIDs = seats.map(\.id)
        designedRoutedSlots = [:]
        routedBaseline = []
        designedSources = active.map(\.source)
        designedBudgets = Dictionary(uniqueKeysWithValues: zip(lanes, request.sources.map(\.gainLimitDB)))
        designedPeaks = Dictionary(uniqueKeysWithValues: zip(lanes, result.summary.peakGainDB))
        designedThermal = Dictionary(uniqueKeysWithValues: zip(lanes, result.summary.thermalDB))
        try await predict(seatPlants: floatPlants, filters: result.filters, seats: seats, rate: rate, feeds: model.feeds)
        await recordDesignForSelfQualification(
            active: active, request: preBudget, configuration: configuration, lanes: lanes, result: result, seats: seats,
            plants: floatPlants, feeds: model.feeds, rate: rate)
    }

    /// E19 S10: the routed design. The planner (design note 10) turns the way captures into the request, the stage carries the
    /// speaker table, and the headroom check runs on every injection lane. Never arms; a failure leaves the previous stage alone.
    private func runRoutedDesign(
        routing: SpeakerRoutingConfiguration, configuration: UnifiedGraphConfiguration, rate: Double, seats: [MultichannelCalibrationSeat]
    ) async throws {
        guard !seats.isEmpty else { throw InputError.noSeats }
        let infos = host.treatmentSources()
        let programLanes = infos.filter { if case .speaker = $0.source { return true } else { return false } }.count
        let subwoofers = infos.count - programLanes
        var settings = MIMORoutedTreatmentSettings()
        settings.tauSeconds = tauMilliseconds / 1_000
        settings.taps = taps
        let edits = routedSettings(routing)
        settings.excluded = edits.excluded
        settings.supportOverrides = edits.overrides
        host.setTreatmentSupportOverrides(edits.overrides)
        if settings.excluded.count == routing.speakers.count { throw InputError.noSources }
        var plan: MIMORoutedTreatmentPlan
        do {
            plan = try await MIMORoutedTreatmentPlanner.plan(
                routing: routing, sampleRate: rate, programLanes: programLanes, subwoofers: subwoofers, seats: seats,
                captures: wayMeasurer?.wayCaptures() ?? host.treatmentWayCaptures(), settings: settings)
        } catch let refusal as MIMORoutedTreatmentRefusal {
            throw InputError.headroom(refusal.localizedDescription)
        }
        // Zero plants stand in for excluded speakers so every source has a row in the prediction.
        var floatPlants: [[[Float]]] = []
        for source in plan.request.plants {
            floatPlants.append(source.map { $0?.program ?? [] })
        }
        let longest = floatPlants.flatMap { $0 }.map(\.count).max() ?? 1
        floatPlants = floatPlants.map { $0.map { $0.isEmpty ? [Float](repeating: 0, count: max(longest, 1)) : $0 } }
        let seatBaselines = (0..<seats.count).map { seat in Self.sum(floatPlants.map { $0[seat] }) }
        let decay: Double
        switch decayTarget {
        case .automatic: decay = Self.automaticDecaySeconds(baselineByIR: seatBaselines, sampleRate: rate)
        case .seconds(let seconds): decay = min(max(seconds, Self.decayRangeSeconds.lowerBound), Self.decayRangeSeconds.upperBound)
        }
        plan.request.decaySeconds = decay
        let designRequest = plan.request
        let designLimits = limits
        let result = try await Task.detached(priority: .userInitiated) {
            try MIMORoomTreatmentCoreDesigner.designUnchecked(designRequest, limits: designLimits)
        }.value
        let firstOutputLane = programLanes + subwoofers
        var stage = try UnifiedGraphMIMOStage(filters: result.filters, routed: UnifiedGraphMIMOStage.Routed.make(
            routing: routing, plan: plan, firstOutputLane: firstOutputLane))
        stage.supportRangesHz = plan.speakers.flatMap { [$0.supportLowHz, $0.supportHighHz] }
        do {
            try await MIMOGraphHeadroom.verifyDesignedStage(configuration: configuration, stage: stage)
        } catch let failure as MIMOGraphHeadroom.Failure {
            throw InputError.headroom(Self.describe(failure))
        }
        try host.stageTreatment(stage, configuration: configuration)

        let lanes = plan.speakers.map(\.lane)
        designRecord = nil
        selfQualificationEvidence = nil
        designedRoutedSlots = Dictionary(uniqueKeysWithValues: lanes.enumerated().map { ($0.element, $0.offset) })
        routedBaseline = Self.speakerBaseline(plan: plan, rows: rows, seats: seats, sampleRate: rate)
        designedDecaySeconds = decay
        designAdvice = result.summary.advice
        designedSeatIDs = seats.map(\.id)
        designedSources = rows.filter { row in lanes.contains(row.lane) }.map(\.source)
        designedBudgets = Dictionary(uniqueKeysWithValues: zip(lanes, plan.speakers.map(\.gainLimitDB)))
        designedPeaks = Dictionary(uniqueKeysWithValues: zip(lanes, result.summary.peakGainDB))
        designedThermal = Dictionary(uniqueKeysWithValues: zip(lanes, result.summary.thermalDB))
        // G46: each speaker carries its own programme feed at the stage (the compiled routing's source lanes), not an equal one.
        let feedLanes = plan.speakers.map(\.lane)
        let feeds: [[Float]]
        do {
            feeds = try await Task.detached(priority: .userInitiated) {
                try MIMOUnroutedPlantModel.upstreamFeeds(of: configuration, lanes: feedLanes)
            }.value
        } catch {
            throw InputError.plantModel(String(describing: error))
        }
        try await predict(seatPlants: floatPlants, filters: result.filters, seats: seats, rate: rate, feeds: feeds)
        recordRoutedDesignForSelfQualification(plan: plan, result: result, seats: seats, plants: floatPlants, feeds: feeds, rate: rate)
        await refreshSelfQualificationEvidence()
    }

    /// E19 S10b (G42): the per-speaker baseline of a routed design, the way plants of each included speaker summed at each seat.
    /// It stands in for the per-source measurements the unrouted permit path reads, keyed by the speaker's source.
    static func speakerBaseline(
        plan: MIMORoutedTreatmentPlan, rows: [SourceRow], seats: [MultichannelCalibrationSeat], sampleRate: Double
    ) -> [MultichannelCalibrationMeasurement] {
        var result: [MultichannelCalibrationMeasurement] = []
        for (slot, speaker) in plan.speakers.enumerated() where speaker.included {
            guard let row = rows.first(where: { $0.lane == speaker.lane }), plan.request.plants.indices.contains(slot) else { continue }
            for (index, seat) in seats.enumerated() {
                guard plan.request.plants[slot].indices.contains(index), let plant = plan.request.plants[slot][index] else { continue }
                result.append(MultichannelCalibrationMeasurement(
                    seatID: seat.id, source: row.source, sampleRate: sampleRate,
                    channel: RoomCorrectionChannelMeasurement(
                        capturedAt: Date(timeIntervalSince1970: 0), rawCapture: [], impulseResponse: plant.program,
                        transferFunction: transferFunction(of: plant.program, sampleRate: sampleRate),
                        quality: RoomCorrectionMeasurementQuality(sweepComplete: true))))
            }
        }
        return result
    }

    /// Magnitude of an impulse response on a log grid from 10 to 200 Hz (the verifier reads 20 to 150 Hz), by a direct sum with a
    /// rotating phasor, so a 384 kHz plant costs one multiply-add per sample and point. The spatial check needs this form (E19 S11).
    nonisolated static func transferFunction(of ir: [Float], sampleRate: Double, points: Int = 96) -> RoomCorrectionFrequencyResponse {
        // The maths is libn60core's (`n60_mimo_transfer_function`, mimo v5, E21 S15 part 3m).
        let count = max(points, 2)
        var frequencies = [Double](repeating: 0, count: count), magnitudes = [Double](repeating: 0, count: count)
        _ = ir.withUnsafeBufferPointer { x in
            frequencies.withUnsafeMutableBufferPointer { f in
                magnitudes.withUnsafeMutableBufferPointer {
                    n60_mimo_transfer_function(x.baseAddress, UInt64(x.count), sampleRate, UInt32(count), f.baseAddress, $0.baseAddress)
                }
            }
        }
        return RoomCorrectionFrequencyResponse(frequenciesHz: frequencies, magnitudeDB: magnitudes, phaseRadians: nil)
    }

    /// Low-rate baseline and predicted seat responses for the decay readout and the verifier.
    /// Everything the unrouted design reads from the graph and the captures, built off the main actor.
    struct PlantModel: Sendable {
        var plants: [[[Float]]]
        var arrivals: [[Double?]]
        var support: [ClosedRange<Double>]
        /// The programme's response at the stage per source, at the graph rate.
        var feeds: [[Float]]
    }

    nonisolated static func buildPlantModel(
        raw: [[[Float]]], lanes: [Int], configuration: UnifiedGraphConfiguration, rate: Double
    ) throws -> PlantModel {
        let feeds = try MIMOUnroutedPlantModel.upstreamFeeds(of: configuration, lanes: lanes)
        var plants: [[[Float]]] = []
        var arrivals: [[Double?]] = []
        var support: [ClosedRange<Double>] = []
        for (index, lane) in lanes.enumerated() {
            let chain = MIMOUnroutedPlantModel.downstreamChain(of: configuration, lane: lane)
            let through = raw[index].map { MIMOUnroutedPlantModel.convolve($0, chain) }
            plants.append(through)
            arrivals.append(through.map { MIMOUnroutedPlantModel.arrivalSeconds(of: $0, sampleRate: rate) })
            support.append(MIMOUnroutedPlantModel.defaultSupportHz(captures: raw[index], sampleRate: rate))
        }
        return PlantModel(plants: plants, arrivals: arrivals, support: support, feeds: feeds)
    }

    /// Per-source filters at the low rate: the stage adds E on top of the tau-delayed direct path, and each source's lane
    /// carries its own feed at the stage, so source s plays tau-delay of u_s plus the sum over r of E(s,r) through u_r. With
    /// `feeds` nil every source carries the same unit feed.
    nonisolated static func predictedFilters(filters: MIMOTreatmentFilterSet, feeds: [[Float]]?, rate: Double) throws -> (feed: [[Float]], treated: [[Float]]) {
        let unit: [Float] = [1]
        let low: [[Float]] = try (0..<filters.sourceCount).map { source in
            guard let feeds, source < feeds.count else { return unit }
            let decimated = MIMOUnroutedPlantModel.trimmed(try decimate(feeds[source], rate: rate))
            return Array(decimated.prefix(256))
        }
        return (low, try sourceFilters(filters: filters, lowFeeds: low, solo: nil, withDelta: true))
    }

    /// The low-rate filter of every source under the delta model (`n60_mimo_source_filters`, mimo v5): each active source plays its
    /// own feed delayed by tau, plus (with the delta) E(s, r) through the feed of every active r. `solo` nil makes every source
    /// active; otherwise only that one. `lowFeeds` holds one feed (at most 256 samples) per source.
    nonisolated static func sourceFilters(
        filters: MIMOTreatmentFilterSet, lowFeeds: [[Float]], solo: Int?, withDelta: Bool
    ) throws -> [[Float]] {
        let sources = filters.sourceCount
        let length = Int(n60_mimo_source_filter_length(UInt32(filters.tapCount), filters.tauSeconds, filters.lowRateHz))
        guard lowFeeds.count == sources, length > 0, filters.taps.count == sources * sources * filters.tapCount else { throw MIMORoomTreatmentCoreDesignError.core(N60_MIMO_ERR_ARGUMENT) }
        let flat = lowFeeds.flatMap { $0 }
        let lengths = lowFeeds.map { UInt32($0.count) }
        var out = [Float](repeating: 0, count: length * sources)
        let status = filters.taps.withUnsafeBufferPointer { delta in
            flat.withUnsafeBufferPointer { feeds in
                lengths.withUnsafeBufferPointer { counts in
                    out.withUnsafeMutableBufferPointer {
                        n60_mimo_source_filters(
                            delta.baseAddress, UInt32(sources), UInt32(filters.tapCount), filters.tauSeconds, filters.lowRateHz,
                            feeds.baseAddress, counts.baseAddress, Int32(solo ?? -1), withDelta ? 1 : 0, $0.baseAddress, UInt64($0.count))
                    }
                }
            }
        }
        guard status == N60_MIMO_OK else { throw MIMORoomTreatmentCoreDesignError.core(status) }
        return (0..<sources).map { Array(out[($0 * length)..<(($0 + 1) * length)]) }
    }

    private func predict(
        seatPlants: [[[Float]]], filters: MIMOTreatmentFilterSet, seats: [MultichannelCalibrationSeat], rate: Double, feeds: [[Float]]?
    ) async throws {
        let factor = Self.analysisFactor(lowRateHz: filters.lowRateHz)
        lowRate = filters.lowRateHz * Double(factor)
        analysisUpsample = factor
        let sources = filters.sourceCount
        let seatCount = seats.count
        let (base, predicted, rawPredicted) = try await Task.detached(priority: .userInitiated) { () throws -> ([[Float]], [[Float]], [[Float]]) in
            let (feed, perSource) = try Self.predictedFilters(filters: filters, feeds: feeds, rate: rate)
            var base: [[Float]] = []
            var predicted: [[Float]] = []
            var raw: [[Float]] = []
            for seat in 0..<seatCount {
                let lowPlants = try (0..<sources).map { try Self.decimate(seatPlants[$0][seat], rate: rate) }
                base.append(Self.upsample(try MeasurementCore.predictTreatedIR(plants: lowPlants, filters: feed), by: factor))
                let treated = try MeasurementCore.predictTreatedIR(plants: lowPlants, filters: perSource)
                raw.append(treated)
                predicted.append(Self.upsample(treated, by: factor))
            }
            return (base, predicted, raw)
        }.value
        baselineLow = base
        predictedLow = predicted
        predictedTreatedLowRate = rawPredicted
        designedLowRateHz = filters.lowRateHz
        let verified = MIMOTreatmentVerifier.verify(
            baseline: base, predicted: predicted, measured: nil, spatial: nil, sampleRate: lowRate)
        predictedDecayResult = verified
        seatDecays = seats.enumerated().map { index, seat in
            SeatDecay(
                id: index, name: seat.name, beforeSeconds: Self.median(verified.baselineBands[safe: index]),
                afterSeconds: Self.median(verified.predictedBands[safe: index]))
        }
    }

    // MARK: Self-qualification evidence (E19 S12c-ui-a, G48)

    /// Keeps what the evidence needs from an unrouted design: the hard-limit headroom budget of each output (read with the sources'
    /// own limits lifted, so it is the model's budget and not the design's cap), the predicted decay and the predicted spatial
    /// report. Then builds the evidence. Nothing here arms or issues anything. With `e19.self-qualification` off it does nothing.
    private func recordDesignForSelfQualification(
        active: [SourceRow], request: MIMOTreatmentRequest, configuration: UnifiedGraphConfiguration, lanes: [Int],
        result: MIMOTreatmentDesignResult, seats: [MultichannelCalibrationSeat], plants: [[[Float]]], feeds: [[Float]], rate: Double
    ) async {
        guard flags.isEnabled(.selfQualification) else { return }
        var lifted = request
        for index in lifted.sources.indices { lifted.sources[index].gainLimitDB = 1_000 }
        var budgets = [Double](repeating: MIMOTreatmentDesignRecord.unboundedBudgetDB, count: active.count)
        if let model = try? await MIMOGraphHeadroom.budgetedRequest(lifted, configuration: configuration, sourceLanes: lanes) {
            budgets = model.sources.map { $0.gainLimitDB >= MIMOTreatmentDesignRecord.unboundedBudgetDB ? MIMOTreatmentDesignRecord.unboundedBudgetDB : $0.gainLimitDB }
        }
        let filters = result.filters
        let included = active.map(\.included)
        let sources = active.map(\.source)
        let spatial = try? await Task.detached(priority: .userInitiated) {
            try MIMOTreatmentSelfQualificationEvidenceBuilder.predictedSpatialReport(
                plants: plants, filters: filters, feeds: feeds, included: included, sources: sources, seats: seats, sampleRate: rate)
        }.value
        designRecord = MIMOTreatmentDesignRecord(
            filters: filters, sources: sources, included: included, headroomBudgetDB: budgets,
            peakGainDB: result.summary.peakGainDB, thermalDB: result.summary.thermalDB,
            excursionLimitHz: active.map { $0.supportEdited ? nil : $0.supportLowHz },
            supportLowHz: active.map(\.supportLowHz), supportHighHz: active.map(\.supportHighHz),
            predictedDecay: predictedDecayResult, predictedSpatial: spatial)
        await refreshSelfQualificationEvidence()
    }

    /// G66: what a finished routed design leaves for the evidence. The unit is the speaker (its in-band ways are summed in the plant),
    /// the budget is the lowest of its ways' budgets (ceiling, trim allowance and way chain, from the planner) and the excursion
    /// limit is the planner's corner (the highest of the way high-pass and the measured -10 dB point; none means not measured).
    private func recordRoutedDesignForSelfQualification(
        plan: MIMORoutedTreatmentPlan, result: MIMOTreatmentDesignResult, seats: [MultichannelCalibrationSeat],
        plants: [[[Float]]], feeds: [[Float]], rate: Double
    ) {
        guard flags.isEnabled(.selfQualification) else { return }
        let sources = plan.speakers.compactMap { speaker in rows.first { $0.lane == speaker.lane }?.source }
        guard sources.count == plan.speakers.count else { return }
        let included = plan.speakers.map(\.included)
        let filters = result.filters
        let spatial = try? MIMOTreatmentSelfQualificationEvidenceBuilder.predictedSpatialReport(
            plants: plants, filters: filters, feeds: feeds, included: included, sources: sources, seats: seats, sampleRate: rate)
        designRecord = MIMOTreatmentDesignRecord(
            filters: filters, sources: sources, included: included,
            headroomBudgetDB: plan.speakers.map { $0.wayBudgetsDB.min() ?? MIMOTreatmentDesignRecord.unboundedBudgetDB },
            peakGainDB: result.summary.peakGainDB, thermalDB: result.summary.thermalDB,
            excursionLimitHz: plan.speakers.map { $0.excursionCornerHz > 0 ? $0.excursionCornerHz : nil },
            supportLowHz: plan.speakers.map(\.supportLowHz), supportHighHz: plan.speakers.map(\.supportHighHz),
            predictedDecay: predictedDecayResult, predictedSpatial: spatial, routed: true)
    }

    /// Rebuilds the evidence from the current seats and baseline captures and hands it to the permit state, whose digest then
    /// moves if anything the permit binds changed. Called after a design and whenever the seats or captures change (G48).
    /// `probeResult` is never set here: the permit path reads it only from a completed probe (G49).
    func refreshSelfQualificationEvidence() async {
        evidenceGeneration += 1
        let generation = evidenceGeneration
        guard flags.isEnabled(.selfQualification), isAvailable, let record = designRecord,
              let rate = host.sampleRate, host.treatment.stage != nil else {
            if selfQualificationEvidence != nil || flags.isEnabled(.selfQualification) {
                selfQualificationEvidence = nil
                if flags.isEnabled(.selfQualification) { host.treatment.updateSelfQualificationEvidence(nil) }
            }
            return
        }
        let seats = seatsProvider()
        let baselines = record.routed ? routedBaseline : baselineProvider()
        let context = host.treatmentContext()
        let actuators = host.treatmentGraphConfiguration()?.ancActuators != nil
        let evidence = await Task.detached(priority: .userInitiated) {
            MIMOTreatmentSelfQualificationEvidenceBuilder.build(
                sampleRate: rate, seats: seats, baselines: baselines, design: record, laneCount: context.laneCount,
                protectedLaneCount: context.hardLimitPresent ? context.laneCount : 0, quietZoneActuatorPresent: actuators)
        }.value
        // A newer refresh, or a new design, started while this one ran: its result wins.
        guard generation == evidenceGeneration else { return }
        selfQualificationEvidence = evidence
        host.treatment.updateSelfQualificationEvidence(evidence)
        restoreStoredPermitIfValid()
    }

    /// D14: after the evidence is rebuilt for a staged design, a stored self-qualified permit is re-validated; if it still
    /// matches it is held again, otherwise it is dropped and removed from the store. Never arms.
    private func restoreStoredPermitIfValid() {
        guard let store = permitStore, !permitHeld, let record = store.load() else { return }
        switch host.restoreTreatmentPermit(record, evidence: selfQualificationEvidence) {
        case .restored:
            permitRestoreNote = "A saved approval for this setup was restored. Treatment stays off until you arm it."
        case .dropped(let why):
            store.clear()
            permitRestoreNote = "A saved approval was removed: \(why)"
        }
        refreshReadout()
    }

    /// The evidence a permit request carries. Its probe result is the engine's own `lastProbeResult` and nothing else (G49): the
    /// builder never sets one, and a result from another design fails the fingerprint check in `issuePermit`.
    var permitEvidence: MIMOTreatmentSelfQualificationEvidence? {
        guard var evidence = selfQualificationEvidence else { return nil }
        evidence.probeResult = host.treatment.lastProbeResult
        return evidence
    }

    /// The reference responses the probe judges the treated measurement against, per seat at the design's low rate: the E24
    /// baseline summed over the designed sources and the design's predicted treated response. Nil before a design.
    func probeReference() -> (baseline: [UUID: [Float]], predicted: [UUID: [Float]], lowRateHz: Double)? {
        guard designedLowRateHz > 0, predictedTreatedLowRate.count == designedSeatIDs.count, let rate = host.sampleRate,
              let record = designRecord else { return nil }
        let treated = record.sources.indices.filter { record.included[$0] }.map { record.sources[$0] }
        let measurements = designedRoutedSlots.isEmpty ? baselineProvider() : routedBaseline
        var baseline: [UUID: [Float]] = [:], predicted: [UUID: [Float]] = [:]
        for (index, seat) in designedSeatIDs.enumerated() {
            let sum = Self.sum(treated.compactMap { source in
                measurements.last { $0.seatID == seat && $0.source == source }?.channel.impulseResponse
            })
            guard !sum.isEmpty, let low = try? Self.decimate(sum, rate: rate) else { return nil }
            baseline[seat] = low
            predicted[seat] = predictedTreatedLowRate[index]
        }
        return (baseline, predicted, designedLowRateHz)
    }

    // MARK: Permit and arming

    /// Verifies the staged design (predicted decay, the treated repeat measurement when one exists, the seat-to-seat
    /// criteria) and asks the engine for a permit. Every refusal is listed by name; nothing arms.
    func requestPermit() {
        permitRefusals = []
        armMessage = nil
        guard host.treatment.stage != nil else { permitRefusals = [MIMOTreatmentPermitRefusal.noStagedDesign.reason]; return }
        let treated = treatedProvider()
        var measuredLow: [[Float]]?
        var spatial: MIMORoomTreatmentVerificationReport?
        if !treated.isEmpty, let rate = host.sampleRate {
            let seats = seatsProvider().filter { designedSeatIDs.contains($0.id) }
            let ordered = designedSeatIDs.compactMap { id in seats.first { $0.id == id } }
            let summed = ordered.map { seat in
                Self.sum(designedSources.compactMap { source in
                    treated.last { $0.seatID == seat.id && $0.source == source }?.channel.impulseResponse
                })
            }
            if summed.allSatisfy({ !$0.isEmpty }), let low = try? summed.map({ Self.upsample(try Self.decimate($0, rate: rate), by: analysisUpsample) }) {
                measuredLow = low
                spatial = try? MIMORoomTreatmentVerifier().verify(
                    sources: designedSources, seats: ordered,
                    baselineMeasurements: designedRoutedSlots.isEmpty ? baselineProvider() : routedBaseline,
                    treatedMeasurements: treated, sampleRate: rate)
            }
        }
        let verification = MIMOTreatmentVerifier.verify(
            baseline: baselineLow, predicted: predictedLow, measured: measuredLow, spatial: spatial, sampleRate: lowRate)
        measuredSeatDecays = (verification.measuredBands ?? []).enumerated().map { index, bands in
            SeatDecay(
                id: index, name: seatDecays[safe: index]?.name ?? "Seat \(index + 1)",
                beforeSeconds: Self.median(verification.baselineBands[safe: index]), afterSeconds: Self.median(bands))
        }
        switch host.issueTreatmentPermit(
            verification: verification, acceptance: host.hardwareAcceptance(),
            selfQualification: flags.isEnabled(.selfQualification) ? permitEvidence : nil) {
        case .failure(let refusal):
            switch refusal {
            case .verificationFailed(let failures): permitRefusals = failures.map(\.reason)
            default: permitRefusals = [refusal.reason]
            }
        case .success:
            permitRestoreNote = nil
            if let record = host.treatment.persistedRecord() { permitStore?.save(record) }
        }
        refreshReadout()
    }

    func arm() async {
        armMessage = nil
        do { try await host.requestTreatmentArm() } catch { armMessage = Self.describe(error) }
        refreshReadout()
    }

    /// E15 S4 (G8): an output switch disarms Room Treatment with `.outputFollowed`, not as a user bypass.
    func disarmForOutputFollow() {
        host.disarmTreatment(reason: .outputFollowed)
        refreshReadout()
    }

    /// E23 S7b: a processing overload disarms Room Treatment with `.processingOverload` before any stage is shed. Never arms.
    func disarmForOverload() {
        host.disarmTreatment(reason: .processingOverload)
        refreshReadout()
    }

    /// E23 S7b: the arm switch itself (no readout refresh), read once a second by the overload step-down.
    var isTreatmentArmedNow: Bool { host.treatment.arm.isArmed }

    func bypass() {
        bypassRequested = true
        host.disarmTreatment()
        refreshReadout()
    }

    // MARK: Readout

    func refreshReadout() {
        let context = host.treatmentContext()
        let treatment = host.treatment
        isArmed = treatment.isArmed
        if isArmed != wasArmed {
            wasArmed = isArmed
            if isArmed {
                bypassRequested = false
                onSessionEvent?("Room Treatment armed.")
            } else if bypassRequested || treatment.arm.lastDisarmReason == .user {
                bypassRequested = false
                onSessionEvent?("You bypassed Room Treatment.")
            } else if let reason = treatment.arm.lastDisarmReason {
                onSessionEvent?("Room Treatment turned off: \(SafetyFlightRecorder.explanation(for: reason))")
            } else {
                onSessionEvent?("Room Treatment turned off.")
            }
        }
        let readback = host.treatmentReadback()
        armStateLabel = Self.stateLabel(readback: readback, armed: treatment.isArmed)
        gates = [
            GateLine(name: "Audio running", passed: context.engineRunning),
            GateLine(name: "Design staged on the graph", passed: context.stageAttached),
            GateLine(name: "Output hard limit present", passed: context.hardLimitPresent),
            GateLine(name: "Engine lease held", passed: context.engineLeaseHeld),
            GateLine(name: "Not in video latency mode", passed: !context.videoLatencyMode),
            GateLine(name: "Permit valid for this design", passed: treatment.permit != nil && treatment.gateFailure(context) != .fingerprintMismatch),
        ]
        let ratios = readback?.boundRatios
        let peaks = readback?.deltaPeaks
        let live = (readback?.state ?? 0) != 0
        func db(_ value: Float?, _ power: Bool) -> Double? {
            guard live, let value, value > 0 else { return nil }
            return power ? n60_measure_power_to_db(Double(value)) : n60_measure_gain_to_db(Double(value))
        }
        readout = rows.map { row in
            let slot = designedRoutedSlots[row.lane] ?? treatment.stage?.sourceLanes.firstIndex(of: row.lane)
            return SourceReadout(
                id: row.lane, name: row.name, included: row.included, headroomBudgetDB: designedBudgets[row.lane],
                designedPeakGainDB: designedPeaks[row.lane], designedThermalDB: designedThermal[row.lane],
                liveBoundRatioDB: slot.flatMap { db(ratios?[safe: $0], true) },
                livePeakDeltaDBFS: slot.flatMap { db(peaks?[safe: $0], false) })
        }
        if let lastRefusal = treatment.lastRefusal, armMessage == nil, !treatment.isArmed { armMessage = lastRefusal.localizedDescription }
    }

    static func stateLabel(readback: n60_mimo_readback?, armed: Bool) -> String {
        if let readback {
            if readback.faultLatched != 0 { return readback.faultReason == 2 ? "Fault: thermal budget" : "Fault: delta bound" }
            switch readback.state {
            case 1: return "Fading in"
            case 2: return "Armed"
            case 3: return "Fading out"
            default: break
            }
        }
        return armed ? "Armed" : "Off"
    }

    // MARK: Helpers

    static func describe(_ error: Error) -> String {
        if let failure = error as? MIMOGraphHeadroom.Failure { return describe(failure) }
        if let local = error as? LocalizedError, let text = local.errorDescription { return text }
        return String(describing: error)
    }

    static func describe(_ failure: MIMOGraphHeadroom.Failure) -> String {
        switch failure {
        case .chainNotBounded(let source, let stages):
            return "Output \(source + 1) has a stage whose peak gain cannot be bounded (\(stages.joined(separator: ", "))); the treatment cannot be sized for it."
        case .overBudget(let source, let needed):
            return String(format: "Output %d needs %.1f dB of output trim for this design, more than the allowance. Lower the support range or raise the output headroom.", source + 1, needed)
        case .graph(let text): return "The audio graph refused the treatment stage: \(text)"
        }
    }

    /// The decay analyser needs at least 8 kHz; the low rate is 2.7 to 3 kHz for the 44.1/48 families, so the bass
    /// responses are interpolated by the smallest integer that reaches it (the band of interest is far below the low rate).
    nonisolated static func analysisFactor(lowRateHz: Double) -> Int { Int(n60_mimo_analysis_factor(lowRateHz)) }

    /// Linear interpolation by `factor` (`n60_mimo_upsample_linear`, mimo v5).
    nonisolated static func upsample(_ input: [Float], by factor: Int) -> [Float] {
        guard factor > 1, input.count > 1 else { return input }
        var out = [Float](repeating: 0, count: (input.count - 1) * factor + 1)
        let written = input.withUnsafeBufferPointer { x in
            out.withUnsafeMutableBufferPointer {
                n60_mimo_upsample_linear(x.baseAddress, UInt64(x.count), UInt32(factor), $0.baseAddress, UInt64($0.count))
            }
        }
        return written == UInt64(out.count) ? out : input
    }

    /// The sample-wise sum of responses of any lengths (`n60_mimo_accumulate`).
    nonisolated static func sum(_ responses: [[Float]]) -> [Float] {
        let length = responses.map(\.count).max() ?? 0
        var out = [Float](repeating: 0, count: length)
        out.withUnsafeMutableBufferPointer { acc in
            for response in responses {
                response.withUnsafeBufferPointer { n60_mimo_accumulate(acc.baseAddress, $0.baseAddress, UInt64($0.count)) }
            }
        }
        return out
    }

    nonisolated static func decimate(_ input: [Float], rate: Double) throws -> [Float] {
        let (factor, _) = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
        var out = [Float](repeating: 0, count: input.count / factor + 2)
        var written: UInt64 = 0
        let status = input.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer {
                n60_mimo_decimate(rate, source.baseAddress, UInt64(source.count), $0.baseAddress, UInt64($0.count), &written)
            }
        }
        guard status == N60_MIMO_OK else { throw MIMORoomTreatmentCoreDesignError.core(status) }
        return Array(out.prefix(Int(written)))
    }

    private static func median(_ bands: [MIMOTreatmentDecayBand]?) -> Double? {
        let values = (bands ?? []).compactMap(\.seconds)
        guard !values.isEmpty else { return nil }
        let median = n60_mimo_upper_median(values, UInt64(values.count))
        return median.isFinite ? median : nil
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
