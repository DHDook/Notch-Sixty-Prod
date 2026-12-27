import XCTest
@testable import NotchSixty

/// E33 G119: what the graph plays is what the equalizer draws, for every pass and shelf slope. The path is the
/// production one: `EQBand` -> `makeGraphSnapshotStorage` -> `UnifiedGraphTranslator` -> an impulse through the core,
/// divided by the same graph with no band.
@MainActor
final class EQPlayedSlopeTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func impulse(_ bands: [EQBand], rate: Double, frames: Int) throws -> [Float] {
        var eq = StereoEQConfiguration()
        eq.linkedBands = bands
        let storage = try eq.makeGraphSnapshotStorage(
            sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(),
            playbackConfiguration: PlaybackControlConfiguration(), dynamicsExtrasEnabled: false)
        let configuration = try XCTUnwrap(
            UnifiedGraphTranslator.stereoConfiguration(snapshot: &storage.value, sampleRate: rate))
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        var out: [Float] = []
        out.reserveCapacity(frames)
        var block = [Float](repeating: 0, count: 512)
        block[0] = 0.125
        while out.count < frames {
            out += try host.processOffline(input: [block, block], frames: 512)[0]
            block[0] = 0
        }
        return out
    }

    private func magnitude(_ samples: [Float], rate: Double, hz: Double) -> Double {
        let step = 2 * Double.pi * hz / rate
        let (cosine, sine) = (cos(step), sin(step))
        var (re, im, c, s) = (0.0, 0.0, 1.0, 0.0)
        for sample in samples {
            re += Double(sample) * c
            im -= Double(sample) * s
            (c, s) = (c * cosine - s * sine, s * cosine + c * sine)
        }
        return (re * re + im * im).squareRoot()
    }

    /// Largest |played - drawn| in dB over two octaves each side of the corner, where the curve is inside -40...40 dB.
    private func worstError(_ band: EQBand, rate: Double, drawnAs: EQBand? = nil, flat: [Float]) throws -> Double {
        let played = try impulse([band], rate: rate, frames: flat.count)
        let program = ProductionEQResponseMath.compile(bands: [drawnAs ?? band], sampleRate: rate)
        var worst = 0.0
        for ratio in [0.25, 0.5, 1.0, 2.0, 4.0] {
            let hz = band.frequencyHz * ratio
            let drawn = ProductionEQResponseMath.responseDB(program: program, sampleRate: rate, frequencyHz: hz)
            guard abs(drawn) <= 40 else { continue }
            let heard = 20 * log10(magnitude(played, rate: rate, hz: hz) / magnitude(flat, rate: rate, hz: hz))
            worst = max(worst, abs(heard - drawn))
        }
        return worst
    }

    private func check(_ bands: [EQBand], rates: [Double] = EQPlayedSlopeTests.rates, label: String) throws {
        var worst = (error: 0.0, at: "")
        for rate in rates {
            let frames = Int(rate * (bands.contains { $0.frequencyHz < 100 } ? 1.0 : 0.05))
            let flat = try impulse([], rate: rate, frames: frames)
            for band in bands {
                let error = try worstError(band, rate: rate, flat: flat)
                if error > worst.error {
                    worst = (error, "\(band.type.rawValue) \(band.slope.rawValue) dB, \(band.frequencyHz) Hz, \(rate)")
                }
            }
        }
        print("EQPlayedSlopeTests \(label): worst \(worst.error) dB at \(worst.at)")
        XCTAssertLessThan(worst.error, 0.05, worst.at)
    }

    /// Every slope of one type. A 12 dB pass filter keeps the band's Q (G123), so its Q here is Butterworth's.
    private func everySlope(_ type: EQFilterType, gainDB: Double, hz: Double = 1_000) -> [EQBand] {
        EQFilterSlope.allCases.map { EQBand(type: type, frequencyHz: hz, gainDB: gainDB, q: 0.707, slope: $0) }
    }

    func testLowPassPlaysTheDrawnCurveAtEverySlope() throws {
        try check(everySlope(.lowPass, gainDB: 0), label: "low pass")
    }

    func testHighPassPlaysTheDrawnCurveAtEverySlope() throws {
        try check(everySlope(.highPass, gainDB: 0), label: "high pass")
    }

    func testLowShelfPlaysTheDrawnCurveAtEverySlope() throws {
        try check(everySlope(.lowShelf, gainDB: 9), label: "low shelf")
    }

    func testHighShelfPlaysTheDrawnCurveAtEverySlope() throws {
        try check(everySlope(.highShelf, gainDB: -9), label: "high shelf")
    }

    func testLowCornersStayAccurate() throws {
        let bands = [EQFilterSlope.db6, .db18, .db24].flatMap { slope in
            [EQBand(type: .lowPass, frequencyHz: 20, q: 0.707, slope: slope),
             EQBand(type: .highPass, frequencyHz: 20, q: 0.707, slope: slope),
             EQBand(type: .lowShelf, frequencyHz: 20, gainDB: 9, q: 0.707, slope: slope)]
        }
        try check(bands, rates: [44_100, 384_000], label: "20 Hz")
    }

    func testMatchedTiltAndAChosenShelfQPlayTheDrawnCurve() throws {
        var matched = EQBand(type: .lowPass, frequencyHz: 1_000, q: 1.4)
        matched.filterMethod = .matched
        var bell = EQBand(type: .peaking, frequencyHz: 1_000, gainDB: 6, q: 2)
        bell.filterMethod = .matched
        try check([matched, bell, EQBand(type: .tilt, frequencyHz: 1_000, gainDB: 8),
                   EQBand(type: .lowShelf, frequencyHz: 1_000, gainDB: 9, q: 1.2),
                   EQBand(type: .highShelf, frequencyHz: 1_000, gainDB: 9, q: 1.2, slope: .db24)],
                  label: "matched, tilt, shelf Q")
    }

    /// G123 (owner question): the Q control of a 12 dB pass filter is heard, as before; the curve draws Butterworth.
    func testTwelveDecibelPassKeepsTheChosenQ() throws {
        let rate = 48_000.0
        let band = EQBand(type: .lowPass, frequencyHz: 1_000, q: 2)
        let played = try impulse([band], rate: rate, frames: 4_800)
        let flat = try impulse([], rate: rate, frames: 4_800)
        let atCorner = 20 * log10(magnitude(played, rate: rate, hz: 1_000) / magnitude(flat, rate: rate, hz: 1_000))
        XCTAssertEqual(atCorner, 20 * log10(2), accuracy: 0.05)
    }

    // MARK: first-order sections (core types 11...14)

    private func stereoSpec(_ band: EQBand, rate: Double) throws -> UnifiedGraphSpec {
        var eq = StereoEQConfiguration()
        eq.linkedBands = [band]
        let storage = try eq.makeGraphSnapshotStorage(
            sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(),
            playbackConfiguration: PlaybackControlConfiguration(), dynamicsExtrasEnabled: false)
        return try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &storage.value, sampleRate: rate)).makeSpec()
    }

    /// Dragging the corner of a 6 dB or 18 dB band posts live parameters, also at a low corner and the highest rate.
    func testDraggingAnOddSlopeCornerAppliesToTheRunningGraph() throws {
        for type in [EQFilterType.lowPass, .highPass, .lowShelf, .highShelf] {
            for slope in [EQFilterSlope.db6, .db18] {
                for (rate, hz) in [(48_000.0, 1_000.0), (384_000.0, 20.0)] {
                    var band = EQBand(type: type, frequencyHz: hz, gainDB: 9, slope: slope)
                    let host = try UnifiedGraphHost(spec: try stereoSpec(band, rate: rate))
                    band.frequencyHz = hz * 1.1
                    guard case .posted = try host.apply(try stereoSpec(band, rate: rate)) else {
                        return XCTFail("\(type.rawValue) \(slope.rawValue) dB at \(hz) Hz, \(rate) was not a live post")
                    }
                }
            }
        }
    }

    /// The wide-session paths (program curve and group lists) take first-order sections as one slot each.
    func testWideSessionsCarryFirstOrderSections() throws {
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
        let centre = try XCTUnwrap(shape.centerLane)
        var eq = StereoEQConfiguration()
        let bands = (0..<16).map { EQBand(type: .lowPass, frequencyHz: 8_000 + Double($0) * 100, slope: .db6) }
        eq.setGroupBands(bands, for: .centre, roleCodes: shape.roleCodes)
        let groups = try eq.groupCurves(shape: shape, sampleRate: 48_000)
        XCTAssertEqual(groups.first?.sections.map(\.type), Array(repeating: 13, count: 16))

        var stereo = UnifiedGraphConfiguration(sampleRate: 48_000, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        stereo.lanes[0].eq = groups[0].sections
        stereo.lanes[1].eq = groups[0].sections
        var configuration = UnifiedGraphTranslator.multichannelConfiguration(
            sampleRate: 48_000, programChannels: shape.laneCount, subwoofers: [])
        configuration.orderPolicy = .canonical
        configuration.programDSP = UnifiedGraphProgramDSP(stereo: stereo, shape: shape, eqMode: .linked, groupEQ: groups)
        let spec = try configuration.makeSpec()
        let onCentre = spec.stages.filter { $0.kind == N60_STAGE_PEQ.rawValue && $0.laneA == UInt32(centre) }
        XCTAssertEqual(onCentre.map { $0.params.count }, [64, 64])
        XCTAssertNoThrow(try UnifiedGraphHost(spec: spec))
    }

    /// An exported first-order section stays first order.
    func testExportKeepsFirstOrderSections() throws {
        for (type, filter) in [(Float(11), EQFilterType.lowShelf), (12, .highShelf), (13, .lowPass), (14, .highPass)] {
            let band = try XCTUnwrap(APOExportWriter.band(type: type, hz: 1_000, gainDB: 6, q: 0.7071))
            XCTAssertEqual(band.type, filter)
            XCTAssertEqual(band.slope, .db6)
            let section = try XCTUnwrap(MiniDSPWriter.design(band, rate: 48_000))
            XCTAssertEqual(section.b2, 0)
            XCTAssertEqual(section.a2, 0)
        }
    }
}
