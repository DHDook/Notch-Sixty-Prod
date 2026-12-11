import Foundation

enum ActiveQuietZoneSpatialError: Error, Equatable, LocalizedError {
    case invalidSurvey
    case inadequatePhaseReference
    case insufficientPositions
    case incompatibleMeasurement
    case mismatchedAnchor
    case unusableSpatialPlant
    case spatialRegression
    case noSpatialBenefit
    case invalidHeadroom
    case calibrationProjectMismatch

    var errorDescription: String? {
        switch self {
        case .invalidSurvey: return "Spatial Quiet Zone requires a finite, frequency-matched phase-referenced noise survey."
        case .inadequatePhaseReference: return "Sequential environmental captures lack a trustworthy common phase reference."
        case .insufficientPositions: return "Use 2–5 included microphone positions for a spatial quiet-area calibration."
        case .incompatibleMeasurement: return "Measurement sample rates, capture quality or acoustic routes are incompatible."
        case .mismatchedAnchor: return "The live error microphone must be at the calibrated anchor position."
        case .unusableSpatialPlant: return "The measured multi-position speaker paths are ill conditioned."
        case .spatialRegression: return "The predicted spatial candidate would worsen a measured seat beyond the allowed limit."
        case .noSpatialBenefit: return "The model does not predict enough distributed low-frequency reduction."
        case .invalidHeadroom: return "The audio path has insufficient safe headroom for this spatial candidate."
        case .calibrationProjectMismatch: return "Spatial calibration belongs to a different room measurement project."
        }
    }
}

struct ActiveQuietZoneSpatialSettings: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var minimumCoherence: Double = 0.95
    var maximumPhaseClosureRadians: Double = 0.15
    var maximumFrequencyDriftHz: Double = 0.10
    var maximumPredictedSeatRegressionDB: Double = 0.5
    var minimumWeightedReductionDB: Double = 1.0
    var regularization: Double = 0.06

    func validated() throws -> Self {
        guard minimumCoherence.isFinite, (0.90...1).contains(minimumCoherence),
              maximumPhaseClosureRadians.isFinite,
              (0.01...0.25).contains(maximumPhaseClosureRadians),
              maximumFrequencyDriftHz.isFinite,
              (0.01...0.25).contains(maximumFrequencyDriftHz),
              maximumPredictedSeatRegressionDB.isFinite,
              (0...1).contains(maximumPredictedSeatRegressionDB),
              minimumWeightedReductionDB.isFinite,
              (0.5...3).contains(minimumWeightedReductionDB),
              regularization.isFinite,
              (0.005...0.5).contains(regularization)
        else { throw ActiveQuietZoneSpatialError.invalidSurvey }
        return self
    }
}

struct ActiveQuietZoneSpatialPosition: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var weight: Double
}

/// Complex ratios are referenced to the SAME stationary disturbance phase clock.
/// A regular Room Correction sweep supplies speaker paths, NOT these ratios.
struct ActiveQuietZoneSpatialDisturbance: Codable, Equatable, Sendable {
    var positionID: UUID
    var ratioToAnchor: ActiveQuietZoneComplex
    var coherence: Double
    var phaseClosureRadians: Double
    var frequencyDriftHz: Double
}

struct ActiveQuietZoneSpatialToneSurvey: Codable, Equatable, Sendable, Identifiable {
    var id: UUID = UUID()
    var frequencyHz: Double
    var capturedAt: Date
    var commonPhaseReferenceValidated: Bool
    var disturbances: [ActiveQuietZoneSpatialDisturbance]
}

struct ActiveQuietZoneSpatialCalibration: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    var version: Int = schemaVersion
    var projectID: UUID
    var playbackSystemID: UUID
    var anchorPositionID: UUID
    var microphoneStableID: String
    var microphoneInputChannelIndex: Int
    var sampleRate: Double
    var positions: [ActiveQuietZoneSpatialPosition]
    var surveys: [ActiveQuietZoneSpatialToneSurvey] = []
    var settings: ActiveQuietZoneSpatialSettings = .init()

    /// Persisted positions and speaker paths may be ready even when no
    /// coherent environmental survey exists. That state is NOT runtime ready.
    func validated(against project: RoomCorrectionProject) throws -> Self {
        guard version == Self.schemaVersion,
              projectID == project.id,
              playbackSystemID == project.playbackSystemID,
              let microphone = project.microphone,
              microphone.stableID == microphoneStableID,
              !microphoneStableID.isEmpty,
              microphone.inputChannelIndex == microphoneInputChannelIndex,
              sampleRate.isFinite, sampleRate > 8_000,
              positions.count >= 2, positions.count <= 5,
              Set(positions.map(\.id)).count == positions.count,
              positions.contains(where: { $0.id == anchorPositionID }),
              positions.allSatisfy({
                  $0.weight.isFinite && $0.weight >= 0.05 && $0.weight <= 1
              })
        else { throw ActiveQuietZoneSpatialError.calibrationProjectMismatch }
        _ = try settings.validated()

        for selected in positions {
            guard let measure = project.measurements.first(where: {
                $0.id == selected.id && $0.included && $0.weight > 0
            }),
                  abs(measure.sampleRate - sampleRate) < 0.5,
                  measurementTrusted(measure)
            else { throw ActiveQuietZoneSpatialError.incompatibleMeasurement }
        }
        guard Set(surveys.map(\.id)).count == surveys.count else {
            throw ActiveQuietZoneSpatialError.invalidSurvey
        }
        for survey in surveys {
            try validateSurvey(survey)
        }
        return self
    }

    func validatedSurvey(for frequencyHz: Double) throws -> ActiveQuietZoneSpatialToneSurvey {
        guard let survey = surveys.min(by: {
            abs($0.frequencyHz - frequencyHz) < abs($1.frequencyHz - frequencyHz)
        }), abs(survey.frequencyHz - frequencyHz) <= settings.maximumFrequencyDriftHz
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
        try validateSurvey(survey)
        return survey
    }

    private func validateSurvey(_ survey: ActiveQuietZoneSpatialToneSurvey) throws {
        guard survey.frequencyHz.isFinite, (20...150).contains(survey.frequencyHz),
              survey.commonPhaseReferenceValidated,
              survey.disturbances.count == positions.count,
              Set(survey.disturbances.map(\.positionID)) == Set(positions.map(\.id))
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
        for item in survey.disturbances {
            guard item.ratioToAnchor.real.isFinite,
                  item.ratioToAnchor.imaginary.isFinite,
                  item.ratioToAnchor.magnitude >= 0.02,
                  item.ratioToAnchor.magnitude <= 30,
                  item.coherence.isFinite,
                  item.coherence >= settings.minimumCoherence,
                  item.coherence <= 1,
                  item.phaseClosureRadians.isFinite,
                  abs(item.phaseClosureRadians) <= settings.maximumPhaseClosureRadians,
                  item.frequencyDriftHz.isFinite,
                  abs(item.frequencyDriftHz) <= settings.maximumFrequencyDriftHz
            else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
        }
        guard let anchor = survey.disturbances.first(where: {
            $0.positionID == anchorPositionID
        }), abs(anchor.ratioToAnchor.real - 1) < 0.01,
           abs(anchor.ratioToAnchor.imaginary) < 0.01 else {
            throw ActiveQuietZoneSpatialError.mismatchedAnchor
        }
    }

    private func measurementTrusted(_ position: RoomCorrectionMeasurementPosition) -> Bool {
        guard !position.left.impulseResponse.isEmpty,
              !position.right.impulseResponse.isEmpty else { return false }
        for measurement in [position.left, position.right] {
            guard !measurement.quality.clipped,
                  measurement.quality.sweepComplete,
                  measurement.quality.warnings.isEmpty,
                  let snr = measurement.quality.estimatedSNRDB,
                  snr.isFinite, snr >= 20,
                  measurement.impulseResponse.allSatisfy({ $0.isFinite })
            else { return false }
        }
        return true
    }
}

struct ActiveQuietZoneSpatialSeatPrediction: Equatable, Sendable, Identifiable {
    var positionID: UUID
    var predictedReductionDB: Double
    var beforeMagnitude: Double
    var afterMagnitude: Double
    var id: UUID { positionID }
}

struct ActiveQuietZoneSpatialSolution: Equatable, Sendable {
    var frequencyHz: Double
    var leftOutput: ActiveQuietZoneComplex
    var rightOutput: ActiveQuietZoneComplex
    var weightedReductionDB: Double
    var worstSeatReductionDB: Double
    var predictions: [ActiveQuietZoneSpatialSeatPrediction]
    var appliedScale: Double
}

struct ActiveQuietZoneSpatialPlanner: Sendable {
    private let pr90 = ActiveQuietZonePlanner()

    /// Weighted two-source, N-error-point regularized complex least squares,
    /// with PR90 hard output limits and a modelled per-seat regression gate.
    /// Disturbance phases must share a proven reference. This is a prediction,
    /// not physical multi-seat verification.
    func solve(
        calibration: ActiveQuietZoneSpatialCalibration,
        project: RoomCorrectionProject,
        frequencyHz: Double,
        liveAnchorDisturbance: ActiveQuietZoneComplex,
        availableInjectionPeak: Double,
        quietZoneConfiguration: ActiveQuietZoneConfiguration,
        bassConditioning: BassPlantConditioningMode = .free
    ) throws -> ActiveQuietZoneSpatialSolution {
        let source = try calibration.validated(against: project)
        let survey = try source.validatedSurvey(for: frequencyHz)
        let aqz = try quietZoneConfiguration.validated()
        guard (aqz.minimumFrequencyHz...aqz.maximumFrequencyHz).contains(frequencyHz)
        else { throw ActiveQuietZoneError.invalidFrequency(frequencyHz) }
        guard liveAnchorDisturbance.real.isFinite,
              liveAnchorDisturbance.imaginary.isFinite,
              liveAnchorDisturbance.magnitude > 1.0e-10
        else { throw ActiveQuietZoneSpatialError.invalidSurvey }
        guard availableInjectionPeak.isFinite, availableInjectionPeak > 0
        else { throw ActiveQuietZoneSpatialError.invalidHeadroom }

        struct Seat {
            var id: UUID
            var weight: Double
            var d: ActiveQuietZoneComplex
            var left: ActiveQuietZoneComplex
            var right: ActiveQuietZoneComplex
        }
        let seats: [Seat] = try source.positions.map { position in
            guard let measurement = project.measurements.first(where: {
                $0.id == position.id
            }), let phasor = survey.disturbances.first(where: {
                $0.positionID == position.id
            })
            else { throw ActiveQuietZoneSpatialError.invalidSurvey }
            let left = try pr90.secondaryPath(
                impulseResponse: measurement.left.impulseResponse,
                frequencyHz: frequencyHz,
                sampleRate: measurement.sampleRate)
            let right = try pr90.secondaryPath(
                impulseResponse: measurement.right.impulseResponse,
                frequencyHz: frequencyHz,
                sampleRate: measurement.sampleRate)
            return Seat(id: position.id, weight: position.weight,
                        d: liveAnchorDisturbance * phasor.ratioToAnchor,
                        left: left, right: right)
        }

        // E21 S15 part 3e (G104): the weighted least squares, hard limits and seat-regression search run in the core.
        var coreSeats = seats.map {
            n60_aqz_spatial_seat(weight: $0.weight, disturbance: $0.d.core, left: $0.left.core, right: $0.right.core)
        }
        var bassMode = N60_ANC_BASS_FREE
        var lambdaScale = 1.0
        switch bassConditioning {
        case .free: break
        case .tikhonov(let scale):
            bassMode = N60_ANC_BASS_TIKHONOV
            lambdaScale = scale
        case .commonMode: bassMode = N60_ANC_BASS_COMMON
        }
        var options = n60_aqz_spatial_options(
            regularization: source.settings.regularization,
            bassMode: bassMode,
            lambdaScale: lambdaScale,
            perTonePeakDBFS: aqz.maximumPerSourceTonePeakDBFS,
            aggregatePeakDBFS: aqz.maximumAggregateSourcePeakDBFS,
            availableInjectionPeak: availableInjectionPeak,
            maximumSeatRegressionDB: source.settings.maximumPredictedSeatRegressionDB,
            minimumWeightedReductionDB: source.settings.minimumWeightedReductionDB,
            targetReductionDB: aqz.targetReductionDB)
        var result = n60_aqz_spatial_result()
        var reductions = [Double](repeating: 0, count: seats.count)
        var before = [Double](repeating: 0, count: seats.count)
        var after = [Double](repeating: 0, count: seats.count)
        switch n60_aqz_spatial_solve(
            &coreSeats, UInt32(coreSeats.count), &options, &result, &reductions, &before, &after
        ) {
        case N60_ANC_DESIGN_OK: break
        case N60_AQZ_ERR_HEADROOM: throw ActiveQuietZoneSpatialError.invalidHeadroom
        case N60_AQZ_ERR_BENEFIT: throw ActiveQuietZoneSpatialError.noSpatialBenefit
        default: throw ActiveQuietZoneSpatialError.unusableSpatialPlant
        }
        let predictions = seats.indices.map {
            ActiveQuietZoneSpatialSeatPrediction(
                positionID: seats[$0].id, predictedReductionDB: reductions[$0],
                beforeMagnitude: before[$0], afterMagnitude: after[$0])
        }
        return ActiveQuietZoneSpatialSolution(
            frequencyHz: frequencyHz,
            leftOutput: ActiveQuietZoneComplex(result.left),
            rightOutput: ActiveQuietZoneComplex(result.right),
            weightedReductionDB: result.weightedReductionDB,
            worstSeatReductionDB: result.worstSeatReductionDB,
            predictions: predictions,
            appliedScale: result.appliedScale
        )
    }

    /// E26 S6c: the measured per-seat plant at one tone. Rows are the included seats (their measured L and R paths from
    /// the Room Correction project), columns the two sources, so the stacked plant is N x 2. Its condition number
    /// decides how the L/R design treats a shared sub, as for a single seat (`BassPlantConditioning`).
    func bassConditioning(
        calibration: ActiveQuietZoneSpatialCalibration,
        project: RoomCorrectionProject,
        frequencyHz: Double
    ) throws -> BassPlantConditioning {
        let source = try calibration.validated(against: project)
        guard !source.positions.isEmpty else { throw ActiveQuietZoneSpatialError.insufficientPositions }
        let seats: [(left: ActiveQuietZoneComplex, right: ActiveQuietZoneComplex)] = try source.positions.map { position in
            guard let measurement = project.measurements.first(where: { $0.id == position.id }) else {
                throw ActiveQuietZoneSpatialError.invalidSurvey
            }
            return (
                try pr90.secondaryPath(
                    impulseResponse: measurement.left.impulseResponse, frequencyHz: frequencyHz,
                    sampleRate: measurement.sampleRate),
                try pr90.secondaryPath(
                    impulseResponse: measurement.right.impulseResponse, frequencyHz: frequencyHz,
                    sampleRate: measurement.sampleRate))
        }
        return BassPlantConditioning.assess(frequencyHz: frequencyHz, seats: seats)
    }

    func spatialInjectionEnvelope(
        project: RoomCorrectionProject,
        positionIDs: [UUID],
        anchorID: UUID,
        frequencyHz: Double,
        candidateLeft: ActiveQuietZoneComplex,
        candidateRight: ActiveQuietZoneComplex
    ) throws -> [UUID: Double] {
        guard positionIDs.contains(anchorID), positionIDs.count >= 2 else {
            throw ActiveQuietZoneSpatialError.insufficientPositions
        }
        var results: [UUID: Double] = [:]
        for id in positionIDs {
            guard let measurement = project.measurements.first(where: { $0.id == id }),
                  measurement.included else {
                throw ActiveQuietZoneSpatialError.incompatibleMeasurement
            }
            let left = try pr90.secondaryPath(
                impulseResponse: measurement.left.impulseResponse,
                frequencyHz: frequencyHz, sampleRate: measurement.sampleRate)
            let right = try pr90.secondaryPath(
                impulseResponse: measurement.right.impulseResponse,
                frequencyHz: frequencyHz, sampleRate: measurement.sampleRate)
            results[id] = (left * candidateLeft + right * candidateRight).magnitude
        }
        return results
    }
}

struct ActiveQuietZoneSpatialStore: Sendable {
    var roomStore: RoomCorrectionProjectStore

    func url(for projectID: UUID) -> URL {
        roomStore.projectDirectory(for: projectID)
            .appendingPathComponent("active-quiet-zone-spatial-v1.json")
    }

    func load(for project: RoomCorrectionProject) throws -> ActiveQuietZoneSpatialCalibration? {
        let path = url(for: project.id)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let decoded = try JSONDecoder().decode(
            ActiveQuietZoneSpatialCalibration.self, from: Data(contentsOf: path))
        return try decoded.validated(against: project)
    }

    func save(_ calibration: ActiveQuietZoneSpatialCalibration,
              for project: RoomCorrectionProject) throws {
        let valid = try calibration.validated(against: project)
        let dir = roomStore.projectDirectory(for: project.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(valid).write(to: url(for: project.id), options: .atomic)
    }
}
