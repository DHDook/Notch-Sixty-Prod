import XCTest
@testable import NotchSixty

/// E38 S1 (G1, Q8): the Signal generator card's White, Pink and Periodic pink play band-limited 10 Hz to 20 kHz with the
/// top capped at 0.45 fs, at every standard rate; the System Setup Level step's pink carries the same cap.
final class SignalGeneratorCardBandTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    func testCardChoicesMapToBandKinds() {
        var s = SignalGeneratorSettings()
        s.kind = .white
        XCTAssertEqual(s.cardPlayback.kind, .bandWhite)
        s.kind = .pink
        XCTAssertEqual(s.cardPlayback.kind, .bandLimitedPink)
        s.kind = .periodicPink
        XCTAssertEqual(s.cardPlayback.kind, .periodicBandPink)
        XCTAssertEqual(s.cardPlayback.periodFrames, s.periodFrames)
        for kind in [SignalGeneratorSettings.Kind.white, .pink, .periodicPink] {
            s.kind = kind
            XCTAssertEqual(s.cardPlayback.lowHz, 10)
            XCTAssertEqual(s.cardPlayback.highHz, 20_000)
            XCTAssertTrue(s.cardPlayback.capsHighEdgeAtRate)
        }
        // Band-limited pink and Sine keep what the user chose.
        s.kind = .bandLimitedPink
        s.selectBand(centerHz: 1_000, bandFraction: 3)
        XCTAssertEqual(s.cardPlayback, s)
        s.kind = .sine
        XCTAssertEqual(s.cardPlayback, s)
    }

    func testCardNoiseIsValidAndCappedAtEveryRate() throws {
        for kind in [SignalGeneratorSettings.Kind.white, .pink, .periodicPink] {
            var s = SignalGeneratorSettings()
            s.kind = kind
            let played = s.cardPlayback
            for rate in Self.rates {
                let params = try XCTUnwrap(played.stageParams(active: true, sampleRate: rate), "\(kind) \(rate)")
                XCTAssertEqual(params[0], Float(played.kind.rawValue))
                XCTAssertEqual(params[4], 10)
                let expectedHigh = min(20_000, (0.45 * rate).rounded(.down))
                XCTAssertEqual(params[5], Float(expectedHigh), "\(kind) \(rate)")
                XCTAssertLessThanOrEqual(Double(params[5]), 0.45 * rate)
                XCTAssertLessThanOrEqual(Double(params[5]), 20_000)
            }
        }
    }

    func testBandKindRawValuesMatchTheCore() {
        XCTAssertEqual(UInt32(SignalGeneratorSettings.Kind.periodicBandPink.rawValue), UInt32(N60_GENERATOR_PERIODIC_BAND_PINK))
        XCTAssertEqual(UInt32(SignalGeneratorSettings.Kind.bandWhite.rawValue), UInt32(N60_GENERATOR_BAND_WHITE))
    }

    func testBandKindsValidateEdgesAndPeriod() {
        var s = SignalGeneratorSettings()
        s.kind = .periodicBandPink
        s.lowHz = 20
        s.highHz = 20_000
        s.periodFrames = 65_536
        XCTAssertNotNil(s.stageParams(active: true, sampleRate: 48_000))
        s.periodFrames = 65_535
        XCTAssertNil(s.stageParams(active: true, sampleRate: 48_000))
        s.periodFrames = 128
        XCTAssertNil(s.stageParams(active: true, sampleRate: 48_000))
        s.periodFrames = 65_536
        s.lowHz = 5
        XCTAssertNil(s.stageParams(active: true, sampleRate: 48_000))
        s.lowHz = 19_500
        XCTAssertNil(s.stageParams(active: true, sampleRate: 48_000), "edges closer than 1.05x")
        s.kind = .bandWhite
        s.lowHz = 10
        XCTAssertNotNil(s.stageParams(active: true, sampleRate: 44_100), "the band kinds always cap the top")
        s.lowHz = 19_900
        XCTAssertNil(s.stageParams(active: true, sampleRate: 44_100), "low edge above the capped top")
    }

    func testUncappedBandLimitedPinkKeepsItsExactEdges() {
        var s = SignalGeneratorSettings()
        s.kind = .bandLimitedPink
        s.lowHz = 20
        s.highHz = 20_000
        XCTAssertNil(s.stageParams(active: true, sampleRate: 44_100), "callers that do not opt in still get the 0.45 fs check")
        s.capsHighEdgeAtRate = true
        XCTAssertEqual(s.stageParams(active: true, sampleRate: 44_100)?[5], Float((0.45 * 44_100).rounded(.down)))
    }

    func testLevelStepPinkIsCappedAtEveryRate() throws {
        for rate in Self.rates {
            let settings = SystemSetupLevelPlan().generatorSettings(sampleRate: rate)
            XCTAssertEqual(settings.kind, .bandLimitedPink)
            XCTAssertLessThanOrEqual(settings.highHz, 0.45 * rate, "\(rate)")
            XCTAssertLessThanOrEqual(settings.highHz, 20_000, "\(rate)")
            XCTAssertNotNil(settings.stageParams(active: true, sampleRate: rate), "\(rate)")
        }
    }
}
