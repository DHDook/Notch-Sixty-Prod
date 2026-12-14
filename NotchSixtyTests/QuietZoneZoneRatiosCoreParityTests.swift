import XCTest
@testable import NotchSixty

/// E21 S15 part 3p (G117 and the part 3l review notes): the Quiet Zone zone and virtual-design dB ratios, the bass-mode
/// edges, the path-band grid and the head-weight cap come from the core (anc_design ABI v5). The old Swift is kept here
/// as a private reference. Readouts and plan inputs only: nothing here arms, plays or enables a live ANC path.
final class QuietZoneZoneRatiosCoreParityTests: XCTestCase {
    /// The Swift that QuietZoneZones and QuietZoneVirtualDesign used before part 3p.
    private func referenceRatio(_ a: Double, _ b: Double) -> Double {
        20 * log10(max(a, 1.0e-15) / max(b, 1.0e-15))
    }

    func testFlooredRatioIsBitIdenticalToTheSwift() {
        var seed: UInt32 = 2_026
        func next() -> Double {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return pow(10, Double(seed >> 8) / Double(1 << 24) * 24 - 18)
        }
        var pairs: [(Double, Double)] = [(0, 1), (1, 0), (0, 0), (1e-16, 1e-14), (.infinity, 1), (1, .infinity), (.nan, 1),
                                         (1, .nan), (0.5, 0.5)]
        for _ in 0..<500 { pairs.append((next(), next())) }
        for (a, b) in pairs {
            let core = n60_anc_amplitude_ratio_db(a, b, 1.0e-15)
            let ref = referenceRatio(a, b)
            if ref.isNaN {
                XCTAssertTrue(core.isNaN, "\(a) / \(b)")
            } else {
                XCTAssertEqual(core.bitPattern, ref.bitPattern, "\(a) / \(b): \(core) vs \(ref)")
            }
            // The zone reduction is the negated ratio.
            if !ref.isNaN {
                let oldReduction = -20 * log10(max(a, 1.0e-15) / max(b, 1.0e-15))
                XCTAssertEqual((-n60_anc_amplitude_ratio_db(a, b, 1.0e-15)).bitPattern, oldReduction.bitPattern)
            }
        }
    }

    func testBassModeEdgesArePassedToTheCoreAndMatchTheOldClassification() {
        XCTAssertEqual(BassPlantConditioning.tikhonovStartDB, N60_ANC_BASS_TIKHONOV_START_DB)
        XCTAssertEqual(BassPlantConditioning.commonModeStartDB, N60_ANC_BASS_COMMON_START_DB)
        XCTAssertEqual(BassPlantConditioning.maximumLambdaScale, N60_ANC_BASS_MAX_LAMBDA_SCALE)
        func reference(_ db: Double) -> BassPlantConditioningMode {
            if !db.isFinite || db < 0 { return .commonMode }
            if db > 20 { return .commonMode }
            if db > 10 { return .tikhonov(lambdaScale: 1 + (10 - 1) * ((db - 10) / (20 - 10))) }
            return .free
        }
        // The mode is exact; the Tikhonov scale is compared within 1e-12 (seat_design.cpp is not built with
        // -ffp-contract=off, so 1 + 9t may be fused; that rounding predates part 3p).
        var db = -2.0
        while db <= 26 {
            switch (BassPlantConditioning.mode(forConditionDB: db), reference(db)) {
            case let (.tikhonov(a), .tikhonov(b)): XCTAssertEqual(a, b, accuracy: 1e-12, "\(db) dB")
            case let (core, ref): XCTAssertEqual(core, ref, "\(db) dB")
            }
            db += 0.125
        }
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(BassPlantConditioning.mode(forConditionDB: value), .commonMode)
        }
    }

    func testPathBandGridIsTheCoreGrid() {
        let old = (0...28).map { 20.0 * pow(10.0, Double($0) / 10.0) }.filter { $0 <= 505.0 }
        XCTAssertEqual(CombinedPathBandAnalyzer.centersHz, old)
        let h: [Float] = [0, 0, 1] + [Float](repeating: 0, count: 2_000)
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let bands = CombinedPathBandAnalyzer.analyze(impulseResponse: h, sampleRate: rate)
            XCTAssertEqual(bands.map(\.centerHz), CombinedPathBandAnalyzer.centersHz, "\(rate)")
        }
    }

    func testHeadNeighbourCountIsWithinTheCoreCap() {
        XCTAssertLessThanOrEqual(QuietZoneHeadSurvey.neighbourCount, Int(N60_ANC_HEAD_MAX_NEIGHBOURS))
    }

    func testUnusableSurveyIsNotReportedAsAQuietRoom() {
        let unusable = QuietZoneNoiseSurvey.report(bands: nil, coherence: nil)
        XCTAssertTrue(unusable.findings.isEmpty)
        XCTAssertTrue(unusable.maskingSuggestionHz.isEmpty)
        XCTAssertTrue(unusable.statements.contains(QuietZoneNoiseSurvey.unusableStatement))
        XCTAssertFalse(unusable.statements.contains { $0.hasPrefix("No steady low-frequency noise") })
        // An empty but computed survey still says there is little to cancel, and never the unusable line.
        let quiet = QuietZoneNoiseSurvey.report(bands: [], coherence: nil)
        XCTAssertFalse(quiet.statements.contains(QuietZoneNoiseSurvey.unusableStatement))
        XCTAssertTrue(quiet.statements.contains { $0.hasPrefix("No steady low-frequency noise") })
        let band = QuietZoneSurveyBand(centerHz: 50, levelDB: -20, spreadDB: 0.5, floorDB: -40)
        XCTAssertEqual(QuietZoneNoiseSurvey.report(bands: [band], coherence: nil),
                       QuietZoneNoiseSurvey.survey(bands: [band], coherence: nil))
    }
}
