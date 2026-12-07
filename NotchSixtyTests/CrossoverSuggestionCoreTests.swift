import XCTest
@testable import NotchSixty

/// E38 S11: the Swift wrappers of the crossover suggestion (`n60/correct.h` section 10). The core harness
/// `n60core_correct_suggest_test` covers the maths at the eight standard rates; these check the wrapping.
final class CrossoverSuggestionCoreTests: XCTestCase {
    /// One main and one sub at two seats: delayed direct sounds plus two decaying room modes.
    private func room(rate: Double) -> [[RoomCorrectionCore.SeatImpulseResponse]] {
        let frames = Int(rate * 0.3)
        let modes: [(hz: Double, gain: Double)] = [(42, 0.010), (67, -0.008)]
        let tau = 0.1 / log(1000.0)
        return (0..<2).map { source in
            (0..<2).map { seat in
                var ir = [Float](repeating: 0, count: frames)
                let arrival = (0.004 + 0.0027 * Double(source) + 0.0005 * Double(seat)) * rate
                ir[Int(arrival.rounded())] = 0.1
                var i = Int(arrival) + 1
                while i < frames {
                    let t = (Double(i) - arrival) / rate
                    if t > 6 * tau { break }
                    var value = 0.0
                    for (index, mode) in modes.enumerated() {
                        let sign = (seat + index) % 2 == 0 ? 1.0 : -0.7
                        value += mode.gain * sign * (48_000 / rate) * exp(-t / tau) * sin(2 * .pi * mode.hz * t)
                    }
                    ir[i] += Float(value)
                    i += 1
                }
                return .init(samples: ir, arrivalFrames: arrival, weight: 1)
            }
        }
    }

    func testBassSuggestionThroughTheWrapper() throws {
        let rate = 48_000.0
        let irs = room(rate: rate)
        let channels: [BassChannelSpec] = [.defaults(.main), .defaults(.sub)]
        let settings = BassOptimiserSettings(timingTier: .acoustic)
        let suggestion = try RoomCorrectionCore.suggestBassCrossover(irs: irs, channels: channels, sampleRate: rate, settings: settings)

        // Full-band mains and sub: the whole 40-120 Hz window on a 1/12-octave lattice.
        XCTAssertEqual(suggestion.reason, .ok)
        XCTAssertGreaterThanOrEqual(suggestion.rangeLowHz, Double(N60_CORRECT_SUGGEST_FLOOR_HZ))
        XCTAssertLessThanOrEqual(suggestion.rangeHighHz, Double(N60_CORRECT_SUGGEST_CAP_HZ))
        XCTAssertFalse(suggestion.candidates.isEmpty)
        // Lattice points on a range edge may sit a rounding step outside it.
        for candidate in suggestion.candidates {
            XCTAssertGreaterThanOrEqual(candidate.crossoverHz, suggestion.rangeLowHz * (1 - 1e-9), "\(suggestion.rangeLowHz)")
            XCTAssertLessThanOrEqual(candidate.crossoverHz, suggestion.rangeHighHz * (1 + 1e-9), "\(suggestion.rangeHighHz)")
        }
        let best = try XCTUnwrap(suggestion.candidates.map(\.scoreDB).min())
        let suggested = try XCTUnwrap(suggestion.suggestedHz)
        let chosen = try XCTUnwrap(suggestion.candidates.first { $0.crossoverHz == suggested })
        XCTAssertLessThanOrEqual(chosen.scoreDB, best + N60_CORRECT_SUGGEST_TIE_DB)
        XCTAssertEqual(suggestion.suggestedScoreDB, chosen.scoreDB)

        // The current crossover's score is the optimiser's own over the fixed 20-180 Hz fit band.
        var fixed = settings
        fixed.fitLowHz = N60_CORRECT_SUGGEST_FIT_LOW_HZ
        fixed.fitHighHz = N60_CORRECT_SUGGEST_FIT_HIGH_HZ
        fixed.filterHighHz = max(2 * fixed.crossoverHz, N60_CORRECT_SUGGEST_FIT_HIGH_HZ)
        let direct = try RoomCorrectionCore.optimiseBass(irs: irs, channels: channels, sampleRate: rate, settings: fixed)
        XCTAssertEqual(suggestion.currentScoreDB, direct.report.targetRMSAfterDB + direct.report.seatStdAfterDB)

        let again = try RoomCorrectionCore.suggestBassCrossover(irs: irs, channels: channels, sampleRate: rate, settings: settings)
        XCTAssertEqual(again, suggestion)
    }

    func testFamilyAndOrderReachTheOptimiser() throws {
        let rate = 48_000.0
        let irs = room(rate: rate)
        let channels: [BassChannelSpec] = [.defaults(.main), .defaults(.sub)]
        var settings = BassOptimiserSettings(timingTier: .acoustic)
        let legacy = try RoomCorrectionCore.optimiseBass(irs: irs, channels: channels, sampleRate: rate, settings: settings)

        settings.crossoverFamily = UInt32(N60_XOVER_FAMILY_LINKWITZ_RILEY)
        settings.crossoverOrder = 4
        let lr4 = try RoomCorrectionCore.optimiseBass(irs: irs, channels: channels, sampleRate: rate, settings: settings)
        XCTAssertEqual(lr4.report, legacy.report, "explicit LR4 is the legacy default")
        XCTAssertEqual(lr4.designs, legacy.designs)

        settings.crossoverOrder = 8
        let lr8 = try RoomCorrectionCore.optimiseBass(irs: irs, channels: channels, sampleRate: rate, settings: settings)
        XCTAssertNotEqual(lr8.report, legacy.report, "LR8 changes the optimiser result")

        settings.crossoverOrder = 3
        XCTAssertThrowsError(try RoomCorrectionCore.optimiseBass(irs: irs, channels: channels, sampleRate: rate, settings: settings)) {
            XCTAssertEqual($0 as? RoomCorrectionCore.CoreError, .status(N60_CORRECT_ERR_ARGUMENT))
        }
    }

    /// A driver as Butterworth edges: |H|^2 = 1 / (1 + (fc/f)^2n) per high-pass edge, 1 / (1 + (f/fc)^2n) per low-pass.
    private func way(highPass: Double, lowPass: Double?, levelDB: Double) -> CrossoverWayMeasurement {
        var frequencies: [Double] = []
        var levels: [Double] = []
        var f = 20.0
        while f <= 20_000 {
            var power = 1 / (1 + pow(highPass / f, 4))
            if let lowPass { power /= 1 + pow(f / lowPass, 4) }
            frequencies.append(f)
            levels.append(levelDB + 10 * log10(power))
            f *= pow(2, 1.0 / 24)
        }
        return CrossoverWayMeasurement(frequenciesHz: frequencies, levelDB: levels)
    }

    func testWaySuggestionThroughTheWrapper() throws {
        var ways = [way(highPass: 40, lowPass: 6_000, levelDB: 88), way(highPass: 1_200, lowPass: nil, levelDB: 92)]
        let free = try RoomCorrectionCore.suggestWayCrossovers(ways: ways)
        XCTAssertEqual(free.usableBands.count, 2)
        let woofer = try XCTUnwrap(free.usableBands[0])
        let tweeter = try XCTUnwrap(free.usableBands[1])
        let boundary = try XCTUnwrap(free.boundaries.first)
        XCTAssertEqual(free.boundaries.count, 1)
        XCTAssertEqual(boundary.reason, .ok)
        XCTAssertFalse(boundary.hasDistortionData)
        // LR4: a one-octave margin inside both usable bands.
        XCTAssertGreaterThanOrEqual(boundary.rangeLowHz, tweeter.lowerBound * 2 * (1 - 1e-12))
        XCTAssertLessThanOrEqual(boundary.rangeHighHz, woofer.upperBound / 2 * (1 + 1e-12))
        let suggested = try XCTUnwrap(boundary.suggestedHz)

        // The tweeter's lowest safe frequency is a floor (Q21).
        ways[1].lowestSafeHz = suggested * 1.1
        let floored = try RoomCorrectionCore.suggestWayCrossovers(ways: ways)
        XCTAssertTrue(floored.boundaries[0].candidates.allSatisfy { $0.crossoverHz >= suggested * 1.1 * (1 - 1e-12) })
        ways[1].lowestSafeHz = 10_000
        let refused = try RoomCorrectionCore.suggestWayCrossovers(ways: ways)
        XCTAssertEqual(refused.boundaries[0].reason, .aboveSafeFloor)
        XCTAssertNil(refused.boundaries[0].suggestedHz)
        ways[1].lowestSafeHz = 0

        // Harmonic curves turn on the distortion data flag.
        ways[1].harmonicFrequenciesHz = ways[1].frequenciesHz
        ways[1].harmonicDB = [ways[1].frequenciesHz.map { _ in N60_MEASURE_NO_DATA_DB }, ways[1].frequenciesHz.map { _ in -30 }]
        let distorted = try RoomCorrectionCore.suggestWayCrossovers(ways: ways)
        XCTAssertTrue(distorted.boundaries[0].hasDistortionData)
        XCTAssertTrue(distorted.boundaries[0].candidates.allSatisfy { $0.spreadDB > 0 && $0.scoreDB == $0.flatnessDB + $0.spreadDB })

        // Bad arguments throw.
        XCTAssertThrowsError(try RoomCorrectionCore.suggestWayCrossovers(ways: [ways[0]]))
        XCTAssertThrowsError(try RoomCorrectionCore.suggestWayCrossovers(ways: ways, orders: [5])) {
            XCTAssertEqual($0 as? RoomCorrectionCore.CoreError, .status(N60_CORRECT_ERR_ARGUMENT))
        }
    }
}
