import Foundation

enum RoomTreatmentAdvisorRemedy:
    String, CaseIterable, Equatable, Hashable, Sendable, Identifiable
{
    case measureMore
    case placement
    case passiveTreatment
    case dspCorrection
    case activeRoomTreatment
    case activeQuietZone
    case noAction

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .measureMore: return "Measure More"
        case .placement: return "Placement"
        case .passiveTreatment: return "Passive Treatment"
        case .dspCorrection: return "DSP Correction"
        case .activeRoomTreatment: return "Active Room Treatment"
        case .activeQuietZone: return "Active Quiet Zone"
        case .noAction: return "No Action"
        }
    }
}

enum RoomTreatmentAdvisorSeverity:
    Int, Equatable, Sendable
{
    case information = 0
    case opportunity = 1
    case important = 2
}

enum RoomTreatmentAdvisorFindingKind:
    String, Equatable, Sendable
{
    case measurementReadiness
    case measurementQuality
    case spatialBassVariation
    case deepBassCancellation
    case lowFrequencyRinging
    case boundaryInterferenceCandidate
    case earlyReflection
    case noInitialFlag
}

struct RoomTreatmentAdvisorFinding:
    Identifiable, Equatable, Sendable
{
    var id: String
    var kind: RoomTreatmentAdvisorFindingKind
    var severity: RoomTreatmentAdvisorSeverity
    var title: String
    var measuredEvidence: String
    var interpretation: String
    var recommendation: String
    var primaryRemedy: RoomTreatmentAdvisorRemedy
    var secondaryRemedies: [RoomTreatmentAdvisorRemedy] = []
    var confidence: Double
    var frequencyHz: Double?
    var delayMilliseconds: Double?
    var decaySeconds: Double?
}

struct RoomTreatmentAdvisorActionPriority:
    Identifiable, Equatable, Sendable
{
    var remedy: RoomTreatmentAdvisorRemedy
    var score: Double
    var rationale: String

    var id: String { remedy.rawValue }
}

enum RoomTreatmentAdvisorAnalysisMode:
    String, Equatable, Sendable
{
    case unavailable
    case singlePosition
    case multiPosition

    var displayName: String {
        switch self {
        case .unavailable: return "No Measurements"
        case .singlePosition: return "Single Position"
        case .multiPosition: return "Multi-Position"
        }
    }
}

struct RoomTreatmentAdvisorBandDecay: Equatable, Sendable {
    var positionName: String
    var channelName: String
    var frequencyHz: Double
    var t20DerivedRT60Seconds: Double
    var fitR2: Double
}

struct RoomTreatmentAdvisorReport:
    Equatable, Sendable
{
    var projectID: UUID
    var projectName: String
    var retainedMeasurementCount: Int
    var includedMeasurementCount: Int
    var analysisMode: RoomTreatmentAdvisorAnalysisMode
    var microphoneName: String?
    var calibratedMicrophone: Bool
    var qualityWarnings: [String]
    var findings: [RoomTreatmentAdvisorFinding]
    var actionPriorities:
        [RoomTreatmentAdvisorActionPriority]
    var bandDecayMeasurements: [RoomTreatmentAdvisorBandDecay] = []

    var actionableFindings: [RoomTreatmentAdvisorFinding] {
        findings.filter {
            $0.primaryRemedy != .noAction
        }
    }
}

/// Offline/read-only acoustic advisor.
///
/// This type consumes already-retained room measurements. It owns no transport,
/// publishes no DSP graph, writes no profile state, and has no method capable of
/// applying a recommendation.
struct RoomTreatmentAdvisorAnalyzer: Sendable {
    static let lowFrequencyRangeHz = 35.0...200.0
    static let spatialSpreadThresholdDB = 6.0
    static let deepCancellationThresholdDB = -8.0
    static let strongEarlyReflectionThresholdDB = -12.0
    static let minimumAdvisorySNRDB = 20.0
    static let minimumDecayFitR2 = 0.82
    static let lowFrequencyDecayRatioThreshold = 1.55
    static let minimumLowFrequencyRingingSeconds = 0.38
    static let resonantResponseContrastDB = 4.0
    static let boundaryCandidateLowHz = 70.0
    static let boundaryCandidateHighHz = 250.0

    func analyze(
        project: RoomCorrectionProject
    ) -> RoomTreatmentAdvisorReport {
        let included = project.measurements.filter {
            $0.included && $0.weight > 0
        }
        let mode: RoomTreatmentAdvisorAnalysisMode
        switch included.count {
        case 0: mode = .unavailable
        case 1: mode = .singlePosition
        default: mode = .multiPosition
        }

        let warnings = measurementWarnings(included)
        let decay = decaySummary(included)
        var findings: [RoomTreatmentAdvisorFinding] = []

        if included.isEmpty {
            findings.append(
                RoomTreatmentAdvisorFinding(
                    id: "measurement-readiness",
                    kind: .measurementReadiness,
                    severity: .important,
                    title: "Measurements required",
                    measuredEvidence:
                        "This project has no included measurement positions.",
                    interpretation:
                        "The Advisor needs at least one retained sweep before it can distinguish response, reflection, or spatial problems.",
                    recommendation:
                        "Create a room measurement, then return here. One microphone is sufficient.",
                    primaryRemedy: .measureMore,
                    confidence: 1
                )
            )
        } else {
            if included.count == 1 {
                findings.append(
                    RoomTreatmentAdvisorFinding(
                        id: "single-position-confidence",
                        kind: .measurementReadiness,
                        severity: .information,
                        title: "Single-position diagnosis",
                        measuredEvidence:
                            "One listening position is available.",
                        interpretation:
                            "Frequency-response and reflection clues are usable, but a single position cannot establish whether a bass problem is local to that seat or spatially persistent.",
                        recommendation:
                            "For placement or bass-treatment decisions, move the same microphone to one or two nearby positions and measure again.",
                        primaryRemedy: .measureMore,
                        confidence: 0.95
                    )
                )
            }

            if !warnings.isEmpty {
                findings.append(
                    RoomTreatmentAdvisorFinding(
                        id: "measurement-quality",
                        kind: .measurementQuality,
                        severity: .important,
                        title: "Measurement quality needs attention",
                        measuredEvidence:
                            "\(warnings.count) quality warning\(warnings.count == 1 ? "" : "s") were found in the included measurements.",
                        interpretation:
                            "Clipping, incomplete sweeps, or low signal-to-noise can make acoustic recommendations unreliable.",
                        recommendation:
                            "Resolve the measurement-quality warnings before acting on subtle findings.",
                        primaryRemedy: .measureMore,
                        confidence: 1
                    )
                )
            }

            if let variation = strongestSpatialBassVariation(
                included
            ),
               variation.spreadDB
                    >= Self.spatialSpreadThresholdDB {
                findings.append(
                    RoomTreatmentAdvisorFinding(
                        id: "spatial-bass-variation",
                        kind: .spatialBassVariation,
                        severity: .important,
                        title: "Bass changes substantially across seats",
                        measuredEvidence: String(
                            format:
                                "Seat-to-seat spread reaches %.1f dB near %.0f Hz across %d included positions.",
                            variation.spreadDB,
                            variation.frequencyHz,
                            included.count
                        ),
                        interpretation:
                            "A response that moves strongly with microphone position is primarily a spatial acoustic problem. A large single-seat EQ boost risks over-correcting other seats.",
                        recommendation:
                            "Try speaker/listener placement changes first. If the variation remains across useful positions, the existing multi-seat Active Room Treatment workflow is a better fit than aggressive single-seat EQ.",
                        primaryRemedy: .placement,
                        secondaryRemedies: [
                            .activeRoomTreatment,
                            .passiveTreatment,
                        ],
                        confidence: min(
                            0.95,
                            0.58 + 0.10 * Double(included.count)
                        ),
                        frequencyHz: variation.frequencyHz
                    )
                )
            }

            if let cancellation = deepestBassCancellation(
                included
            ),
               cancellation.depthDB
                    <= Self.deepCancellationThresholdDB {
                let multi = included.count > 1
                findings.append(
                    RoomTreatmentAdvisorFinding(
                        id: "deep-bass-cancellation",
                        kind: .deepBassCancellation,
                        severity: .important,
                        title: String(
                            format:
                                "Deep bass cancellation near %.0f Hz",
                            cancellation.frequencyHz
                        ),
                        measuredEvidence: String(
                            format:
                                "%@ is %.1f dB below its local low-frequency baseline.",
                            cancellation.positionName,
                            abs(cancellation.depthDB)
                        ),
                        interpretation:
                            "A deep acoustic cancellation is a poor candidate for brute-force boost because additional electrical energy may not fill the null at the listening position.",
                        recommendation:
                            multi
                                ? "Treat this primarily as a placement/acoustic problem. Compare nearby positions before considering any bounded DSP correction."
                                : "Measure one or two nearby positions first. If the null shifts strongly, prioritize speaker/listener placement rather than EQ boost.",
                        primaryRemedy:
                            multi ? .placement : .measureMore,
                        secondaryRemedies:
                            multi
                                ? [.passiveTreatment, .activeRoomTreatment]
                                : [.placement],
                        confidence: multi ? 0.82 : 0.62,
                        frequencyHz: cancellation.frequencyHz
                    )
                )
            }

            if let reflection = strongestEarlyReflection(
                included
            ),
               reflection.relativeLevelDB
                    >= Self.strongEarlyReflectionThresholdDB {
                findings.append(
                    RoomTreatmentAdvisorFinding(
                        id: "strong-early-reflection",
                        kind: .earlyReflection,
                        severity: .opportunity,
                        title: "Strong early reflection",
                        measuredEvidence: String(
                            format:
                                "%@ %@ shows a reflection %.1f ms after the direct arrival at %.1f dB relative to the direct sound.",
                            reflection.positionName,
                            reflection.channelName,
                            reflection.delayMilliseconds,
                            reflection.relativeLevelDB
                        ),
                        interpretation:
                            "This is measured time-domain evidence of an early reflection, but a single microphone cannot uniquely identify which wall or surface caused it.",
                        recommendation:
                            "Investigate speaker/listener placement and likely first-reflection surfaces. Broadband treatment may help after the reflection path is confirmed; Room Geometry will make that localization more specific.",
                        primaryRemedy: .passiveTreatment,
                        secondaryRemedies: [.placement],
                        confidence: 0.78,
                        delayMilliseconds:
                            reflection.delayMilliseconds
                    )
                )
            }

            if let ringing = decay.longestLowFrequency,
               let baseline = decay.midbandMedianSeconds,
               ringing.rt60Seconds
                    >= max(
                        Self.minimumLowFrequencyRingingSeconds,
                        baseline
                            * Self.lowFrequencyDecayRatioThreshold
                    ) {
                let contrast = aggregateLocalResponseContrast(
                    included,
                    frequencyHz: ringing.frequencyHz
                )
                let responseSupportsResonance =
                    (contrast ?? 0)
                    >= Self.resonantResponseContrastDB
                findings.append(
                    RoomTreatmentAdvisorFinding(
                        id: "low-frequency-ringing",
                        kind: .lowFrequencyRinging,
                        severity: .important,
                        title: String(
                            format:
                                "Low-frequency ringing near %.0f Hz",
                            ringing.frequencyHz
                        ),
                        measuredEvidence: String(
                            format:
                                "T20-derived decay is %.2f s near %.0f Hz versus a %.2f s midband baseline (fit R² %.2f).",
                            ringing.rt60Seconds,
                            ringing.frequencyHz,
                            baseline,
                            ringing.fitR2
                        ),
                        interpretation:
                            responseSupportsResonance
                                ? "The unusually long decay coincides with elevated response energy, which is consistent with resonant/modal-like room behavior. Geometry is still required before naming a specific room mode."
                                : "The room stores low-frequency energy substantially longer than it stores midband energy. EQ can reduce excitation, but it does not directly remove the room's acoustic decay.",
                        recommendation:
                            responseSupportsResonance
                                ? "Prioritize bass trapping and speaker/listener placement experiments. Use bounded DSP only for residual level error after the decay problem is addressed."
                                : "Investigate substantial low-frequency absorption and placement before relying on EQ. Re-measure after any physical change to confirm shorter decay.",
                        primaryRemedy: .passiveTreatment,
                        secondaryRemedies: [
                            .placement,
                            .dspCorrection,
                        ],
                        confidence:
                            responseSupportsResonance
                                ? 0.90
                                : 0.84,
                        frequencyHz: ringing.frequencyHz,
                        decaySeconds: ringing.rt60Seconds
                    )
                )
            }

            if let cancellation = deepestBassCancellation(
                included
            ),
               cancellation.frequencyHz
                    >= Self.boundaryCandidateLowHz,
               cancellation.frequencyHz
                    <= Self.boundaryCandidateHighHz,
               cancellation.depthDB <= -6.0,
               let baseline = decay.midbandMedianSeconds,
               let nearbyDecay = decay.nearest(
                    to: cancellation.frequencyHz
               ),
               nearbyDecay.rt60Seconds
                    <= baseline * 1.25 {
                findings.append(
                    RoomTreatmentAdvisorFinding(
                        id: "boundary-interference-candidate",
                        kind: .boundaryInterferenceCandidate,
                        severity: .opportunity,
                        title: String(
                            format:
                                "Boundary-interference candidate near %.0f Hz",
                            cancellation.frequencyHz
                        ),
                        measuredEvidence: String(
                            format:
                                "A %.1f dB cancellation near %.0f Hz is not accompanied by unusually long decay (%.2f s versus %.2f s midband).",
                            abs(cancellation.depthDB),
                            cancellation.frequencyHz,
                            nearbyDecay.rt60Seconds,
                            baseline
                        ),
                        interpretation:
                            "A deep response null without matching excess decay is more consistent with destructive path interference than with stored resonant energy. Without room geometry this remains an SBIR/boundary-interference candidate, not a unique diagnosis.",
                        recommendation:
                            "Prioritize speaker and listening-position movement and re-measure. Avoid large EQ boost into the null. Room Geometry can test likely boundary path lengths.",
                        primaryRemedy: .placement,
                        secondaryRemedies: [.measureMore],
                        confidence:
                            included.count > 1 ? 0.78 : 0.64,
                        frequencyHz:
                            cancellation.frequencyHz,
                        decaySeconds:
                            nearbyDecay.rt60Seconds
                    )
                )
            }
        }

        let meaningful = findings.contains {
            $0.kind != .measurementReadiness
                && $0.kind != .measurementQuality
        }
        if !included.isEmpty,
           warnings.isEmpty,
           !meaningful {
            findings.append(
                RoomTreatmentAdvisorFinding(
                    id: "no-initial-flag",
                    kind: .noInitialFlag,
                    severity: .information,
                    title: "No major issue in the initial checks",
                    measuredEvidence:
                        "The current checks did not cross the spatial-bass, deep-null, early-reflection, or excess-decay thresholds.",
                    interpretation:
                        "This is not a claim that the room needs no treatment. The current measurements simply do not show a strong problem in the validated checks.",
                    recommendation:
                        "Keep the current measurements as a baseline. Room Geometry can add placement and reflection-path specificity without changing this measurement record.",
                    primaryRemedy: .noAction,
                    confidence: 0.75
                )
            )
        }

        findings.sort {
            if $0.severity.rawValue != $1.severity.rawValue {
                return $0.severity.rawValue
                    > $1.severity.rawValue
            }
            return $0.title < $1.title
        }

        let actionPriorities =
            prioritizedActions(from: findings)

        return RoomTreatmentAdvisorReport(
            projectID: project.id,
            projectName: project.name,
            retainedMeasurementCount: project.measurements.count,
            includedMeasurementCount: included.count,
            analysisMode: mode,
            microphoneName: project.microphone?.displayName,
            calibratedMicrophone:
                project.microphone?.calibration != nil,
            qualityWarnings: warnings,
            findings: findings,
            actionPriorities: actionPriorities,
            bandDecayMeasurements: warnings.isEmpty
                ? decay.estimates.map {
                    RoomTreatmentAdvisorBandDecay(
                        positionName: $0.positionName,
                        channelName: $0.channelName,
                        frequencyHz: $0.frequencyHz,
                        t20DerivedRT60Seconds: $0.rt60Seconds,
                        fitR2: $0.fitR2
                    )
                } : []
        )
    }

    private func measurementWarnings(
        _ positions: [RoomCorrectionMeasurementPosition]
    ) -> [String] {
        var result: [String] = []
        for position in positions {
            for (label, measurement) in [
                ("Left", position.left),
                ("Right", position.right),
            ] {
                if measurement.quality.clipped {
                    result.append(
                        "\(position.name) \(label): capture clipped."
                    )
                }
                if !measurement.quality.sweepComplete {
                    result.append(
                        "\(position.name) \(label): sweep is incomplete."
                    )
                }
                if let snr =
                    measurement.quality.estimatedSNRDB,
                   snr < Self.minimumAdvisorySNRDB {
                    result.append(
                        String(
                            format:
                                "%@ %@: estimated SNR %.1f dB is below %.0f dB.",
                            position.name,
                            label,
                            snr,
                            Self.minimumAdvisorySNRDB
                        )
                    )
                }
                for warning in measurement.quality.warnings {
                    result.append(
                        "\(position.name) \(label): \(warning)"
                    )
                }
            }
        }
        return Array(Set(result)).sorted()
    }

    private func strongestSpatialBassVariation(
        _ positions: [RoomCorrectionMeasurementPosition]
    ) -> (frequencyHz: Double, spreadDB: Double)? {
        guard positions.count >= 2,
              let reference =
                positions.first?.left.transferFunction else {
            return nil
        }

        var best: (Double, Double)?
        for frequency in reference.frequenciesHz
            where Self.lowFrequencyRangeHz.contains(frequency) {
            let values = positions.compactMap {
                stereoMagnitude(
                    position: $0,
                    frequencyHz: frequency
                )
            }
            guard values.count == positions.count,
                  let minimum = values.min(),
                  let maximum = values.max() else {
                continue
            }
            let spread = maximum - minimum
            if best == nil || spread > best!.1 {
                best = (frequency, spread)
            }
        }
        return best.map {
            (frequencyHz: $0.0, spreadDB: $0.1)
        }
    }

    private func deepestBassCancellation(
        _ positions: [RoomCorrectionMeasurementPosition]
    ) -> (
        frequencyHz: Double,
        depthDB: Double,
        positionName: String
    )? {
        var best: (
            frequencyHz: Double,
            depthDB: Double,
            positionName: String
        )?

        for position in positions {
            guard let reference =
                    position.left.transferFunction else {
                continue
            }
            let candidateFrequencies =
                reference.frequenciesHz.filter {
                    $0 >= 40 && $0 <= 180
                }

            for frequency in candidateFrequencies {
                guard let value = stereoMagnitude(
                    position: position,
                    frequencyHz: frequency
                ) else {
                    continue
                }
                guard let depth = localContrast(
                    position: position,
                    frequencies: candidateFrequencies,
                    frequencyHz: frequency,
                    centerDB: value
                ) else {
                    continue
                }
                if best == nil || depth < best!.depthDB {
                    best = (
                        frequency,
                        depth,
                        position.name
                    )
                }
            }
        }
        return best
    }

    private struct DecayEstimate: Sendable {
        var frequencyHz: Double
        var rt60Seconds: Double
        var fitR2: Double
        var positionName: String
        var channelName: String
    }

    private struct DecaySummary: Sendable {
        var estimates: [DecayEstimate]
        var midbandMedianSeconds: Double?
        var longestLowFrequency: DecayEstimate?

        func nearest(
            to frequencyHz: Double
        ) -> DecayEstimate? {
            estimates.min {
                abs(log($0.frequencyHz / frequencyHz))
                    < abs(log($1.frequencyHz / frequencyHz))
            }
        }
    }

    private func decaySummary(
        _ positions: [RoomCorrectionMeasurementPosition]
    ) -> DecaySummary {
        let centers = [
            63.0, 80, 100, 125, 160, 200,
            500, 1_000, 2_000,
        ]
        var estimates: [DecayEstimate] = []

        for position in positions {
            for (channelName, measurement) in [
                ("Left", position.left),
                ("Right", position.right),
            ] {
                guard let directSeconds =
                        measurement.quality
                            .directArrivalSeconds,
                      directSeconds.isFinite,
                      directSeconds >= 0 else {
                    continue
                }
                let directIndex = Int(
                    (
                        directSeconds
                        * position.sampleRate
                    ).rounded()
                )
                guard directIndex >= 0,
                      directIndex
                        < measurement.impulseResponse.count
                else {
                    continue
                }

                for center in centers {
                    guard center
                            < position.sampleRate * 0.45,
                          let estimate =
                            t20DerivedDecay(
                                impulse:
                                    measurement
                                        .impulseResponse,
                                sampleRate:
                                    position.sampleRate,
                                directIndex: directIndex,
                                centerFrequencyHz:
                                    center
                            ) else {
                        continue
                    }
                    estimates.append(
                        DecayEstimate(
                            frequencyHz: center,
                            rt60Seconds:
                                estimate.rt60Seconds,
                            fitR2: estimate.fitR2,
                            positionName: position.name,
                            channelName: channelName
                        )
                    )
                }
            }
        }

        let midband = estimates
            .filter {
                $0.frequencyHz >= 500
                    && $0.frequencyHz <= 2_000
                    && $0.fitR2
                        >= Self.minimumDecayFitR2
            }
            .map(\.rt60Seconds)
        let low = estimates
            .filter {
                $0.frequencyHz >= 63
                    && $0.frequencyHz <= 200
                    && $0.fitR2
                        >= Self.minimumDecayFitR2
            }
        return DecaySummary(
            estimates: estimates,
            midbandMedianSeconds:
                midband.isEmpty
                    ? nil
                    : median(midband),
            longestLowFrequency:
                low.max {
                    $0.rt60Seconds < $1.rt60Seconds
                }
        )
    }

    private func t20DerivedDecay(
        impulse: [Float],
        sampleRate: Double,
        directIndex: Int,
        centerFrequencyHz: Double
    ) -> (
        rt60Seconds: Double,
        fitR2: Double
    )? {
        guard sampleRate.isFinite,
              sampleRate > 0,
              centerFrequencyHz.isFinite,
              centerFrequencyHz > 0,
              directIndex >= 0,
              directIndex < impulse.count,
              impulse.count - directIndex
                >= Int(sampleRate * 0.06)
        else {
            return nil
        }

        // E21 S15 part 3f (G106): band-pass, Schroeder integration and the T20 fit run in the core.
        var rt60 = 0.0
        var r2 = 0.0
        let status = impulse.withUnsafeBufferPointer {
            n60_measure_band_decay_t20(
                $0.baseAddress, UInt64($0.count), sampleRate, UInt64(directIndex), centerFrequencyHz, 4.318,
                Self.minimumDecayFitR2, &rt60, &r2)
        }
        guard status == N60_MEASURE_OK else { return nil }
        return (rt60, r2)
    }

    private func aggregateLocalResponseContrast(
        _ positions: [RoomCorrectionMeasurementPosition],
        frequencyHz: Double
    ) -> Double? {
        let values = positions.compactMap {
            localResponseContrast(
                position: $0,
                frequencyHz: frequencyHz
            )
        }
        guard !values.isEmpty else { return nil }
        return median(values)
    }

    private func localResponseContrast(
        position: RoomCorrectionMeasurementPosition,
        frequencyHz: Double
    ) -> Double? {
        guard let center = stereoMagnitude(
            position: position,
            frequencyHz: frequencyHz
        ),
        let response = position.left.transferFunction
        else {
            return nil
        }
        return localContrast(
            position: position,
            frequencies: response.frequenciesHz,
            frequencyHz: frequencyHz,
            centerDB: center
        )
    }

    /// Centre level minus the median of the stereo levels within half an octave (at least six neighbours), from the
    /// core (`n60_measure_local_contrast_db`).
    private func localContrast(
        position: RoomCorrectionMeasurementPosition,
        frequencies: [Double],
        frequencyHz: Double,
        centerDB: Double
    ) -> Double? {
        // Only the half-octave window is interpolated (the core applies the same window); others read NaN.
        let lower = frequencyHz / 2.0.squareRoot()
        let upper = frequencyHz * 2.0.squareRoot()
        let values = frequencies.map {
            $0 >= lower && $0 <= upper
                ? stereoMagnitude(position: position, frequencyHz: $0) ?? .nan
                : .nan
        }
        var scratch = [Double](repeating: 0, count: values.count)
        var contrast = 0.0
        let status = frequencies.withUnsafeBufferPointer { f in
            values.withUnsafeBufferPointer { v in
                scratch.withUnsafeMutableBufferPointer {
                    n60_measure_local_contrast_db(
                        f.baseAddress, v.baseAddress, UInt64(f.count), frequencyHz, centerDB, 6,
                        $0.baseAddress, &contrast)
                }
            }
        }
        return status == N60_MEASURE_OK ? contrast : nil
    }

    private func prioritizedActions(
        from findings: [RoomTreatmentAdvisorFinding]
    ) -> [RoomTreatmentAdvisorActionPriority] {
        var scores:
            [RoomTreatmentAdvisorRemedy: Double] = [:]
        var rationales:
            [RoomTreatmentAdvisorRemedy: String] = [:]

        for finding in findings {
            guard finding.primaryRemedy != .noAction else {
                continue
            }
            let severityWeight: Double
            switch finding.severity {
            case .important: severityWeight = 3
            case .opportunity: severityWeight = 2
            case .information: severityWeight = 1
            }
            var primaryScore =
                severityWeight
                * max(finding.confidence, 0.1)
            if finding.kind == .measurementQuality {
                primaryScore += 6
            } else if finding.kind
                        == .measurementReadiness,
                      finding.primaryRemedy == .measureMore {
                primaryScore += 2
            }
            scores[finding.primaryRemedy, default: 0]
                += primaryScore
            if rationales[finding.primaryRemedy] == nil {
                rationales[finding.primaryRemedy] =
                    finding.recommendation
            }

            for remedy in finding.secondaryRemedies
                where remedy != .noAction {
                scores[remedy, default: 0]
                    += primaryScore * 0.30
                if rationales[remedy] == nil {
                    rationales[remedy] =
                        finding.recommendation
                }
            }
        }

        return scores
            .map {
                RoomTreatmentAdvisorActionPriority(
                    remedy: $0.key,
                    score: $0.value,
                    rationale:
                        rationales[$0.key]
                        ?? "Supported by the current measured findings."
                )
            }
            .sorted {
                if $0.score != $1.score {
                    return $0.score > $1.score
                }
                return $0.remedy.rawValue
                    < $1.remedy.rawValue
            }
            .prefix(3)
            .map { $0 }
    }

    private func strongestEarlyReflection(
        _ positions: [RoomCorrectionMeasurementPosition]
    ) -> (
        delayMilliseconds: Double,
        relativeLevelDB: Double,
        positionName: String,
        channelName: String
    )? {
        var best: (
            delayMilliseconds: Double,
            relativeLevelDB: Double,
            positionName: String,
            channelName: String
        )?

        for position in positions {
            let channels: [(String, RoomCorrectionChannelMeasurement)] = [
                ("Left", position.left),
                ("Right", position.right),
            ]
            for (channelName, measurement) in channels {
                guard let directSeconds =
                        measurement.quality.directArrivalSeconds,
                      directSeconds.isFinite,
                      directSeconds >= 0,
                      !measurement.impulseResponse.isEmpty else {
                    continue
                }
                let rate = position.sampleRate
                let directIndex = Int(
                    (directSeconds * rate).rounded()
                )
                guard directIndex >= 0,
                      directIndex < measurement
                        .impulseResponse.count else {
                    continue
                }

                // E21 S15 part 3f (G106): the window search runs in the core.
                var delayMilliseconds = 0.0
                var relative = 0.0
                let status = measurement.impulseResponse.withUnsafeBufferPointer {
                    n60_measure_early_reflection(
                        $0.baseAddress, UInt64($0.count), rate, UInt64(directIndex),
                        &delayMilliseconds, &relative)
                }
                guard status == N60_MEASURE_OK else { continue }

                if best == nil
                    || relative > best!.relativeLevelDB {
                    best = (
                        delayMilliseconds,
                        relative,
                        position.name,
                        channelName
                    )
                }
            }
        }
        return best
    }

    private func stereoMagnitude(
        position: RoomCorrectionMeasurementPosition,
        frequencyHz: Double
    ) -> Double? {
        guard let left = position.left.transferFunction,
              let right = position.right.transferFunction,
              let leftDB = interpolatedMagnitude(
                left,
                frequencyHz: frequencyHz
              ),
              let rightDB = interpolatedMagnitude(
                right,
                frequencyHz: frequencyHz
              ) else {
            return nil
        }
        return (leftDB + rightDB) * 0.5
    }

    private func interpolatedMagnitude(
        _ response: RoomCorrectionFrequencyResponse,
        frequencyHz: Double
    ) -> Double? {
        guard response.frequenciesHz.count
                == response.magnitudeDB.count else {
            return nil
        }
        var value = 0.0
        let status = response.frequenciesHz.withUnsafeBufferPointer { f in
            response.magnitudeDB.withUnsafeBufferPointer {
                n60_measure_log_interp_db(f.baseAddress, $0.baseAddress, UInt64(f.count), frequencyHz, &value)
            }
        }
        return status == N60_MEASURE_OK ? value : nil
    }

    private func median(_ values: [Double]) -> Double {
        var copy = values
        return copy.withUnsafeMutableBufferPointer {
            n60_measure_median($0.baseAddress, UInt64($0.count))
        }
    }
}
