import Foundation

struct ActiveQuietZoneSpatialPhaseCapture: Equatable, Sendable {
    var positionID: UUID
    var epoch: UUID
    var firstSampleIndex: UInt64
    var frameCount: Int
    var sampleRate: Double
    var frequencyHz: Double
    var detectedFrequencyHz: Double
    var stationaryScore: Double
    var phasorInSharedMicClock: ActiveQuietZoneComplex
}

/// This is a ONE-microphone sequential survey. Complex phase measurements
/// are valid across positions only while microphone frames share one input
/// sample clock, the external tone remains sufficiently stationary and the
/// final anchor revisit closes the phase loop.
struct ActiveQuietZoneSpatialSurveyBuilder: Sendable {
    private let planner = ActiveQuietZonePlanner()

    /// Sub-bin refinement for a strong isolated LF tone. The existing ambient
    /// detector supplies only a coarse FFT-bin peak, which is insufficient for
    /// comparing microphone phases after moving the sensor.
    func refinedToneFrequency(
        samples: [Float],
        sampleRate: Double,
        near coarseFrequencyHz: Double
    ) throws -> Double {
        guard samples.count >= 8_192,
              sampleRate.isFinite, sampleRate > 8_000,
              coarseFrequencyHz.isFinite,
              (20...150).contains(coarseFrequencyHz)
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
        // E21 S15 part 3e (G104): the Hann single-bin scan and parabolic peak run in the core.
        var refined = 0.0
        guard n60_aqz_refine_tone_hz(
            samples, UInt32(samples.count), sampleRate, coarseFrequencyHz, &refined
        ) == N60_ANC_DESIGN_OK
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
        return refined
    }

    func capture(
        positionID: UUID,
        epoch: UUID,
        firstSampleIndex: UInt64,
        samples: [Float],
        sampleRate: Double,
        frequencyHz: Double,
        detectedFrequencyHz: Double,
        tonalProminenceDB: Double,
        stationaryScore: Double
    ) throws -> ActiveQuietZoneSpatialPhaseCapture {
        guard sampleRate.isFinite, sampleRate > 8_000,
              (20...150).contains(frequencyHz),
              detectedFrequencyHz.isFinite,
              abs(detectedFrequencyHz - frequencyHz) <= 0.10,
              tonalProminenceDB.isFinite,
              tonalProminenceDB >= 12,
              stationaryScore.isFinite,
              stationaryScore >= 0.85,
              samples.count >= 8_192,
              samples.allSatisfy({ $0.isFinite })
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }

        let local = try planner.tonePhasor(
            samples: samples, frequencyHz: frequencyHz,
            sampleRate: sampleRate
        )
        guard local.magnitude >= 1.0e-7 else {
            throw ActiveQuietZoneSpatialError.inadequatePhaseReference
        }
        return ActiveQuietZoneSpatialPhaseCapture(
            positionID: positionID, epoch: epoch,
            firstSampleIndex: firstSampleIndex,
            frameCount: samples.count,
            sampleRate: sampleRate,
            frequencyHz: frequencyHz,
            detectedFrequencyHz: detectedFrequencyHz,
            stationaryScore: stationaryScore,
            phasorInSharedMicClock: ActiveQuietZoneComplex(n60_aqz_shared_clock_phasor(
                local.core, frequencyHz, firstSampleIndex, sampleRate))
        )
    }

    /// Caller provides two distinct, non-overlapping windows per position in
    /// [anchor, other seats..., anchor] order, with a return to the physical
    /// anchor. Neither averaging nor a checkbox can override failure of
    /// repeated-window phase/coherence and anchor-closure tests.
    func finish(
        calibration: ActiveQuietZoneSpatialCalibration,
        captures: [ActiveQuietZoneSpatialPhaseCapture],
        now: Date = Date()
    ) throws -> ActiveQuietZoneSpatialToneSurvey {
        let other = calibration.positions.map(\.id).filter {
            $0 != calibration.anchorPositionID
        }
        let required = [calibration.anchorPositionID] + other
            + [calibration.anchorPositionID]
        guard captures.count == required.count * 2,
              captures.count >= 6,
              captures.count <= 12
        else { throw ActiveQuietZoneSpatialError.insufficientPositions }
        for (index, positionID) in required.enumerated() {
            guard captures[2 * index].positionID == positionID,
                  captures[2 * index + 1].positionID == positionID
            else { throw ActiveQuietZoneSpatialError.mismatchedAnchor }
        }
        guard let first = captures.first,
              let last = captures.last,
              first.epoch == last.epoch,
              captures.allSatisfy({
                $0.epoch == first.epoch
                    && abs($0.sampleRate - calibration.sampleRate) < 0.5
                    && abs($0.frequencyHz - first.frequencyHz) < 0.001
              }),
              captures.map(\.firstSampleIndex)
                .elementsEqual(captures.map(\.firstSampleIndex).sorted()),
              last.firstSampleIndex > first.firstSampleIndex,
              Double(last.firstSampleIndex - first.firstSampleIndex)
                  / first.sampleRate < 180
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }

        var averages: [UUID: ActiveQuietZoneComplex] = [:]
        var pairCoherence: [UUID: Double] = [:]
        var pairPhaseError: [UUID: Double] = [:]
        var maximumDrift: [UUID: Double] = [:]
        for (index, id) in required.enumerated() {
            let a = captures[index * 2]
            let b = captures[index * 2 + 1]
            // Do not count overlapping windows as independent repeated
            // evidence. Each observation must begin after its predecessor.
            let minimumWindowAdvance = UInt64(a.frameCount)
            var pair = n60_aqz_phasor_pair()
            guard b.firstSampleIndex > a.firstSampleIndex,
                  b.firstSampleIndex - a.firstSampleIndex
                    >= minimumWindowAdvance,
                  n60_aqz_phasor_pair_stats(
                      a.phasorInSharedMicClock.core, b.phasorInSharedMicClock.core, &pair
                  ) == N60_ANC_DESIGN_OK
            else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }

            let angle = pair.angleRadians
            let coherence = pair.coherence
            guard angle <= calibration.settings.maximumPhaseClosureRadians,
                  pair.variationDB <= 1.0,
                  coherence >= calibration.settings.minimumCoherence
            else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }

            let average = ActiveQuietZoneComplex(pair.average)
            averages[id] = average
            pairCoherence[id] = min(pairCoherence[id] ?? 1, coherence)
            pairPhaseError[id] = max(pairPhaseError[id] ?? 0, angle)
            maximumDrift[id] = max(maximumDrift[id] ?? 0,
                abs(a.detectedFrequencyHz - first.frequencyHz),
                abs(b.detectedFrequencyHz - first.frequencyHz))
        }

        // Validate that returning to the original physical microphone
        // location yields the same coherent source phasor.
        var anchorClosure = n60_aqz_anchor_closure()
        guard n60_aqz_anchor_closure_stats(
            captures[0].phasorInSharedMicClock.core,
            captures[1].phasorInSharedMicClock.core,
            captures[captures.count - 2].phasorInSharedMicClock.core,
            captures[captures.count - 1].phasorInSharedMicClock.core,
            &anchorClosure
        ) == N60_ANC_DESIGN_OK
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }
        let closure = anchorClosure.closureRadians
        guard closure <= calibration.settings.maximumPhaseClosureRadians,
              anchorClosure.amplitudeDriftDB <= 1.0,
              let anchor = averages[calibration.anchorPositionID],
              anchor.magnitude > 1.0e-9
        else { throw ActiveQuietZoneSpatialError.inadequatePhaseReference }

        let evidence = try calibration.positions.map { position -> ActiveQuietZoneSpatialDisturbance in
            guard let phasor = averages[position.id] else {
                throw ActiveQuietZoneSpatialError.invalidSurvey
            }
            let ratio = position.id == calibration.anchorPositionID
                ? ActiveQuietZoneComplex(real: 1, imaginary: 0)
                : phasor / anchor
            return ActiveQuietZoneSpatialDisturbance(
                positionID: position.id,
                ratioToAnchor: ratio,
                coherence: min(pairCoherence[position.id] ?? 0,
                               anchorClosure.closureCoherence),
                phaseClosureRadians: max(pairPhaseError[position.id] ?? 0,
                                          closure),
                frequencyDriftHz: maximumDrift[position.id] ?? 0
            )
        }
        let survey = ActiveQuietZoneSpatialToneSurvey(
            frequencyHz: first.frequencyHz,
            capturedAt: now,
            commonPhaseReferenceValidated: true,
            disturbances: evidence
        )
        var check = calibration
        check.surveys = [survey]
        _ = try check.validatedSurvey(for: first.frequencyHz)
        return survey
    }
}
