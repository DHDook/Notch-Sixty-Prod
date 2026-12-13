import XCTest
@testable import NotchSixty

/// E4 S28: weightings, loudness estimate and survey classification. Pure maths on a third-octave spectrum, so
/// it is independent of device rate (the eight standard rates only change how the spectrum is measured, S16/S24).
final class QuietZoneNoiseSurveyTests: XCTestCase {
    /// Review fix (E21 S15 part 3l): a failed scratch allocation in the core makes the survey unusable (no bands),
    /// never a floor equal to the mean.
    func testScratchAllocationFailureGivesNoBands() {
        var accumulator = QuietZoneNoiseSurveyAccumulator()
        let spectrum = [100.0, 125, 160, 200].map {
            AmbientSpectrumBand(lowerFrequencyHz: $0 / 1.12, centerFrequencyHz: $0, upperFrequencyHz: $0 * 1.12, levelDBFS: -40)
        }
        for _ in 0..<QuietZoneNoiseSurveyAccumulator.minimumCount { accumulator.ingest(spectrum) }
        XCTAssertEqual(accumulator.bands(offsetDB: 0).count, 4)
        n60_anc_design_test_fail_alloc(1)
        defer { n60_anc_design_test_fail_alloc(0) }
        XCTAssertTrue(accumulator.bands(offsetDB: 0).isEmpty)
    }

    func testWeightingsMatchPublishedValues() {
        // IEC 61672 table values.
        let a: [(Double, Double)] = [(31.5, -39.4), (63, -26.2), (100, -19.1), (125, -16.1), (1000, 0), (4000, 1.0), (8000, -1.1)]
        for (f, v) in a { XCTAssertEqual(QuietZoneNoiseWeighting.aWeightingDB(f), v, accuracy: 0.15, "A \(f)") }
        let c: [(Double, Double)] = [(31.5, -3.0), (63, -0.8), (100, -0.3), (1000, 0), (8000, -3.0)]
        for (f, v) in c { XCTAssertEqual(QuietZoneNoiseWeighting.cWeightingDB(f), v, accuracy: 0.15, "C \(f)") }
    }

    func testBarkScaleAndThresholdLandmarks() {
        XCTAssertEqual(QuietZoneNoiseWeighting.bark(1000), 8.5, accuracy: 0.2)
        XCTAssertEqual(QuietZoneNoiseWeighting.thresholdInQuietDB(1000), 3.0, accuracy: 1.5)
        XCTAssertGreaterThan(QuietZoneNoiseWeighting.thresholdInQuietDB(50), 30)
    }

    func testLoudnessIsMonotonicAndNearTheLiteratureAnchors() {
        var last = 0.0
        for level in stride(from: 20.0, through: 90.0, by: 5.0) {
            let n = QuietZoneNoiseSurvey.loudness(bands: [(1000, level)])
            XCTAssertGreaterThan(n, last)
            last = n
        }
        let forty = QuietZoneNoiseSurvey.loudness(bands: [(1000, 40)])
        XCTAssertEqual(forty, 1.0, accuracy: 0.15)  // 40 phon is 1 sone
        let fifty = QuietZoneNoiseSurvey.loudness(bands: [(1000, 50)])
        XCTAssertGreaterThan(fifty / forty, 1.8)  // about double per 10 dB
        XCTAssertLessThan(fifty / forty, 2.6)
        let broad = QuietZoneNoiseSurvey.loudness(bands: [(1000, 60), (1250, 60), (800, 60)])
        XCTAssertGreaterThan(broad, QuietZoneNoiseSurvey.loudness(bands: [(1000, 60)]))
    }

    private func band(_ f: Double, _ level: Double, spread: Double = 0.5, floor: Double = 30) -> QuietZoneSurveyBand {
        QuietZoneSurveyBand(centerHz: f, levelDB: level, spreadDB: spread, floorDB: floor)
    }

    func testClassificationOfFixtureSpectra() {
        XCTAssertEqual(QuietZoneNoiseSurvey.classify(band(50, 60)), .cancellableTonal)
        XCTAssertEqual(QuietZoneNoiseSurvey.classify(band(50, 60, spread: 5)), .needsReference)
        XCTAssertEqual(QuietZoneNoiseSurvey.classify(band(50, 34)), .negligible)  // under 6 dB above floor
        XCTAssertEqual(QuietZoneNoiseSurvey.classify(band(10, 70)), .negligible)
        XCTAssertEqual(QuietZoneNoiseSurvey.classify(band(500, 60)), .aboveEnvelope)
    }

    func testSurveyPredictsReductionAndLowersAnnoyance() {
        let fan = [band(50, 65), band(100, 55, spread: 6), band(500, 50), band(1000, 40)]
        let none = QuietZoneNoiseSurvey.survey(bands: fan, coherence: nil)
        XCTAssertEqual(none.findings[0].predictedReductionDB, 25)  // capped
        XCTAssertEqual(none.findings[1].predictedReductionDB, 0)   // no reference surveyed
        XCTAssertEqual(none.maskingSuggestionHz, [500, 1000])
        XCTAssertLessThan(none.predictedAfter.loudnessSone, none.before.loudnessSone)
        XCTAssertLessThan(none.predictedAfter.dBC, none.before.dBC)
        XCTAssertTrue(none.before.isEstimate)

        let withReference = QuietZoneNoiseSurvey.survey(bands: fan, coherence: 0.9)
        XCTAssertGreaterThan(withReference.findings[1].predictedReductionDB, 0)
        XCTAssertLessThanOrEqual(withReference.findings[1].predictedReductionDB, 25)  // bounded by excess
        XCTAssertLessThan(withReference.predictedAfter.loudnessSone, none.predictedAfter.loudnessSone)
    }

    func testLowFrequencyIndicatorAndHonestStatements() {
        let rumble = QuietZoneNoiseSurvey.annoyance(bands: [(40, 70), (50, 70), (63, 70)])
        XCTAssertTrue(rumble.isLowFrequencyDominated)
        let hiss = QuietZoneNoiseSurvey.annoyance(bands: [(1000, 50), (2000, 50), (4000, 50)])
        XCTAssertFalse(hiss.isLowFrequencyDominated)

        let quiet = QuietZoneNoiseSurvey.survey(bands: [band(1000, 45)], coherence: nil)
        XCTAssertTrue(quiet.statements.contains { $0.contains("little for Quiet Zone to cancel") })
        XCTAssertTrue(quiet.statements.first!.contains("150 Hz"))
        XCTAssertTrue(quiet.statements.last!.contains("estimates"))
        XCTAssertEqual(QuietZoneNoiseSurvey.shortfallDB(predicted: 20, achieved: 14), 6)
        XCTAssertEqual(QuietZoneNoiseSurvey.nearFieldGuidance.count, 3)
    }
}

/// E4 S28 wiring: ambient snapshots accumulate into the survey the card and report read.
@MainActor
final class QuietZoneNoiseSurveyControllerTests: XCTestCase {
    private func snapshot(_ levels: [Double: Double], spl: Double? = nil) -> AmbientAnalysisSnapshot {
        AmbientAnalysisSnapshot(
            sampleRate: 48_000, analyzedFrames: 48_000, separationMode: .microphoneOnly, separationConfidence: 0,
            predictionGain: nil, microphoneLevelDBFS: -40, predictedPlaybackLevelDBFS: nil,
            ambientLevelDBFS: -40, ambientLevelDBSPL: spl, stationarityScore: 1, periodicityScore: 1,
            periodicFrequencyHz: nil, lowFrequencyEnergyFraction: 1, cancellationCandidateScore: 1,
            character: .tonal,
            spectrum: levels.sorted { $0.key < $1.key }.map {
                AmbientSpectrumBand(lowerFrequencyHz: $0.key * 0.89, centerFrequencyHz: $0.key,
                                    upperFrequencyHz: $0.key * 1.12, levelDBFS: $0.value)
            },
            tonalComponents: [])
    }

    func testNoReportUntilEnoughReadings() {
        let c = QuietZoneNoiseSurveyController()
        for _ in 0..<(QuietZoneNoiseSurveyAccumulator.minimumCount - 1) { c.ingest(snapshot([50: -30])) }
        XCTAssertNil(c.report)
    }

    func testSPLOffsetApplies() throws {
        let c = QuietZoneNoiseSurveyController()
        for _ in 0..<20 { c.ingest(snapshot([50: -20, 100: -60], spl: 74)) }  // offset 114 dB
        XCTAssertTrue(c.isCalibratedToSPL)
        let report = try XCTUnwrap(c.report)
        let f50 = try XCTUnwrap(report.findings.first { $0.centerHz == 50 })
        XCTAssertEqual(f50.levelDB, 94, accuracy: 0.01)
        XCTAssertEqual(f50.noiseClass, .cancellableTonal)  // 40 dB above its neighbour, steady
        XCTAssertEqual(f50.predictedReductionDB, QuietZoneNoiseSurvey.maximumTonalReductionDB, accuracy: 0.01)
    }

    func testFluctuatingLowBandNeedsReferenceAndReportCarriesPredictions() throws {
        let c = QuietZoneNoiseSurveyController()
        for i in 0..<20 { c.ingest(snapshot([63: i.isMultiple(of: 2) ? -10 : -30, 80: -60, 50: -60])) }
        XCTAssertFalse(c.isCalibratedToSPL)
        let report = try XCTUnwrap(c.report)
        XCTAssertEqual(report.findings.first { $0.centerHz == 63 }?.noiseClass, .needsReference)
        c.reset()
        XCTAssertNil(c.report)
    }

    private func designSurvey(_ coherences: [Double: Double]) -> QuietZoneFeedForwardDesignSurvey {
        QuietZoneFeedForwardDesignSurvey(
            projectID: UUID(), microphoneStableID: "mic", errorChannel: 0, referenceChannel: 1,
            sampleRate: 48_000, capturedAt: Date(timeIntervalSince1970: 0), segments: 16,
            bands: coherences.sorted { $0.key < $1.key }.map {
                QuietZoneFeedForwardSurveyBand(
                    frequencyHz: $0.key, referenceToSeat: ActiveQuietZoneComplex(real: 1, imaginary: 0),
                    coherence: $0.value)
            })
    }

    func testBroadbandCoherenceIsTheMeanInTheCancellationBand() throws {
        XCTAssertNil(QuietZoneNoiseSurveyController.broadbandCoherence(of: nil))
        XCTAssertNil(QuietZoneNoiseSurveyController.broadbandCoherence(of: designSurvey([500: 0.99])))
        let mean = try XCTUnwrap(QuietZoneNoiseSurveyController.broadbandCoherence(
            of: designSurvey([10: 0.1, 40: 0.8, 100: 0.9, 500: 0.2])))
        XCTAssertEqual(mean, 0.85, accuracy: 1e-12)
    }

    func testSurveyCoherenceFeedsTheReferencePrediction() throws {
        let c = QuietZoneNoiseSurveyController()
        for i in 0..<20 { c.ingest(snapshot([63: i.isMultiple(of: 2) ? -10 : -30, 80: -60, 50: -60])) }
        let before = try XCTUnwrap(c.report?.findings.first { $0.centerHz == 63 })
        XCTAssertEqual(before.predictedReductionDB, 0)
        c.setCoherence(0.9)
        let after = try XCTUnwrap(c.report?.findings.first { $0.centerHz == 63 })
        XCTAssertGreaterThan(after.predictedReductionDB, 0)
        c.setCoherence(nil)
        XCTAssertEqual(c.report?.findings.first { $0.centerHz == 63 }?.predictedReductionDB, 0)
    }
}
