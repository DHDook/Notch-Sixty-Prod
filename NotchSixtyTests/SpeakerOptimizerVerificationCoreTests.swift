import XCTest
@testable import NotchSixty

/// E21 S15 part 3h (G111): the post-apply verifiers' maths moved to the core. The deployed PEQ's expected magnitude
/// matches the flag-off Swift designer (`SpeakerOptimizerPEQBand`, the parity reference until FC deletes it) at the
/// eight standard rates; the ragged mean and the statistics keep the verifiers' error mapping.
final class SpeakerOptimizerVerificationCoreTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func grid(_ rate: Double) -> [Double] {
        stride(from: 0.0, to: 120.0, by: 1.0).map { 40 * pow(2, $0 / 12) }.filter { $0 < min(16_000, 0.45 * rate) }
    }

    func testPEQMagnitudeMatchesTheSwiftReferenceAtStandardRates() throws {
        let bands = [
            SpeakerOptimizerDeployedPEQBand(frequencyHz: 1_000, gainDB: -4.5, q: 1.4),
            SpeakerOptimizerDeployedPEQBand(frequencyHz: 180, gainDB: -2, q: 0.8),
            SpeakerOptimizerDeployedPEQBand(frequencyHz: 6_000, gainDB: -1.5, q: 3)
        ]
        for rate in rates {
            let f = grid(rate)
            let core = try SpeakerOptimizerVerificationCore.peqMagnitude(bands, frequencies: f, sampleRate: rate)
            let compiled = bands.compactMap {
                SpeakerOptimizerPEQBand.peak(centerHz: $0.frequencyHz, q: $0.q, gainDB: $0.gainDB, sampleRate: rate)
            }
            XCTAssertEqual(compiled.count, bands.count)
            for (i, hz) in f.enumerated() {
                let swift = compiled.reduce(0.0) { $0 + $1.magnitudeDB(at: hz, sampleRate: rate) }
                XCTAssertEqual(core[i], swift, accuracy: 1e-9, "\(rate) Hz at \(hz) Hz")
            }
        }
    }

    func testInvalidInputsMapToTheVerifierErrors() {
        let band = SpeakerOptimizerDeployedPEQBand(frequencyHz: 30_000, gainDB: -3, q: 1)
        XCTAssertThrowsError(try SpeakerOptimizerVerificationCore.peqMagnitude([band], frequencies: [1_000], sampleRate: 48_000)) {
            XCTAssertEqual($0 as? SpeakerOptimizerPostApplyVerificationError, .staleOrInvalidApplyReceipt)
        }
        XCTAssertThrowsError(try SpeakerOptimizerVerificationCore.firMagnitude([1], frequencies: [24_000], sampleRate: 48_000)) {
            XCTAssertEqual($0 as? SpeakerOptimizerPostApplyVerificationError, .invalidResponse)
        }
        let response = RoomCorrectionFrequencyResponse(frequenciesHz: [100, 1_000], magnitudeDB: [0, 10], phaseRadians: nil)
        XCTAssertThrowsError(try SpeakerOptimizerVerificationCore.meanResponse([response], frequencies: [50])) {
            XCTAssertEqual($0 as? SpeakerOptimizerPostApplyVerificationError, .invalidResponse)
        }
    }

    func testRaggedMeanAndStatistics() throws {
        let a = RoomCorrectionFrequencyResponse(frequenciesHz: [100, 1_000, 10_000], magnitudeDB: [0, 10, 20], phaseRadians: nil)
        let b = RoomCorrectionFrequencyResponse(frequenciesHz: [50, 500, 20_000], magnitudeDB: [1, 1, 1], phaseRadians: nil)
        let mean = try SpeakerOptimizerVerificationCore.meanResponse([a, b], frequencies: [100, 10_000])
        XCTAssertEqual(mean[0], 0.5, accuracy: 1e-12)
        XCTAssertEqual(mean[1], 10.5, accuracy: 1e-12)

        // A uniform 2 dB level change with a flat expected delta: the offset is fitted out, so tracking is 0.
        let f = grid(48_000)
        let before = f.map { 3 * sin(log2($0)) }
        let after = before.map { $0 + 2 }
        let stats = try SpeakerOptimizerVerificationCore.sourceStatistics(
            frequencies: f, expectedDelta: [Double](repeating: 0, count: f.count),
            before: [before], after: [after], persistent: Array(f.indices), smoothingOctaves: 1.0 / 3.0)
        XCTAssertEqual(stats.trackingRMSDB, 0, accuracy: 1e-12)
        XCTAssertEqual(stats.improvementDB, 0, accuracy: 1e-9)
        XCTAssertEqual(stats.protectedRegressionDB, 0)
    }
}
