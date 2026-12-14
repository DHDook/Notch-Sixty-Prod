import Foundation

struct MIMORoomTreatmentVerificationConfiguration: Equatable, Sendable {
    var minimumFrequencyHz = 20.0
    var maximumFrequencyHz = 150.0
    var frequencyCount = 32
    var minimumSpatialRMSErrorImprovementDB = 0.50
    var maximumAbsoluteMeanLevelShiftDB = 1.50
    var maximumWorstSeatErrorIncreaseDB = 1.50
    var maximumPerSourceSpatialRMSErrorDegradationDB = 0.25
    var maximumTreatedSpatialRMSErrorDB = 4.0

    static let conservative = MIMORoomTreatmentVerificationConfiguration()
}

struct MIMORoomTreatmentSourceSafetyDeclaration: Equatable, Sendable {
    let source: MultichannelCalibrationSource
    let safeMinimumFrequencyHz: Double
    let safeMaximumFrequencyHz: Double
    let reservedHeadroomDB: Double
    let excursionModelConfirmed: Bool
    let thermalModelConfirmed: Bool
    let finalProtectionChainConfirmed: Bool

    func validate(requiredLowHz: Double, requiredHighHz: Double) -> Bool {
        safeMinimumFrequencyHz.isFinite
            && safeMinimumFrequencyHz > 0
            && safeMaximumFrequencyHz.isFinite
            && safeMaximumFrequencyHz > safeMinimumFrequencyHz
            && safeMinimumFrequencyHz <= requiredLowHz
            && safeMaximumFrequencyHz >= requiredHighHz
            && reservedHeadroomDB.isFinite
            && reservedHeadroomDB >= 3.0
            && excursionModelConfirmed
            && thermalModelConfirmed
            && finalProtectionChainConfirmed
    }
}

struct MIMORoomTreatmentSourceVerification: Equatable, Sendable {
    let source: MultichannelCalibrationSource
    let baselineSpatialRMSErrorDB: Double
    let treatedSpatialRMSErrorDB: Double
    let spatialRMSErrorImprovementDB: Double
    let maximumAbsoluteMeanLevelShiftDB: Double
    let worstSeatErrorIncreaseDB: Double
}

struct MIMORoomTreatmentVerificationReport: Equatable, Sendable {
    let sampleRate: Double
    let seatIDs: [UUID]
    let sources: [MultichannelCalibrationSource]
    let frequenciesHz: [Double]
    let sourceReports: [MIMORoomTreatmentSourceVerification]
    let baselineSpatialRMSErrorDB: Double
    let treatedSpatialRMSErrorDB: Double
    let spatialRMSErrorImprovementDB: Double
    let maximumAbsoluteMeanLevelShiftDB: Double
    let worstSeatErrorIncreaseDB: Double
    let accepted: Bool
}

enum MIMORoomTreatmentVerificationError: Error, Equatable, LocalizedError {
    case invalidSampleRate(Double)
    case invalidConfiguration
    case noIncludedSeats
    case noSources
    case missingMeasurement(
        phase: String,
        seatID: UUID,
        source: MultichannelCalibrationSource
    )
    case sampleRateMismatch(expected: Double, actual: Double)
    case invalidTransferFunction(
        phase: String,
        source: MultichannelCalibrationSource
    )

    var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let rate):
            return "Room-treatment verification sample rate \(rate) Hz is invalid."
        case .invalidConfiguration:
            return "Room-treatment verification thresholds are invalid."
        case .noIncludedSeats:
            return "Room-treatment verification requires at least one weighted seat."
        case .noSources:
            return "Room-treatment verification requires at least one treatment source."
        case .missingMeasurement(let phase, _, let source):
            return "Room-treatment \(phase) measurements are missing \(source.displayName)."
        case .sampleRateMismatch(let expected, let actual):
            return "Room-treatment verification expected \(expected) Hz but found \(actual) Hz."
        case .invalidTransferFunction(let phase, let source):
            return "Room-treatment \(phase) measurement for \(source.displayName) has no usable transfer magnitude."
        }
    }
}

/// Offline repeat-measurement verifier.
///
/// Baseline spatial targets are the weighted mean level for each source at each
/// frequency. The treated measurement is scored both for seat-to-seat uniformity
/// and against the original baseline mean so that a candidate cannot appear to
/// improve simply by shifting overall level.
///
/// This type does not install or arm a treatment program.
struct MIMORoomTreatmentVerifier: Sendable {
    func verify(
        sources: [MultichannelCalibrationSource],
        seats: [MultichannelCalibrationSeat],
        baselineMeasurements: [MultichannelCalibrationMeasurement],
        treatedMeasurements: [MultichannelCalibrationMeasurement],
        sampleRate: Double,
        configuration: MIMORoomTreatmentVerificationConfiguration = .conservative
    ) throws -> MIMORoomTreatmentVerificationReport {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw MIMORoomTreatmentVerificationError.invalidSampleRate(sampleRate)
        }
        guard configuration.minimumFrequencyHz.isFinite,
              configuration.maximumFrequencyHz.isFinite,
              configuration.minimumFrequencyHz >= 20,
              configuration.maximumFrequencyHz <= 150,
              configuration.maximumFrequencyHz > configuration.minimumFrequencyHz,
              configuration.frequencyCount >= 8,
              configuration.frequencyCount <= 128,
              configuration.minimumSpatialRMSErrorImprovementDB.isFinite,
              configuration.minimumSpatialRMSErrorImprovementDB >= 0,
              configuration.maximumAbsoluteMeanLevelShiftDB.isFinite,
              configuration.maximumAbsoluteMeanLevelShiftDB >= 0,
              configuration.maximumWorstSeatErrorIncreaseDB.isFinite,
              configuration.maximumWorstSeatErrorIncreaseDB >= 0,
              configuration.maximumPerSourceSpatialRMSErrorDegradationDB.isFinite,
              configuration.maximumPerSourceSpatialRMSErrorDegradationDB >= 0,
              configuration.maximumTreatedSpatialRMSErrorDB.isFinite,
              configuration.maximumTreatedSpatialRMSErrorDB >= 0 else {
            throw MIMORoomTreatmentVerificationError.invalidConfiguration
        }

        let includedSeats = seats.filter {
            $0.included && $0.weight.isFinite && $0.weight > 0
        }
        guard !includedSeats.isEmpty else {
            throw MIMORoomTreatmentVerificationError.noIncludedSeats
        }
        guard !sources.isEmpty else {
            throw MIMORoomTreatmentVerificationError.noSources
        }

        let frequencies = try Self.logFrequencyGrid(
            minimumHz: configuration.minimumFrequencyHz,
            maximumHz: configuration.maximumFrequencyHz,
            count: configuration.frequencyCount
        )

        // Seat levels per (source, frequency, seat); the weighted means, spatial RMS errors, mean shifts and seat-error
        // increases are libn60core's (`n60_mimo_spatial_stats_compute`, mimo v5, E21 S15 part 3m).
        var baselineLevels: [Double] = []
        var treatedLevels: [Double] = []
        baselineLevels.reserveCapacity(sources.count * frequencies.count * includedSeats.count)
        treatedLevels.reserveCapacity(baselineLevels.capacity)
        for source in sources {
            let baselineResponses = try includedSeats.map { seat in
                try Self.response(phase: "baseline", seat: seat, source: source,
                                  measurements: baselineMeasurements, sampleRate: sampleRate)
            }
            let treatedResponses = try includedSeats.map { seat in
                try Self.response(phase: "treated", seat: seat, source: source,
                                  measurements: treatedMeasurements, sampleRate: sampleRate)
            }
            let baseline = try baselineResponses.map { try Self.interpolateMagnitudeDB($0, at: frequencies) }
            let treated = try treatedResponses.map { try Self.interpolateMagnitudeDB($0, at: frequencies) }
            for f in frequencies.indices {
                for seat in includedSeats.indices {
                    baselineLevels.append(baseline[seat][f])
                    treatedLevels.append(treated[seat][f])
                }
            }
        }
        let weights = includedSeats.map(\.weight)
        var perSource = [n60_mimo_spatial_stats](repeating: n60_mimo_spatial_stats(), count: sources.count)
        var aggregate = n60_mimo_spatial_stats()
        let status = perSource.withUnsafeMutableBufferPointer {
            n60_mimo_spatial_stats_compute(
                baselineLevels, treatedLevels, weights, UInt32(sources.count), UInt32(frequencies.count),
                UInt32(includedSeats.count), $0.baseAddress, &aggregate)
        }
        guard status == N60_MIMO_OK else { throw MIMORoomTreatmentVerificationError.invalidConfiguration }

        let sourceReports = zip(sources, perSource).map { source, stats in
            MIMORoomTreatmentSourceVerification(
                source: source,
                baselineSpatialRMSErrorDB: stats.baseline_rms_db,
                treatedSpatialRMSErrorDB: stats.treated_rms_db,
                spatialRMSErrorImprovementDB: stats.baseline_rms_db - stats.treated_rms_db,
                maximumAbsoluteMeanLevelShiftDB: stats.max_mean_shift_db,
                worstSeatErrorIncreaseDB: stats.worst_seat_increase_db
            )
        }
        let baselineRMS = aggregate.baseline_rms_db
        let treatedRMS = aggregate.treated_rms_db
        let globalMaxMeanShift = aggregate.max_mean_shift_db
        let globalWorstSeatIncrease = aggregate.worst_seat_increase_db
        let improvement = baselineRMS - treatedRMS
        let accepted =
            improvement >= configuration.minimumSpatialRMSErrorImprovementDB
            && treatedRMS <= configuration.maximumTreatedSpatialRMSErrorDB
            && globalMaxMeanShift <= configuration.maximumAbsoluteMeanLevelShiftDB
            && globalWorstSeatIncrease <= configuration.maximumWorstSeatErrorIncreaseDB
            && sourceReports.allSatisfy {
                $0.spatialRMSErrorImprovementDB
                    >= -configuration.maximumPerSourceSpatialRMSErrorDegradationDB
            }

        return MIMORoomTreatmentVerificationReport(
            sampleRate: sampleRate,
            seatIDs: includedSeats.map(\.id),
            sources: sources,
            frequenciesHz: frequencies,
            sourceReports: sourceReports,
            baselineSpatialRMSErrorDB: baselineRMS,
            treatedSpatialRMSErrorDB: treatedRMS,
            spatialRMSErrorImprovementDB: improvement,
            maximumAbsoluteMeanLevelShiftDB: globalMaxMeanShift,
            worstSeatErrorIncreaseDB: globalWorstSeatIncrease,
            accepted: accepted
        )
    }

    private static func response(
        phase: String,
        seat: MultichannelCalibrationSeat,
        source: MultichannelCalibrationSource,
        measurements: [MultichannelCalibrationMeasurement],
        sampleRate: Double
    ) throws -> RoomCorrectionFrequencyResponse {
        guard let measurement = measurements.last(where: {
            $0.seatID == seat.id && $0.source == source
        }) else {
            throw MIMORoomTreatmentVerificationError.missingMeasurement(
                phase: phase,
                seatID: seat.id,
                source: source
            )
        }
        guard measurement.sampleRate.isFinite,
              abs(measurement.sampleRate - sampleRate) < 0.5 else {
            throw MIMORoomTreatmentVerificationError.sampleRateMismatch(
                expected: sampleRate,
                actual: measurement.sampleRate
            )
        }
        guard let response = measurement.channel.transferFunction,
              response.frequenciesHz.count >= 2,
              response.magnitudeDB.count == response.frequenciesHz.count,
              response.frequenciesHz.allSatisfy(\.isFinite),
              response.magnitudeDB.allSatisfy(\.isFinite) else {
            throw MIMORoomTreatmentVerificationError.invalidTransferFunction(
                phase: phase,
                source: source
            )
        }
        return response
    }

    /// The response's level at each frequency, linear in log frequency between its points and held beyond its ends
    /// (`n60_mimo_interp_log_db`, mimo v5).
    private static func interpolateMagnitudeDB(
        _ response: RoomCorrectionFrequencyResponse,
        at frequencies: [Double]
    ) throws -> [Double] {
        guard response.frequenciesHz.count == response.magnitudeDB.count else {
            throw MIMORoomTreatmentVerificationError.invalidConfiguration
        }
        var out = [Double](repeating: 0, count: frequencies.count)
        let status = out.withUnsafeMutableBufferPointer {
            n60_mimo_interp_log_db(
                response.frequenciesHz, response.magnitudeDB, UInt64(response.frequenciesHz.count),
                frequencies, UInt64(frequencies.count), $0.baseAddress)
        }
        guard status == N60_MIMO_OK else { throw MIMORoomTreatmentVerificationError.invalidConfiguration }
        return out
    }

    private static func logFrequencyGrid(minimumHz: Double, maximumHz: Double, count: Int) throws -> [Double] {
        var out = [Double](repeating: 0, count: count)
        let status = out.withUnsafeMutableBufferPointer {
            n60_mimo_log_frequency_grid(minimumHz, maximumHz, UInt32(count), $0.baseAddress)
        }
        guard status == N60_MIMO_OK else { throw MIMORoomTreatmentVerificationError.invalidConfiguration }
        return out
    }
}

struct MIMORoomTreatmentHardwareAcceptance: Equatable, Sendable {
    let confirmedAt: Date
    let sourceCount: Int
    let sampleRate: Double
    let longRunThermalPassed: Bool
    let protectionChainPassed: Bool
    let stopStartPassed: Bool
    let unplugReplugPassed: Bool
    let sleepWakePassed: Bool
    let audibleArtifactCheckPassed: Bool

    var isComplete: Bool {
        sourceCount > 0
            && sampleRate.isFinite
            && sampleRate > 0
            && longRunThermalPassed
            && protectionChainPassed
            && stopStartPassed
            && unplugReplugPassed
            && sleepWakePassed
            && audibleArtifactCheckPassed
    }
}

enum MIMORoomTreatmentDeploymentGateStatus: String, Equatable, Sendable {
    case blockedBySourceSafety
    case repeatMeasurementRequired
    case repeatMeasurementFailed
    case hardwareAcceptanceRequired
    case eligibleForFutureLiveIntegration
}

struct MIMORoomTreatmentDeploymentGateResult: Equatable, Sendable {
    let status: MIMORoomTreatmentDeploymentGateStatus
    let blockingReasons: [String]
}

/// PR75 readiness gate. This can declare a candidate eligible for a future live
/// integration PR, but it cannot activate audio and exposes no render-graph API.
struct MIMORoomTreatmentDeploymentGate: Sendable {
    func evaluate(
        firProgram: MIMORoomTreatmentFIRProgram,
        sourceSafety: [MIMORoomTreatmentSourceSafetyDeclaration],
        verification: MIMORoomTreatmentVerificationReport?,
        hardwareAcceptance: MIMORoomTreatmentHardwareAcceptance?
    ) -> MIMORoomTreatmentDeploymentGateResult {
        let low = 20.0
        let high = 150.0
        var reasons: [String] = []

        if sourceSafety.count != firProgram.sources.count {
            reasons.append("Every treatment source needs one safety declaration.")
        }
        for source in firProgram.sources {
            guard let declaration = sourceSafety.first(where: {
                $0.source == source
            }) else {
                reasons.append("Missing safety declaration for \(source.displayName).")
                continue
            }
            if !declaration.validate(requiredLowHz: low, requiredHighHz: high) {
                reasons.append("Safety declaration for \(source.displayName) is incomplete or outside the treatment band.")
            }
        }
        if Set(sourceSafety.map(\.source)).count != sourceSafety.count {
            reasons.append("Treatment source safety declarations contain duplicates.")
        }
        if !reasons.isEmpty {
            return MIMORoomTreatmentDeploymentGateResult(
                status: .blockedBySourceSafety,
                blockingReasons: reasons
            )
        }

        guard let verification else {
            return MIMORoomTreatmentDeploymentGateResult(
                status: .repeatMeasurementRequired,
                blockingReasons: ["A treated repeat-measurement verification is required."]
            )
        }
        guard verification.accepted,
              verification.sources == firProgram.sources,
              abs(verification.sampleRate - firProgram.sampleRate) < 0.5 else {
            return MIMORoomTreatmentDeploymentGateResult(
                status: .repeatMeasurementFailed,
                blockingReasons: ["Repeat measurement did not satisfy the verification gate."]
            )
        }

        guard let hardwareAcceptance,
              hardwareAcceptance.isComplete,
              hardwareAcceptance.sourceCount == firProgram.sources.count,
              abs(hardwareAcceptance.sampleRate - firProgram.sampleRate) < 0.5 else {
            return MIMORoomTreatmentDeploymentGateResult(
                status: .hardwareAcceptanceRequired,
                blockingReasons: ["Real-Mac hardware/acoustic acceptance is still required."]
            )
        }

        return MIMORoomTreatmentDeploymentGateResult(
            status: .eligibleForFutureLiveIntegration,
            blockingReasons: []
        )
    }
}
