import Combine
import Foundation

enum RoomCorrectionSpatialAggregationError: Error, Equatable, LocalizedError {
    case noIncludedPositions
    case zeroTotalWeight
    case invalidWeight(positionID: UUID)
    case sampleRateMismatch(positionID: UUID)
    case missingTransferFunction(positionID: UUID, pass: RoomCorrectionMeasurementPass)
    case incompatibleFrequencyGrid(positionID: UUID, pass: RoomCorrectionMeasurementPass)
    case invalidResponse(positionID: UUID, pass: RoomCorrectionMeasurementPass)

    var errorDescription: String? {
        switch self {
        case .noIncludedPositions:
            return "No room-measurement positions are included in the aggregate."
        case .zeroTotalWeight:
            return "Included room-measurement positions have zero total weight."
        case .invalidWeight(let positionID):
            return "Room-measurement position \(positionID.uuidString) has an invalid weight."
        case .sampleRateMismatch(let positionID):
            return "Room-measurement position \(positionID.uuidString) uses a different sample rate."
        case .missingTransferFunction(let positionID, let pass):
            return "Room-measurement position \(positionID.uuidString) has no \(pass.rawValue) transfer function."
        case .incompatibleFrequencyGrid(let positionID, let pass):
            return "Room-measurement position \(positionID.uuidString) has an incompatible \(pass.rawValue) frequency grid."
        case .invalidResponse(let positionID, let pass):
            return "Room-measurement position \(positionID.uuidString) has invalid \(pass.rawValue) response data."
        }
    }
}

/// Spatial aggregation deliberately works in the logarithmic magnitude domain.
/// Phase/timing remain attached to each seat measurement and are never averaged
/// as unrelated complex spectra across listening positions.
struct RoomCorrectionSpatialAggregator: Sendable {
    func aggregate(
        positions: [RoomCorrectionMeasurementPosition],
        generatedAt: Date = Date()
    ) throws -> RoomCorrectionAggregateResponse {
        let included = positions.filter(\.included)
        guard !included.isEmpty else {
            throw RoomCorrectionSpatialAggregationError.noIncludedPositions
        }

        for position in included {
            guard position.weight.isFinite, position.weight >= 0 else {
                throw RoomCorrectionSpatialAggregationError.invalidWeight(positionID: position.id)
            }
        }

        let contributors = included.filter { $0.weight > 0 }
        let totalWeight = contributors.reduce(0) { $0 + $1.weight }
        guard totalWeight.isFinite, totalWeight > 0 else {
            throw RoomCorrectionSpatialAggregationError.zeroTotalWeight
        }
        guard let referencePosition = contributors.first else {
            throw RoomCorrectionSpatialAggregationError.zeroTotalWeight
        }

        for position in contributors.dropFirst() {
            guard abs(position.sampleRate - referencePosition.sampleRate) < 0.5 else {
                throw RoomCorrectionSpatialAggregationError.sampleRateMismatch(positionID: position.id)
            }
        }

        let left = try aggregatePass(
            .left,
            contributors: contributors,
            totalWeight: totalWeight
        )
        let right = try aggregatePass(
            .right,
            contributors: contributors,
            totalWeight: totalWeight
        )

        return RoomCorrectionAggregateResponse(
            generatedAt: generatedAt,
            includedPositionIDs: included.map(\.id),
            leftResponse: left,
            rightResponse: right
        )
    }

    private func aggregatePass(
        _ pass: RoomCorrectionMeasurementPass,
        contributors: [RoomCorrectionMeasurementPosition],
        totalWeight: Double
    ) throws -> RoomCorrectionFrequencyResponse {
        guard let first = contributors.first else {
            throw RoomCorrectionSpatialAggregationError.zeroTotalWeight
        }
        let reference = try response(for: first, pass: pass)
        try validateResponse(reference, positionID: first.id, pass: pass)

        var weightedMagnitude = [Double](repeating: 0, count: reference.magnitudeDB.count)
        for position in contributors {
            let response = try response(for: position, pass: pass)
            try validateResponse(response, positionID: position.id, pass: pass)
            guard frequencyGridsMatch(reference.frequenciesHz, response.frequenciesHz) else {
                throw RoomCorrectionSpatialAggregationError.incompatibleFrequencyGrid(
                    positionID: position.id,
                    pass: pass
                )
            }
            let normalizedWeight = position.weight / totalWeight
            for index in weightedMagnitude.indices {
                weightedMagnitude[index] += response.magnitudeDB[index] * normalizedWeight
            }
        }

        return RoomCorrectionFrequencyResponse(
            frequenciesHz: reference.frequenciesHz,
            magnitudeDB: weightedMagnitude,
            phaseRadians: nil
        )
    }

    private func response(
        for position: RoomCorrectionMeasurementPosition,
        pass: RoomCorrectionMeasurementPass
    ) throws -> RoomCorrectionFrequencyResponse {
        let response: RoomCorrectionFrequencyResponse?
        switch pass {
        case .left: response = position.left.transferFunction
        case .right: response = position.right.transferFunction
        }
        guard let response else {
            throw RoomCorrectionSpatialAggregationError.missingTransferFunction(
                positionID: position.id,
                pass: pass
            )
        }
        return response
    }

    private func validateResponse(
        _ response: RoomCorrectionFrequencyResponse,
        positionID: UUID,
        pass: RoomCorrectionMeasurementPass
    ) throws {
        guard !response.frequenciesHz.isEmpty,
              response.frequenciesHz.count == response.magnitudeDB.count,
              response.frequenciesHz.allSatisfy({ $0.isFinite && $0 > 0 }),
              response.magnitudeDB.allSatisfy(\.isFinite) else {
            throw RoomCorrectionSpatialAggregationError.invalidResponse(
                positionID: positionID,
                pass: pass
            )
        }

        var previous = 0.0
        for frequency in response.frequenciesHz {
            guard frequency > previous else {
                throw RoomCorrectionSpatialAggregationError.invalidResponse(
                    positionID: positionID,
                    pass: pass
                )
            }
            previous = frequency
        }
    }

    private func frequencyGridsMatch(_ lhs: [Double], _ rhs: [Double]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            let tolerance = max(1.0e-6, abs(lhs[index]) * 1.0e-9)
            if abs(lhs[index] - rhs[index]) > tolerance { return false }
        }
        return true
    }
}

enum RoomCorrectionProjectControllerError: Error, Equatable, LocalizedError {
    case noSelectedPlaybackSystem
    case projectPlaybackSystemMismatch(expected: UUID, actual: UUID)
    case incompatibleSweepSettings
    case incompatibleMicrophone
    case analysisSampleRateMismatch(expected: Double, actual: Double)
    case invalidPositionName
    case invalidWeight(Double)
    case positionNotFound(UUID)
    case measurementAlreadyRetained
    case aggregateUnavailable
    case targetUnavailable
    case designNotFound(UUID)
    case measurementNotDesignable(positionID: UUID, pass: RoomCorrectionMeasurementPass)
    case noUsableMeasurementRange
    case designVerificationRequired
    case designVerificationRejected([String])
    /// E24 S11: the installed correction carries joint-bass grids on the subwoofer lanes, which this stereo filter would drop.
    case jointBassInstalled
    /// E38 S3: the moving-mic source cannot be used as it stands (stale, or refused by the source policy).
    case magnitudeSourceUnusable(String)
    /// E38 S22 (I9): the project changed while a design ran off the main actor, so its result was not stored.
    case designInputsChanged
    /// E30 G44: the correction was switched off, or a snapshot was restored, while a design was being checked.
    case correctionChangedMeanwhile

    var errorDescription: String? {
        switch self {
        case .noSelectedPlaybackSystem:
            return "Select a Playback System before saving room measurements."
        case .projectPlaybackSystemMismatch(let expected, let actual):
            return "Room-correction project belongs to Playback System \(actual.uuidString), not \(expected.uuidString)."
        case .incompatibleSweepSettings:
            return "This measurement used different sweep settings. Start a new room-correction project before combining it with these positions."
        case .incompatibleMicrophone:
            return "This measurement used a different microphone, input channel, or calibration curve. Start a new project before combining it with these positions."
        case .analysisSampleRateMismatch(let expected, let actual):
            return "Analyzed measurement rate \(actual) Hz does not match the project sweep rate \(expected) Hz."
        case .invalidPositionName:
            return "Listening-position name cannot be empty."
        case .invalidWeight(let weight):
            return "Listening-position weight \(weight) is invalid."
        case .positionNotFound(let id):
            return "Listening position \(id.uuidString) was not found."
        case .measurementAlreadyRetained:
            return "This analyzed measurement is already saved in the current project."
        case .aggregateUnavailable:
            return "Retain and include at least one weighted room measurement before previewing or designing correction."
        case .targetUnavailable:
            return "Choose or import a room-correction target before previewing or designing correction."
        case .designNotFound(let id):
            return "Room-correction design \(id.uuidString) was not found in the current project."
        case .measurementNotDesignable(let positionID, let pass):
            return "Room measurement \(positionID.uuidString) has insufficient \(pass.rawValue) quality for correction design. Re-measure or exclude that position."
        case .noUsableMeasurementRange:
            return "The included measurements do not share a usable frequency range for correction design."
        case .designVerificationRequired:
            return "Verify the selected room-correction design before deployment."
        case .magnitudeSourceUnusable(let reason):
            return reason
        case .designInputsChanged:
            return "The room-correction project changed while the design was being made, so it was not kept. Make the design again."
        case .correctionChangedMeanwhile:
            return "Room correction was switched off or a snapshot was restored while the design was being checked, so the design was not installed. Try again to use it."
        case .jointBassInstalled:
            return "Guided Setup installed joint bass grids on the subwoofers. Deploying this stereo filter would remove them. Use Revert in the Guided Setup bass step first, or run Guided Setup again."
        case .designVerificationRejected(let reasons):
            return "Room-correction verification blocked deployment: " + reasons.joined(separator: " ")
        }
    }
}

@MainActor
final class RoomCorrectionProjectController: ObservableObject {
    let profiles: ProductProfileController
    let store: RoomCorrectionProjectStore

    private let aggregator = RoomCorrectionSpatialAggregator()
    private let designVerifier = RoomCorrectionDesignPredictionVerifier()
    /// What `verifyOffMain` runs, on a detached task; a test replaces it to hold a verification (E10 G11).
    var verifyDesign: @Sendable (RoomCorrectionDesign, [RoomCorrectionMeasurementPosition]) throws
        -> RoomCorrectionDesignVerificationReport = {
        try RoomCorrectionDesignPredictionVerifier().verify(design: $0, positions: $1)
    }

    @Published private(set) var project: RoomCorrectionProject? {
        didSet {
            designInputsRevision &+= 1
            guard project?.id != oldValue?.id else { return }
            magnitudeSource = project.flatMap { try? store.loadMagnitudeSource(projectID: $0.id) }
        }
    }
    /// E38 S3 (note 10): the project's moving-mic pair, stored beside it; nil for "Sweep positions" only.
    @Published private(set) var magnitudeSource: RoomCorrectionMagnitudeSource? {
        didSet { designInputsRevision &+= 1 }
    }
    /// E38 S22 (I9): bumped on every project or moving-mic source change, so a design made off the main actor is
    /// committed only when the inputs it read are still the current ones.
    private(set) var designInputsRevision = 0
    /// E38 S22 (I9): designs and previews running off the main actor; the page disables its design buttons while > 0.
    @Published private(set) var designsInFlight = 0
    var isDesigning: Bool { designsInFlight > 0 }
    /// E38 S23 (I9, G86): prediction verifications running off the main actor (the selected design's, or one a deploy
    /// waits for); the page shows "Checking prediction" while one runs or the selected design's is queued.
    @Published private(set) var verificationsInFlight = 0
    var isVerifying: Bool { verificationsInFlight > 0 || pendingSelectedVerification != nil }
    /// E38 S23 (G86): verification reports kept by exactly what they checked (the design and the positions). A
    /// verification is a pure function of those two, so a hit is the report a fresh run would give.
    private var verificationMemo: [(inputs: VerificationInputs, report: RoomCorrectionDesignVerificationReport)] = []
    private static let verificationMemoCapacity = 4
    /// The inputs of the selected design's verification that is running off the main actor, if any.
    private var pendingSelectedVerification: (inputs: VerificationInputs, task: Task<Void, Never>)?
    /// The subwoofer split for the selected Playback System (bass management, or the routed sub way).
    var sourceSplit: () -> RoomCorrectionSourceSplit = { RoomCorrectionSourceSplit(frequencyHz: 200, hasSubwoofer: false) }
    /// The moving-mic entries' own gate (`MovingMicCaptureLauncher.isAvailable`); off keeps every design on sweeps.
    var magnitudeSourceAvailable: () -> Bool = { MovingMicCaptureLauncher.isAvailable }
    @Published var selectedDesignVerification:
        RoomCorrectionDesignVerificationReport?
    @Published private(set) var lastGeneratedTargetReport:
        IntelligentTargetGenerationReport?
    @Published var lastErrorDescription: String?
    /// E38 S6 (I3): the lane layout, output rates and plan source the page's lane kinds design and install against.
    /// Nil: no enabled speaker profile on the unified graph, so no lane kind. S7 sets it from the engine and profile.
    var laneEnvironment: () -> RoomCorrectionPageLaneEnvironment? = { nil }
    /// E38 S6: set from `e38.page-timing-correction`; tests switch it directly. Off designs level only, as before.
    var pageTimingEnabled = FeatureFlags().isEnabled(.pageTimingCorrection)
    /// E30 S2: set from `e30.everyday`; tests switch it directly. Off: designs ignore the playback system's strength.
    var everydayEnabled = FeatureFlags().isEnabled(.everyday)
    /// E30 S2: bumped by every strength change, so a re-synthesis that finishes late knows it was replaced.
    var strengthRevision = 0
    /// E10 S11: strength changes run one after another; these are the ones that wait.
    var strengthChangeRunning = false
    var strengthWaiters: [CheckedContinuation<Void, Never>] = []
    /// A raise from strength 0 that still has to switch the correction back on: only on the same visit to its Playback
    /// System (`systemSwitchRevision`) and while no Off switch was used since (`roomCorrectionOffCount`).
    struct StrengthResume: Equatable { var visit: Int, offCount: Int }
    var strengthResume: StrengthResume?
    /// One change of the strength, from the control to what plays.
    struct StrengthChange { let id = UUID(); var revision: Int, systemID: UUID, strength: Double, previous: Double, restores: Int }
    /// E10 S11: named seat weightings (`RoomCorrectionSeatPresets.swift`). A stored value so a test can set it.
    var seatPresetsEnabled = FeatureFlags().isEnabled(.seatPresets)
    /// True while a seat preset is designed or switched; a second action is refused.
    @Published var seatPresetInProgress = false
    /// The snapshot hash of each preset design already asked for (designs never change once stored).
    var seatPresetHashes: [UUID: String] = [:]
    /// E30 G41: what the saved snapshots name, and the watch on their list. Set by `connectSnapshots`.
    var snapshotCorrectionNames: () -> SnapshotCorrectionNames = { SnapshotCorrectionNames() }
    var snapshotListObservation: AnyCancellable?
    /// The selected system's project read from disk while the page holds none, with its file's date (main actor reads).
    var seatPresetStoredProject: (fileDate: Date, project: RoomCorrectionProject)?
    /// E30 S3: the live system's context, stamped on each new design while `e30.everyday` is on. Set by `ProductController`.
    var measurementContextProvider: () -> MeasurementContext? = { nil }
    /// E38 S6 (Q22): why the last design is level only although a lane kind was asked for, or nil.
    @Published var laneDesignNotice: String?

    init(
        profiles: ProductProfileController,
        store: RoomCorrectionProjectStore = RoomCorrectionProjectStore()
    ) {
        self.profiles = profiles
        self.store = store
        sourceSplit = { [weak profiles] in
            let state = profiles?.selectedSystemProfile?.state
            return RoomCorrectionSourceSplit.resolve(bassManagement: state?.bassManagement, routing: state?.speakerRouting)
        }
    }

    var selectedPlaybackSystemID: UUID? { profiles.selectedSystemProfileID }
    var selectedPlaybackSystemName: String { profiles.selectedSystemProfileName }

    var positions: [RoomCorrectionMeasurementPosition] {
        project?.measurements ?? []
    }

    /// The aggregate designs use: the moving-mic source joined to the sweep aggregate when it is selected.
    var aggregate: RoomCorrectionAggregateResponse? {
        guard let project else { return nil }
        return (try? combinedSource(in: project))?.combined.aggregate ?? project.aggregate
    }
    var target: RoomCorrectionTargetCurve? { project?.target }
    var designs: [RoomCorrectionDesign] { project?.designs ?? [] }
    var selectedDesign: RoomCorrectionDesign? {
        guard let project, let selectedDesignID = project.selectedDesignID else { return nil }
        return project.designs.first { $0.id == selectedDesignID }
    }

    var suggestedPositionName: String {
        Self.defaultPositionName(index: positions.count)
    }

    func startNewProject(now: Date = Date()) throws {
        guard let systemID = selectedPlaybackSystemID else {
            throw RoomCorrectionProjectControllerError.noSelectedPlaybackSystem
        }
        let fresh = RoomCorrectionProject(
            playbackSystemID: systemID,
            name: "\(selectedPlaybackSystemName) Room Correction",
            createdAt: now,
            modifiedAt: now
        )
        lastGeneratedTargetReport = nil
        try persistAndPublish(fresh)
    }

    /// Adopts a project built elsewhere (the guided setup's seat records) as this controller's
    /// project, after the same validation a stored project gets. The playback system must match.
    func adoptProject(_ adopted: RoomCorrectionProject) throws {
        guard let systemID = selectedPlaybackSystemID else {
            throw RoomCorrectionProjectControllerError.noSelectedPlaybackSystem
        }
        guard adopted.playbackSystemID == systemID else {
            throw RoomCorrectionProjectControllerError.projectPlaybackSystemMismatch(
                expected: systemID, actual: adopted.playbackSystemID)
        }
        lastGeneratedTargetReport = nil
        // E38 S3: the guided setup builds a new project from its seats; the selected moving-mic source goes with it.
        if let carried = magnitudeSource, project?.playbackSystemID == systemID, project?.id != adopted.id {
            try store.saveMagnitudeSource(carried, projectID: adopted.id)
        }
        try persistAndPublish(adopted)
    }

    func prepareForUse() {
        do {
            try reloadForSelectedPlaybackSystem()
            lastErrorDescription = nil
        } catch {
            project = nil
            selectedDesignVerification = nil
            lastGeneratedTargetReport = nil
            lastErrorDescription = error.localizedDescription
        }
    }

    func reloadForSelectedPlaybackSystem() throws {
        guard let systemID = selectedPlaybackSystemID else {
            project = nil
            selectedDesignVerification = nil
            lastGeneratedTargetReport = nil
            throw RoomCorrectionProjectControllerError.noSelectedPlaybackSystem
        }

        if project?.playbackSystemID == systemID { return }

        if let projectID = profiles.selectedSystemProfile?.state.roomCorrectionCalibration?.projectID {
            let loaded = try store.load(projectID)
            guard loaded.playbackSystemID == systemID else {
                throw RoomCorrectionProjectControllerError.projectPlaybackSystemMismatch(
                    expected: systemID,
                    actual: loaded.playbackSystemID
                )
            }
            project = loaded
            lastGeneratedTargetReport = nil
            refreshSelectedDesignVerification(in: loaded)
            lastErrorDescription = nil
            // Next turn: a backup restore puts the projects back before the snapshots that name their designs.
            Task { @MainActor [weak self] in self?.dropUnnamedSnapshotDesigns() }
            return
        }

        var candidates: [RoomCorrectionProject] = []
        for id in try store.existingProjectIDs() {
            guard let loaded = try? store.load(id), loaded.playbackSystemID == systemID else { continue }
            candidates.append(loaded)
        }
        project = candidates.max { lhs, rhs in lhs.modifiedAt < rhs.modifiedAt }
        lastGeneratedTargetReport = nil
        if let project {
            refreshSelectedDesignVerification(in: project)
        } else {
            selectedDesignVerification = nil
        }
        lastErrorDescription = nil
    }

    func contains(_ analysis: RoomCorrectionMeasurementAnalysis) -> Bool {
        guard let project else { return false }
        return project.measurements.contains {
            $0.left.capturedAt == analysis.left.capturedAt
                && $0.right.capturedAt == analysis.right.capturedAt
        }
    }

    /// E26 S2c: supplies the bass-path fingerprint to stamp on a retained position (secondary path). Set at app
    /// construction under `e26.sub-aware-anc`; nil leaves positions unstamped. Only Swift reads the flag.
    var ancBassStamp: (() -> AncBassPathFingerprint?)?
    /// E26 (G17): supplies the output gain (volume plus headroom, dB) at the moment a position is retained, so Quiet
    /// Zone can refuse a design measured at a different volume. Nil leaves the position unstamped (older behaviour).
    var outputGainStamp: (() -> Double?)?
    /// E29 S7 (`e29.room-model`): output device, arrangement revision and timing to stamp on a retained position.
    var captureStamp: (() -> RoomCaptureStamp?)?

    /// E29 S7 part 2 (`e29.room-model`): every design reads its positions through the room model, which returns them
    /// unchanged or refuses (an estimated or stale seat). Nil: positions are used directly.
    var roomModelGate: ((RoomModelConsumer, [RoomCorrectionMeasurementPosition]) throws -> [RoomCorrectionMeasurementPosition])?
    /// E29 S7 part 2 (G5): called with each newly retained position, project ID and playback system, to capture its
    /// paths and impulse responses into `RoomModelStore`. Failure never blocks the retain.
    var roomModelRecorder: ((RoomCorrectionMeasurementPosition, UUID, UUID) throws -> Void)?

    func gatedPositions(_ positions: [RoomCorrectionMeasurementPosition]) throws -> [RoomCorrectionMeasurementPosition] {
        try roomModelGate?(.roomCorrectionDesign, positions) ?? positions
    }

    @discardableResult
    func retainMeasurement(
        _ analysis: RoomCorrectionMeasurementAnalysis,
        sweep: RoomCorrectionSweepSettings,
        microphone: RoomCorrectionMicrophone,
        name proposedName: String? = nil,
        retainedAt: Date = Date(),
        ancBassFingerprint: AncBassPathFingerprint? = nil
    ) throws -> UUID {
        guard let systemID = selectedPlaybackSystemID else {
            throw RoomCorrectionProjectControllerError.noSelectedPlaybackSystem
        }
        guard abs(analysis.sampleRate - sweep.sampleRate) < 0.5 else {
            throw RoomCorrectionProjectControllerError.analysisSampleRateMismatch(
                expected: sweep.sampleRate,
                actual: analysis.sampleRate
            )
        }
        guard !contains(analysis) else {
            throw RoomCorrectionProjectControllerError.measurementAlreadyRetained
        }

        var updated = try projectForMutation(
            systemID: systemID,
            sweep: sweep,
            microphone: microphone,
            now: retainedAt
        )
        let name = try normalizedPositionName(
            proposedName ?? Self.defaultPositionName(index: updated.measurements.count)
        )
        let position = RoomCorrectionMeasurementPosition(
            name: name,
            included: true,
            weight: 1,
            sampleRate: analysis.sampleRate,
            left: analysis.left,
            right: analysis.right,
            ancBassFingerprint: ancBassFingerprint ?? ancBassStamp?(),
            outputGainDBAtMeasurement: outputGainStamp?(),
            captureStamp: captureStamp?()
        )
        updated.measurements.append(position)
        updated.modifiedAt = retainedAt
        updated.aggregate = try aggregateOrNil(updated.measurements, generatedAt: retainedAt)
        updated.selectedDesignID = nil
        lastGeneratedTargetReport = nil
        try persistAndPublish(updated)
        do { try roomModelRecorder?(position, updated.id, systemID) } catch {
            lastErrorDescription = "Saved the measurement, but not to the room model: \(error)"
        }
        return position.id
    }

    func renameMeasurement(id: UUID, to proposedName: String, modifiedAt: Date = Date()) throws {
        var updated = try requiredProject()
        guard let index = updated.measurements.firstIndex(where: { $0.id == id }) else {
            throw RoomCorrectionProjectControllerError.positionNotFound(id)
        }
        updated.measurements[index].name = try normalizedPositionName(proposedName)
        updated.modifiedAt = modifiedAt
        lastGeneratedTargetReport = nil
        try persistAndPublish(updated)
    }

    func setMeasurementIncluded(id: UUID, included: Bool, modifiedAt: Date = Date()) throws {
        var updated = try requiredProject()
        guard let index = updated.measurements.firstIndex(where: { $0.id == id }) else {
            throw RoomCorrectionProjectControllerError.positionNotFound(id)
        }
        updated.measurements[index].included = included
        updated.modifiedAt = modifiedAt
        updated.aggregate = try aggregateOrNil(updated.measurements, generatedAt: modifiedAt)
        updated.selectedDesignID = nil
        lastGeneratedTargetReport = nil
        try persistAndPublish(updated)
    }

    func setMeasurementWeight(id: UUID, weight: Double, modifiedAt: Date = Date()) throws {
        guard weight.isFinite, weight >= 0 else {
            throw RoomCorrectionProjectControllerError.invalidWeight(weight)
        }
        var updated = try requiredProject()
        guard let index = updated.measurements.firstIndex(where: { $0.id == id }) else {
            throw RoomCorrectionProjectControllerError.positionNotFound(id)
        }
        updated.measurements[index].weight = weight
        updated.modifiedAt = modifiedAt
        updated.aggregate = try aggregateOrNil(updated.measurements, generatedAt: modifiedAt)
        updated.selectedDesignID = nil
        lastGeneratedTargetReport = nil
        try persistAndPublish(updated)
    }

    var targetShaping: ChannelTargetShaping { project?.targetShaping ?? ChannelTargetShaping() }

    /// E24 S5: shaping persists with the project. Like a target edit it clears the selected design.
    func setTargetShaping(_ shaping: ChannelTargetShaping, modifiedAt: Date = Date()) throws {
        var updated = try requiredProject()
        guard (updated.targetShaping ?? ChannelTargetShaping()) != shaping else { return }
        updated.targetShaping = shaping.channels.isEmpty ? nil : shaping
        updated.selectedDesignID = nil
        updated.modifiedAt = modifiedAt
        try persistAndPublish(updated)
    }

    func setTarget(_ target: RoomCorrectionTargetCurve, modifiedAt: Date = Date()) throws {
        var updated = try requiredProject()
        lastGeneratedTargetReport = nil
        updated.target = target
        // A target edit invalidates candidate selection, but retained historical
        // designs remain reproducibility assets. Deployed playback is owned by
        // the Playback System profile and is intentionally untouched here.
        updated.selectedDesignID = nil
        updated.modifiedAt = modifiedAt
        try persistAndPublish(updated)
    }

    /// E38 S22 (I9): what the intelligent target reads from the project, gathered on the main actor.
    struct IntelligentTargetInputs: Sendable {
        let revision: Int
        let aggregate: RoomCorrectionAggregateResponse
        let positions: [RoomCorrectionMeasurementPosition]
        let parameters: RoomCorrectionDesignParameters
        let preference: IntelligentTargetPreference
        let generator: IntelligentRoomTargetGenerator
    }

    /// E38 S22 (I9): what a level-only preview or design reads from the project, gathered on the main actor.
    /// `parameters` are already source-smoothed; `sampleRate` is nil for a preview.
    struct LevelDesignInputs: Sendable {
        let revision: Int
        let aggregate: RoomCorrectionAggregateResponse
        let target: RoomCorrectionTargetCurve
        let parameters: RoomCorrectionDesignParameters
        let sampleRate: Double?
        let usableLowHz: Double
        let usableHighHz: Double
        let sourcePositions: [RoomCorrectionDesignSourcePosition]
        /// The positions the stored design's verification reads (the sweep positions, plus the combined response
        /// when the design uses the moving-mic source), so verification runs off the main actor with the design.
        let verificationPositions: [RoomCorrectionMeasurementPosition]
        let previewDesigner: RoomCorrectionCorrectionPreviewDesigner
        let designer: RoomCorrectionFIRDesigner
        let verifier: RoomCorrectionDesignPredictionVerifier
    }

    /// E38 S22 (I9): a level-only design and its verification, both made off the main actor.
    struct VerifiedLevelDesign: Sendable {
        let design: RoomCorrectionDesign
        let verification: RoomCorrectionDesignVerificationReport?
    }

    func intelligentTargetInputs(
        preference: IntelligentTargetPreference,
        parameters: RoomCorrectionDesignParameters
    ) throws -> IntelligentTargetInputs {
        let current = try requiredProject()
        let source = try usableCombinedSource(in: current)
        guard let aggregate = source?.combined.aggregate ?? current.aggregate else {
            throw RoomCorrectionProjectControllerError.aggregateUnavailable
        }
        _ = try usableDesignRange(in: current, source: source)
        // E38 S3: with the moving-mic source its combined response is evidence too (the only evidence with no positions).
        return IntelligentTargetInputs(
            revision: designInputsRevision,
            aggregate: aggregate,
            positions: try gatedPositions(current.measurements)
                + (source.map { [$0.combined.verificationPosition(for: $0.source)] } ?? []),
            parameters: parameters,
            preference: preference,
            generator: IntelligentRoomTargetGenerator()
        )
    }

    nonisolated static func intelligentTarget(_ inputs: IntelligentTargetInputs) throws -> IntelligentTargetGenerationReport {
        try inputs.generator.generate(
            aggregate: inputs.aggregate, positions: inputs.positions,
            parameters: inputs.parameters, preference: inputs.preference)
    }

    private func commitIntelligentTarget(
        _ report: IntelligentTargetGenerationReport, revision: Int, modifiedAt: Date
    ) throws {
        guard revision == designInputsRevision else { throw RoomCorrectionProjectControllerError.designInputsChanged }
        var updated = try requiredProject()
        updated.target = report.target
        updated.selectedDesignID = nil
        updated.modifiedAt = modifiedAt
        try persistAndPublish(updated)
        lastGeneratedTargetReport = report
    }

    @discardableResult
    func generateIntelligentTarget(
        preference: IntelligentTargetPreference,
        parameters: RoomCorrectionDesignParameters,
        modifiedAt: Date = Date()
    ) throws -> IntelligentTargetGenerationReport {
        let inputs = try intelligentTargetInputs(preference: preference, parameters: parameters)
        let report = try Self.intelligentTarget(inputs)
        try commitIntelligentTarget(report, revision: inputs.revision, modifiedAt: modifiedAt)
        return report
    }

    /// E38 S22 (I9): `generateIntelligentTarget` with the generator off the main actor. Inputs are read and the
    /// result stored on the main actor; a project change in between throws `designInputsChanged` and stores nothing.
    @discardableResult
    func generateIntelligentTargetOffMain(
        preference: IntelligentTargetPreference,
        parameters: RoomCorrectionDesignParameters,
        modifiedAt: Date = Date()
    ) async throws -> IntelligentTargetGenerationReport {
        let inputs = try intelligentTargetInputs(preference: preference, parameters: parameters)
        let report = try await offMain { try Self.intelligentTarget(inputs) }
        try commitIntelligentTarget(report, revision: inputs.revision, modifiedAt: modifiedAt)
        return report
    }

    func levelDesignInputs(
        parameters rawParameters: RoomCorrectionDesignParameters, forDesign: Bool
    ) throws -> LevelDesignInputs {
        let parameters = withProfileStrength(rawParameters)
        let current = try requiredProject()
        let source = try usableCombinedSource(in: current)
        guard let aggregate = source?.combined.aggregate ?? current.aggregate else {
            throw RoomCorrectionProjectControllerError.aggregateUnavailable
        }
        guard let target = current.target else {
            throw RoomCorrectionProjectControllerError.targetUnavailable
        }
        var sampleRate: Double?
        if forDesign {
            guard let rate = current.sweep?.sampleRate ?? source?.source.sampleRate else {
                throw RoomCorrectionProjectControllerError.aggregateUnavailable
            }
            sampleRate = rate
        }
        let usable = try usableDesignRange(in: current, source: source)
        // E38 S3: a design from the moving-mic source records the source's ID beside the sweep positions, so
        // verification checks it against the combined response and a replaced or removed pair makes it stale.
        let sourcePositions = forDesign
            ? try gatedPositions(current.measurements)
                .filter { $0.included && $0.weight > 0 }
                .map { RoomCorrectionDesignSourcePosition(id: $0.id, weight: $0.weight) }
                + (source.map { [RoomCorrectionDesignSourcePosition(id: $0.source.id, weight: 1)] } ?? [])
            : []
        return LevelDesignInputs(
            revision: designInputsRevision,
            aggregate: aggregate,
            target: target,
            parameters: Self.sourceSmoothed(parameters, usesSource: source != nil),
            sampleRate: sampleRate,
            usableLowHz: usable.low,
            usableHighHz: usable.high,
            sourcePositions: sourcePositions,
            verificationPositions: forDesign
                ? current.measurements + (source.map { [$0.combined.verificationPosition(for: $0.source)] } ?? [])
                : [],
            previewDesigner: RoomCorrectionCorrectionPreviewDesigner(),
            designer: RoomCorrectionFIRDesigner(),
            verifier: designVerifier
        )
    }

    nonisolated static func levelPreview(_ inputs: LevelDesignInputs) throws -> RoomCorrectionCorrectionPreview {
        try inputs.previewDesigner.preview(
            aggregate: inputs.aggregate,
            target: inputs.target,
            parameters: inputs.parameters,
            usableLowHz: inputs.usableLowHz,
            usableHighHz: inputs.usableHighHz
        )
    }

    nonisolated static func levelDesign(
        _ inputs: LevelDesignInputs, name: String, createdAt: Date
    ) throws -> VerifiedLevelDesign {
        guard let sampleRate = inputs.sampleRate else {
            throw RoomCorrectionProjectControllerError.aggregateUnavailable
        }
        let design = try inputs.designer.design(
            aggregate: inputs.aggregate,
            target: inputs.target,
            parameters: inputs.parameters,
            sampleRate: sampleRate,
            usableLowHz: inputs.usableLowHz,
            usableHighHz: inputs.usableHighHz,
            sourcePositions: inputs.sourcePositions,
            name: name,
            createdAt: createdAt
        ).design
        return VerifiedLevelDesign(
            design: design,
            verification: try? inputs.verifier.verify(design: design, positions: inputs.verificationPositions))
    }

    private func commitLevelDesign(_ made: VerifiedLevelDesign, inputs: LevelDesignInputs) throws -> RoomCorrectionDesign {
        guard inputs.revision == designInputsRevision else { throw RoomCorrectionProjectControllerError.designInputsChanged }
        if let report = made.verification {
            remember(VerificationInputs(design: made.design, positions: inputs.verificationPositions), report)
        }
        var updated = try requiredProject()
        var stored = made.design
        if everydayEnabled { stored.measurementContext = measurementContextProvider() }
        updated.designs.append(stored)
        updated.selectedDesignID = made.design.id
        updated.modifiedAt = made.design.createdAt
        try persistAndPublish(updated, selectedVerification: (made.design.id, made.verification))
        return stored
    }

    func previewDesign(
        parameters: RoomCorrectionDesignParameters
    ) throws -> RoomCorrectionCorrectionPreview {
        try Self.levelPreview(levelDesignInputs(parameters: parameters, forDesign: false))
    }

    /// E38 S22 (I9): `previewDesign` with the preview maths off the main actor. A project change while it runs
    /// throws `designInputsChanged`, so the page never shows a preview of inputs that are gone.
    func previewDesignOffMain(
        parameters: RoomCorrectionDesignParameters
    ) async throws -> RoomCorrectionCorrectionPreview {
        let inputs = try levelDesignInputs(parameters: parameters, forDesign: false)
        let preview = try await offMain { try Self.levelPreview(inputs) }
        guard inputs.revision == designInputsRevision else {
            throw RoomCorrectionProjectControllerError.designInputsChanged
        }
        return preview
    }

    @discardableResult
    func generateDesign(
        parameters: RoomCorrectionDesignParameters,
        name proposedName: String = "Room Correction",
        createdAt: Date = Date()
    ) throws -> RoomCorrectionDesign {
        let inputs = try levelDesignInputs(parameters: parameters, forDesign: true)
        let made = try Self.levelDesign(inputs, name: proposedName, createdAt: createdAt)
        return try commitLevelDesign(made, inputs: inputs)
    }

    /// E38 S22 (I9): `generateDesign` with the FIR design off the main actor. Inputs are read and the design stored
    /// on the main actor; a project change in between throws `designInputsChanged` and stores nothing.
    @discardableResult
    func generateDesignOffMain(
        parameters: RoomCorrectionDesignParameters,
        name proposedName: String = "Room Correction",
        createdAt: Date = Date()
    ) async throws -> RoomCorrectionDesign {
        let inputs = try levelDesignInputs(parameters: parameters, forDesign: true)
        let made = try await offMain { try Self.levelDesign(inputs, name: proposedName, createdAt: createdAt) }
        return try commitLevelDesign(made, inputs: inputs)
    }

    /// E38 S22 (I9): runs `work` on a detached user-initiated task and counts it in `designsInFlight`.
    func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        designsInFlight += 1
        defer { designsInFlight -= 1 }
        return try await Task.detached(priority: .userInitiated, operation: work).value
    }

    func deploymentSummary(for design: RoomCorrectionDesign) throws -> RoomCorrectionCalibrationSummary {
        try deploymentSummary(for: design, in: requiredProject())
    }

    func deploymentSummary(
        for design: RoomCorrectionDesign, in current: RoomCorrectionProject
    ) throws -> RoomCorrectionCalibrationSummary {
        guard current.designs.contains(where: { $0.id == design.id }) else {
            throw RoomCorrectionProjectControllerError.designNotFound(design.id)
        }
        let sourceIDs = design.sourcePositions?.map(\.id)
            ?? current.aggregate?.includedPositionIDs
            ?? []
        let sourceSet = Set(sourceIDs)
        let measurementDate = current.measurements
            .filter { sourceSet.contains($0.id) }
            .flatMap { [$0.left.capturedAt, $0.right.capturedAt] }
            .max()
        let targetName = design.target?.name ?? current.target?.name ?? "Custom Target"
        var summary = RoomCorrectionCalibrationSummary(
            projectID: current.id,
            activeDesignID: design.id,
            measurementDate: measurementDate,
            designDate: design.createdAt,
            positionCount: sourceIDs.count,
            correctionLowHz: design.effectiveCorrectionLowHz ?? design.parameters.correctionLowHz,
            correctionHighHz: design.effectiveCorrectionHighHz ?? design.parameters.correctionHighHz,
            targetName: targetName,
            smoothingOctaves: design.parameters.smoothingOctaves,
            maximumBoostDB: design.parameters.maximumBoostDB,
            maximumCutDB: design.parameters.maximumCutDB,
            recommendedHeadroomDB: design.recommendedHeadroomDB,
            algorithmVersion: design.algorithmVersion,
            measurementContext: design.measurementContext
        )
        // E30 G52: also a preset's design of an earlier strength, which a restore brings back.
        let presets = everydayEnabled
            ? current.seatPresets(atStrength: design.parameters.strength ?? 1) : current.seatPresets ?? []
        let preset = seatPresetsEnabled ? presets.first { $0.designID == design.id } : nil
        if everydayEnabled, design.effectiveKind != .timingOnly { summary.designStrength = design.parameters.strength ?? 1 }
        summary.seatPresetID = preset?.id
        summary.seatPresetName = preset?.name
        return summary
    }

    /// E38 S23 (I9, G86): what a design's prediction verification reads, gathered on the main actor.
    struct VerificationInputs: Equatable, Sendable {
        let design: RoomCorrectionDesign
        let positions: [RoomCorrectionMeasurementPosition]
    }

    func verificationInputs(
        for design: RoomCorrectionDesign, in prepared: RoomCorrectionProject? = nil
    ) throws -> VerificationInputs {
        if design.effectiveKind.isLaneKind { throw RoomCorrectionPageTimingError.checkedAtDeploy }
        let current = try prepared ?? requiredProject()
        guard current.designs.contains(where: { $0.id == design.id }) else {
            throw RoomCorrectionProjectControllerError.designNotFound(
                design.id
            )
        }
        return VerificationInputs(
            design: design, positions: current.measurements + sourceVerificationPositions(in: current, design: design))
    }

    /// The design's verification against the current positions. A report made earlier from exactly these inputs (on or
    /// off the main actor) is reused; otherwise the verifier runs here, on the caller's thread.
    func verification(
        for design: RoomCorrectionDesign
    ) throws -> RoomCorrectionDesignVerificationReport {
        let inputs = try verificationInputs(for: design)
        if let known = rememberedVerification(inputs) { return known }
        let report = try designVerifier.verify(design: inputs.design, positions: inputs.positions)
        remember(inputs, report)
        return report
    }

    /// E38 S23 (I9, G86): `verification(for:)` with the verifier off the main actor (about 3 s per 32,768-tap design in
    /// Debug). The report is kept by its inputs, so a later `verification(for:)` of the same design and positions is a
    /// lookup.
    /// `prepared`: a project not stored yet, for a preset switch that writes only once everything is ready (E10 S11).
    @discardableResult
    func verificationOffMain(
        for design: RoomCorrectionDesign, in prepared: RoomCorrectionProject? = nil
    ) async throws -> RoomCorrectionDesignVerificationReport {
        let inputs = try verificationInputs(for: design, in: prepared)
        if let known = rememberedVerification(inputs) { return known }
        let report = try await verifyOffMain(inputs)
        remember(inputs, report)
        return report
    }

    /// The report already made for `design` against the current positions, or nil; never runs the verifier (for views).
    func knownVerification(for design: RoomCorrectionDesign) -> RoomCorrectionDesignVerificationReport? {
        (try? verificationInputs(for: design)).flatMap(rememberedVerification)
    }

    /// E38 S23 (I9): verifies the project's design `designID` off the main actor so `knownVerification` finds it; a
    /// missing design, a lane kind or a verifier error leaves nothing remembered.
    func prepareVerification(designID: UUID?) async {
        guard let designID, let design = project?.designs.first(where: { $0.id == designID }) else { return }
        _ = try? await verificationOffMain(for: design)
    }

    private func verifyOffMain(_ inputs: VerificationInputs) async throws -> RoomCorrectionDesignVerificationReport {
        let verify = verifyDesign
        verificationsInFlight += 1
        defer { verificationsInFlight -= 1 }
        return try await Task.detached(priority: .userInitiated) {
            try verify(inputs.design, inputs.positions)
        }.value
    }

    private func rememberedVerification(_ inputs: VerificationInputs) -> RoomCorrectionDesignVerificationReport? {
        verificationMemo.last { $0.inputs == inputs }?.report
    }

    private func remember(_ inputs: VerificationInputs, _ report: RoomCorrectionDesignVerificationReport) {
        verificationMemo.removeAll { $0.inputs == inputs }
        verificationMemo.append((inputs, report))
        if verificationMemo.count > Self.verificationMemoCapacity { verificationMemo.removeFirst() }
    }

    /// E38 S23 (I9, G86): `deploySelectedDesign` with the verification off the main actor. The deploy itself (checks,
    /// filter and profile write) stays on the main actor and finds the report by its inputs; a project change while the
    /// verification runs throws `designInputsChanged` and deploys nothing.
    /// So does an Off or a snapshot restore meanwhile: the user's later choice wins (E30 G44).
    /// `beforeWrite` (E39 S6f): the caller's own checks, asked after the wait and right before the write.
    func deploySelectedDesignOffMain(beforeWrite: (() throws -> Void)? = nil) async throws {
        guard let design = selectedDesign else {
            throw RoomCorrectionProjectControllerError.designVerificationRequired
        }
        if !design.effectiveKind.isLaneKind {
            let revision = designInputsRevision, choice = profiles.correctionChoice
            _ = try await verificationOffMain(for: design)
            guard choice == profiles.correctionChoice else {
                throw RoomCorrectionProjectControllerError.correctionChangedMeanwhile
            }
            guard revision == designInputsRevision, selectedDesign == design else {
                throw RoomCorrectionProjectControllerError.designInputsChanged
            }
        }
        try beforeWrite?()
        try deploySelectedDesign()
    }

    /// The only controller-owned deployment path for a generated room design.
    /// Verification is checked immediately before commit so stale UI evidence cannot authorize a changed/corrupted
    /// filter: a remembered report is reused only when the design and positions are exactly the ones it checked.
    func deploySelectedDesign() throws {
        guard let design = selectedDesign else {
            throw RoomCorrectionProjectControllerError
                .designVerificationRequired
        }
        if let lanes = profiles.selectedSystemProfile?.state.roomCorrection.lanes,
           lanes.design.lanes.contains(where: { $0.lane >= lanes.programLaneCount }) {
            throw RoomCorrectionProjectControllerError.jointBassInstalled
        }
        if let current = project, let source = try? combinedSource(in: current),
           design.sourcePositions?.contains(where: { $0.id == source.source.id }) == true,
           let reason = source.source.staleReason(current: captureStamp?()) {
            throw RoomCorrectionProjectControllerError.magnitudeSourceUnusable(reason)
        }
        if design.effectiveKind.isLaneKind {
            try deployLaneDesign(design)
            adoptStrength(of: design)
            return
        }
        let report = try verification(for: design)
        selectedDesignVerification = report
        guard report.accepted else {
            throw RoomCorrectionProjectControllerError
                .designVerificationRejected(report.blockingReasons)
        }
        let filter = try design.deploymentFilter()
        let summary = try deploymentSummary(for: design)
        try profiles.replaceSelectedSystemRoomCorrection(
            RoomCorrectionConfiguration(
                enabled: true,
                filter: filter
            ),
            calibrationSummary: summary
        )
        lastErrorDescription = nil
        adoptStrength(of: design)
    }

    func selectDesign(id: UUID, modifiedAt: Date = Date()) throws {
        var updated = try requiredProject()
        guard updated.designs.contains(where: { $0.id == id }) else {
            throw RoomCorrectionProjectControllerError.designNotFound(id)
        }
        updated.selectedDesignID = id
        updated.modifiedAt = modifiedAt
        try persistAndPublish(updated)
    }

    func deleteDesign(id: UUID, modifiedAt: Date = Date()) throws {
        var updated = try requiredProject()
        guard updated.designs.contains(where: { $0.id == id }) else {
            throw RoomCorrectionProjectControllerError.designNotFound(id)
        }
        updated.designs.removeAll { $0.id == id }
        updated.snapshotDesigns?.removeAll { $0.designID == id }
        if updated.selectedDesignID == id { updated.selectedDesignID = nil }
        updated.modifiedAt = modifiedAt
        try persistAndPublish(updated)
    }

    private func projectForMutation(
        systemID: UUID,
        sweep: RoomCorrectionSweepSettings,
        microphone: RoomCorrectionMicrophone,
        now: Date
    ) throws -> RoomCorrectionProject {
        var result: RoomCorrectionProject
        if let existing = project {
            guard existing.playbackSystemID == systemID else {
                throw RoomCorrectionProjectControllerError.projectPlaybackSystemMismatch(
                    expected: systemID,
                    actual: existing.playbackSystemID
                )
            }
            result = existing
        } else {
            result = RoomCorrectionProject(
                playbackSystemID: systemID,
                name: "\(selectedPlaybackSystemName) Room Correction",
                createdAt: now,
                modifiedAt: now
            )
        }

        if let existingSweep = result.sweep, existingSweep != sweep {
            throw RoomCorrectionProjectControllerError.incompatibleSweepSettings
        }
        if let existingMicrophone = result.microphone {
            guard Self.microphonesAreCompatible(existingMicrophone, microphone) else {
                throw RoomCorrectionProjectControllerError.incompatibleMicrophone
            }
        }

        result.sweep = sweep
        if result.microphone == nil {
            result.microphone = microphone
        } else {
            // Keep stable identity/calibration but refresh a user-visible device name.
            result.microphone?.displayName = microphone.displayName
        }
        return result
    }

    /// The stored design whose filter is `deployed`: the system's active one, or with seat presets on any design of its
    /// project, because the engine asks while a switch installs a preset, before the new summary is stored (E10 S11).
    private func deployedDesign(
        matching deployed: RoomCorrectionFilter
    ) -> (project: RoomCorrectionProject, design: RoomCorrectionDesign)? {
        if let summary = profiles.selectedSystemProfile?.state.roomCorrectionCalibration,
           let source = (project?.id == summary.projectID ? project : nil) ?? (try? store.load(summary.projectID)),
           let design = source.designs.first(where: { $0.id == summary.activeDesignID }),
           (try? design.deploymentFilter()) == deployed {
            return (source, design)
        }
        guard let source = selectedSystemProject(),
              let design = source.designs.first(where: { (try? $0.deploymentFilter()) == deployed }) else { return nil }
        return (source, design)
    }

    /// Re-synthesizes the selected Playback System's deployed room-correction
    /// filter for another output sample rate from its stored design (same
    /// aggregate, target and parameters). Returns nil when `deployed` is not the
    /// filter of the system's design (`deployedDesign`), or one of the design's source
    /// positions is no longer in the project, so a stale design is never
    /// silently substituted. With seat presets on, the design's own recorded
    /// weights are used, whatever the page's weights are now (E10 S11).
    func rateAdaptedDeploymentFilter(
        matching deployed: RoomCorrectionFilter,
        sampleRate: Double
    ) -> RoomCorrectionFilter? {
        guard sampleRate.isFinite, sampleRate > 0,
              let (source, design) = deployedDesign(matching: deployed),
              let inputs = designAggregate(of: source, design: design),
              let target = design.target ?? source.target else {
            return nil
        }
        let aggregate = inputs.aggregate
        if let positions = design.sourcePositions,
           Set(positions.map(\.id)) != Set(aggregate.includedPositionIDs + inputs.sourceIDs) {
            return nil
        }
        let nyquistLimit = sampleRate * 0.5 * 0.98
        func bandLimited(_ response: RoomCorrectionFrequencyResponse) -> RoomCorrectionFrequencyResponse {
            let keep = response.frequenciesHz.indices.filter { response.frequenciesHz[$0] < nyquistLimit }
            return RoomCorrectionFrequencyResponse(
                frequenciesHz: keep.map { response.frequenciesHz[$0] },
                magnitudeDB: keep.map { response.magnitudeDB[$0] },
                phaseRadians: response.phaseRadians.map { phases in keep.map { phases[$0] } }
            )
        }
        var limitedAggregate = aggregate
        limitedAggregate.leftResponse = bandLimited(aggregate.leftResponse)
        limitedAggregate.rightResponse = bandLimited(aggregate.rightResponse)
        var parameters = design.parameters
        parameters.correctionHighHz = min(parameters.correctionHighHz, sampleRate * 0.45)
        // Keep the filter's time span (and so its low-frequency resolution).
        parameters.requestedTapCount = min(
            Int(N60_CONVOLUTION_MAX_TAPS),
            max(1, Int((Double(design.parameters.requestedTapCount) * sampleRate / design.sampleRate).rounded()))
        )
        let usableHigh = design.effectiveCorrectionHighHz.map { min($0, parameters.correctionHighHz) }
        do {
            let result = try RoomCorrectionFIRDesigner().design(
                aggregate: limitedAggregate,
                target: target,
                parameters: parameters,
                sampleRate: sampleRate,
                usableLowHz: design.effectiveCorrectionLowHz,
                usableHighHz: usableHigh,
                sourcePositions: design.sourcePositions,
                name: design.name,
                createdAt: design.createdAt,
                id: design.id
            )
            return try result.design.deploymentFilter()
        } catch {
            lastErrorDescription = "Room correction could not be re-synthesized for \(Int(sampleRate)) Hz: \(error.localizedDescription)"
            return nil
        }
    }

    func requiredProject() throws -> RoomCorrectionProject {
        guard let systemID = selectedPlaybackSystemID else {
            throw RoomCorrectionProjectControllerError.noSelectedPlaybackSystem
        }
        guard let project else {
            throw RoomCorrectionProjectControllerError.noSelectedPlaybackSystem
        }
        guard project.playbackSystemID == systemID else {
            throw RoomCorrectionProjectControllerError.projectPlaybackSystemMismatch(
                expected: systemID,
                actual: project.playbackSystemID
            )
        }
        return project
    }

    private func usableDesignRange(
        in project: RoomCorrectionProject, source: CombinedMagnitudeSource? = nil
    ) throws -> (low: Double, high: Double) {
        guard let aggregate = source?.combined.aggregate ?? project.aggregate,
              let aggregateLow = aggregate.leftResponse.frequenciesHz.first,
              let aggregateHigh = aggregate.leftResponse.frequenciesHz.last else {
            throw RoomCorrectionProjectControllerError.aggregateUnavailable
        }
        let contributors = project.measurements.filter { $0.included && $0.weight > 0 }
        // E38 S3: with no sweep positions the moving-mic pair sets the whole range.
        if let source, contributors.isEmpty {
            let low = max(aggregateLow, source.source.usableLowHz)
            let high = min(aggregateHigh, source.source.usableHighHz)
            guard high > low else { throw RoomCorrectionProjectControllerError.noUsableMeasurementRange }
            return (low, high)
        }
        guard !contributors.isEmpty else {
            throw RoomCorrectionProjectControllerError.aggregateUnavailable
        }

        var low = aggregateLow
        // E38 S3: above the split the pair is the response, so its usable top bounds the range.
        var high = source.map { min(aggregateHigh, $0.source.usableHighHz) } ?? aggregateHigh
        for position in contributors {
            for (pass, measurement) in [
                (RoomCorrectionMeasurementPass.left, position.left),
                (RoomCorrectionMeasurementPass.right, position.right),
            ] {
                let quality = measurement.quality
                guard quality.sweepComplete,
                      !quality.clipped,
                      let snr = quality.estimatedSNRDB,
                      snr >= RoomCorrectionMeasurementAnalyzer.lowSNRWarningDB,
                      let usableLow = quality.usableLowHz,
                      let usableHigh = quality.usableHighHz,
                      usableLow.isFinite, usableHigh.isFinite,
                      usableLow > 0, usableHigh > usableLow else {
                    throw RoomCorrectionProjectControllerError.measurementNotDesignable(
                        positionID: position.id,
                        pass: pass
                    )
                }
                low = max(low, usableLow)
                high = min(high, usableHigh)
            }
        }
        guard high > low else {
            throw RoomCorrectionProjectControllerError.noUsableMeasurementRange
        }
        return (low, high)
    }

    func aggregateOrNil(
        _ positions: [RoomCorrectionMeasurementPosition],
        generatedAt: Date
    ) throws -> RoomCorrectionAggregateResponse? {
        do {
            return try aggregator.aggregate(positions: positions, generatedAt: generatedAt)
        } catch RoomCorrectionSpatialAggregationError.noIncludedPositions {
            return nil
        } catch RoomCorrectionSpatialAggregationError.zeroTotalWeight {
            return nil
        }
    }

    // MARK: - E38 S3 moving-mic source

    struct CombinedMagnitudeSource: Equatable {
        var source: RoomCorrectionMagnitudeSource
        var combined: RoomCorrectionCombinedSource
    }

    /// The selected moving-mic source joined to the sweep aggregate, nil on "Sweep positions" (or with the gate off).
    /// Throws when the source policy refuses it (a sub and no sweep position).
    func combinedSource(in project: RoomCorrectionProject) throws -> CombinedMagnitudeSource? {
        try combinedSource(in: project, source: project.id == self.project?.id ? magnitudeSource : nil)
    }

    private func combinedSource(
        in project: RoomCorrectionProject, source: RoomCorrectionMagnitudeSource?
    ) throws -> CombinedMagnitudeSource? {
        guard let source, source.active, magnitudeSourceAvailable() else { return nil }
        let combined = try RoomCorrectionSourceCombiner.combine(
            source: source, sweep: project.aggregate, split: sourceSplit(),
            generatedAt: project.aggregate?.generatedAt ?? source.capturedAt)
        return CombinedMagnitudeSource(source: source, combined: combined)
    }

    /// The source for a new design or target: refused with the reason when stale or not allowed.
    private func usableCombinedSource(in project: RoomCorrectionProject) throws -> CombinedMagnitudeSource? {
        do {
            guard let source = try combinedSource(in: project) else { return nil }
            if let reason = source.source.staleReason(current: captureStamp?()) {
                throw RoomCorrectionProjectControllerError.magnitudeSourceUnusable(reason)
            }
            return source
        } catch let error as RoomCorrectionMagnitudeSourceError {
            throw RoomCorrectionProjectControllerError.magnitudeSourceUnusable(error.localizedDescription)
        }
    }

    /// The combined response as a verification position, for a design that recorded the current source's ID.
    private func sourceVerificationPositions(
        in project: RoomCorrectionProject, design: RoomCorrectionDesign
    ) -> [RoomCorrectionMeasurementPosition] {
        guard let source = try? combinedSource(in: project),
              design.sourcePositions?.contains(where: { $0.id == source.source.id }) == true else { return [] }
        return [source.combined.verificationPosition(for: source.source)]
    }

    /// The aggregate a stored design was made from: the combined source when it recorded the current source's ID,
    /// else the sweep aggregate. `sourceIDs` holds the source's ID when it applies.
    private func designAggregate(
        of project: RoomCorrectionProject, design: RoomCorrectionDesign
    ) -> (aggregate: RoomCorrectionAggregateResponse, sourceIDs: [UUID])? {
        let stored = project.id == self.project?.id ? magnitudeSource : (try? store.loadMagnitudeSource(projectID: project.id))
        let project = seatPresetsEnabled
            ? ((try? designSeats(design, in: project, sourceID: stored?.id)) ?? nil) ?? project : project
        if let stored, design.sourcePositions?.contains(where: { $0.id == stored.id }) == true {
            guard let source = try? combinedSource(in: project, source: stored) else { return nil }
            return (source.combined.aggregate, [stored.id])
        }
        return project.aggregate.map { ($0, []) }
    }

    /// G3 (E38 S3): the moving-mic average reaches a design power-smoothed at 1/6 octave or coarser, where the
    /// +-100 ppm mic-clock case holds 0.3 dB (finer, rectangular-frame leakage reaches about 0.55 dB).
    static let minimumSourceSmoothingOctaves = 1.0 / 6.0

    static func sourceSmoothed(
        _ parameters: RoomCorrectionDesignParameters, usesSource: Bool
    ) -> RoomCorrectionDesignParameters {
        guard usesSource else { return parameters }
        var smoothed = parameters
        smoothed.smoothingOctaves = max(parameters.smoothingOctaves, minimumSourceSmoothingOctaves)
        return smoothed
    }

    /// "Use in Room Correction" for a moving-mic pair: copies it into the project (starting one when there is none)
    /// and selects it.
    func useMovingMicPair(left: MeasurementRecord, right: MeasurementRecord, now: Date = Date()) throws {
        var source = try RoomCorrectionMagnitudeSource.make(left: left, right: right)
        if source.captureStamp == nil { source.captureStamp = captureStamp?() }
        if (try? requiredProject()) == nil { try startNewProject(now: now) }
        let current = try requiredProject()
        let split = sourceSplit()
        if let reason = RoomCorrectionSourcePolicy.refusal(
            .minimumPhase, sweepPositions: current.aggregate?.includedPositionIDs.count ?? 0, split: split) {
            throw RoomCorrectionProjectControllerError.magnitudeSourceUnusable(reason)
        }
        try store.saveMagnitudeSource(source, projectID: current.id)
        magnitudeSource = source
        lastGeneratedTargetReport = nil
        lastErrorDescription = nil
    }

    /// The source picker: "Moving-mic average" (true) or "Sweep positions" (false). The pair is kept either way.
    func setMagnitudeSourceActive(_ active: Bool) throws {
        let current = try requiredProject()
        guard var source = magnitudeSource, source.active != active else { return }
        source.active = active
        try store.saveMagnitudeSource(source, projectID: current.id)
        magnitudeSource = source
        lastGeneratedTargetReport = nil
    }

    /// What the Room Correction page shows about the source: the join warning, staleness and a refusal.
    var magnitudeSourceNotes: [String] {
        guard let project, let source = magnitudeSource, source.active, magnitudeSourceAvailable() else { return [] }
        var notes: [String] = []
        do {
            if let combined = try combinedSource(in: project) {
                if let warning = combined.combined.levelWarning { notes.append(warning) }
                if let stale = source.staleReason(current: captureStamp?()) { notes.append(stale) }
            }
        } catch {
            notes.append(error.localizedDescription)
        }
        return notes
    }

    /// The split the page shows next to the picker.
    var magnitudeSourceSplit: RoomCorrectionSourceSplit { sourceSplit() }

    func persistAndPublish(_ updated: RoomCorrectionProject) throws {
        try persistAndPublish(updated, selectedVerification: nil)
    }

    /// `selectedVerification`: the selected design's verification already made off the main actor (E38 S22), so the
    /// main actor does not verify it again.
    private func persistAndPublish(
        _ updated: RoomCorrectionProject,
        selectedVerification: (designID: UUID, report: RoomCorrectionDesignVerificationReport?)?
    ) throws {
        try store.save(updated)
        project = updated
        if let selectedVerification, selectedVerification.designID == updated.selectedDesignID {
            selectedDesignVerification = selectedVerification.report
        } else {
            refreshSelectedDesignVerification(in: updated)
        }
        lastErrorDescription = nil
    }

    private func refreshSelectedDesignVerification(
        in project: RoomCorrectionProject
    ) {
        guard let selectedID = project.selectedDesignID,
              let design = project.designs.first(where: {
                  $0.id == selectedID
              }) else {
            selectedDesignVerification = nil
            return
        }
        guard !design.effectiveKind.isLaneKind else {
            selectedDesignVerification = nil
            return
        }
        // E38 S23 (I9, G86): a remembered report is shown at once; otherwise the verifier runs off the main actor and
        // its report is shown only if the selected design and positions are still the ones it checked.
        let inputs = VerificationInputs(
            design: design, positions: project.measurements + sourceVerificationPositions(in: project, design: design))
        if let known = rememberedVerification(inputs) {
            selectedDesignVerification = known
            return
        }
        selectedDesignVerification = nil
        guard pendingSelectedVerification?.inputs != inputs else { return }
        let task = Task { [weak self] in
            let report = try? await self?.verifyOffMain(inputs)
            guard let self else { return }
            if self.pendingSelectedVerification?.inputs == inputs { self.pendingSelectedVerification = nil }
            guard let report else { return }
            self.remember(inputs, report)
            guard let current = self.project, let id = current.selectedDesignID,
                  let selected = current.designs.first(where: { $0.id == id }), selected == inputs.design,
                  current.measurements + self.sourceVerificationPositions(in: current, design: selected) == inputs.positions
            else { return }
            self.selectedDesignVerification = report
        }
        pendingSelectedVerification = (inputs, task)
    }

    /// E38 S23 (G86): waits for the selected design's verification started off the main actor, if one is running
    /// (tests and the summary sheet).
    func selectedVerificationSettled() async {
        while let pending = pendingSelectedVerification { await pending.task.value }
    }

    private func normalizedPositionName(_ proposedName: String) throws -> String {
        let trimmed = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RoomCorrectionProjectControllerError.invalidPositionName
        }
        return trimmed
    }

    private static func defaultPositionName(index: Int) -> String {
        switch index {
        case 0: return "Center"
        case 1: return "Left"
        case 2: return "Right"
        default: return "Position \(index + 1)"
        }
    }

    private static func microphonesAreCompatible(
        _ lhs: RoomCorrectionMicrophone,
        _ rhs: RoomCorrectionMicrophone
    ) -> Bool {
        lhs.stableID == rhs.stableID
            && lhs.inputChannelIndex == rhs.inputChannelIndex
            && lhs.calibration == rhs.calibration
    }
}
