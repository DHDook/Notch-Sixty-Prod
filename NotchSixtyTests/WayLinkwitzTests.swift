import XCTest
@testable import NotchSixty

/// E8 S16 part 2 (`e8.active-commissioning`): the Linkwitz transform per way (G9) and the boost guard that counts it and
/// a way's linearisation (G15), from the editor model to rendered audio, at the eight standard rates.
///
/// Derivation: Linkwitz, "Active crossover networks for noncoincident drivers" / "Loudspeaker transform" (1980): the
/// transform divides the driver's pole pair (f0, Q0) out and installs (fp, Qp); the digital form is the bilinear
/// transform with pre-warped corners. The reference below is the core's digital design in deviation form
/// (`N60BiquadDesignLinkwitzTransformDeviation`) evaluated on the unit circle; the guard evaluates the analog form.
@MainActor
final class WayLinkwitzTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    private func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: i) }
    private let sealedBox = RoutingLinkwitz(f0Hz: 80, q0: 0.9, fpHz: 40, qp: 0.5)

    private func context(rate: Double, enforce: Bool = true) -> SpeakerRoutingContext {
        SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate, enforceDriverRoles: enforce)
    }

    private func config(_ way: RoutedWay) -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(speakers: [RoutedSpeaker(name: "L", source: .program(0), ways: [way])])
    }

    /// Digital response magnitude (dB) of the core's Linkwitz design at `hz`.
    private func referenceDB(_ lt: RoutingLinkwitz, atHz hz: Double, rate: Double) throws -> Double {
        var v = [Double](repeating: 0, count: 5)
        XCTAssertTrue(N60BiquadDesignLinkwitzTransformDeviation(rate, lt.f0Hz, lt.q0, lt.fpHz, lt.qp, &v))
        let w = 2 * Double.pi * hz / rate
        let yr = 1 - cos(w), yi = sin(w)               // y = 1 - 1/z at z = e^{jw}
        func mul(_ a: (Double, Double), _ b: (Double, Double)) -> (Double, Double) { (a.0 * b.0 - a.1 * b.1, a.0 * b.1 + a.1 * b.0) }
        let y2 = mul((yr, yi), (yr, yi))
        let num = (v[0] + v[1] * yr + v[2] * y2.0, v[1] * yi + v[2] * y2.1)
        let d2 = 1 - v[3] - v[4]
        let den = (v[3] + v[4] * yr + d2 * y2.0, v[4] * yi + d2 * y2.1)
        let n = (num.0 * num.0 + num.1 * num.1).squareRoot(), d = (den.0 * den.0 + den.1 * den.1).squareRoot()
        return 20 * log10(n / d)
    }

    // MARK: Model, validation, persistence

    func testEveryRateGuardMatchesTheCoreDesign() throws {
        for rate in Self.rates {
            for hz in [10.0, 20, 40, 80, 160, 1_000] where hz < rate / 2 {
                let guardDB = RoutingBoostGuard.linkwitzDB(sealedBox, atHz: hz, sampleRate: rate)
                XCTAssertEqual(guardDB, try referenceDB(sealedBox, atHz: hz, rate: rate), accuracy: 0.05, "\(hz) Hz at \(rate)")
            }
        }
    }

    func testOldStoredWayDecodesWithoutLinkwitzAndRoundTrips() throws {
        let data = try JSONEncoder().encode(RoutedWay(name: "W", endpoint: ep(0)))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "linkwitz")
        let back = try JSONDecoder().decode(RoutedWay.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(back.linkwitz)
        var way = RoutedWay(name: "W", endpoint: ep(0))
        way.linkwitz = sealedBox
        XCTAssertEqual(try JSONDecoder().decode(RoutedWay.self, from: JSONEncoder().encode(way)).linkwitz, sealedBox)
    }

    func testInvalidLinkwitzIsRefusedAtEveryRate() {
        for rate in Self.rates {
            for bad in [RoutingLinkwitz(f0Hz: 0.5, q0: 0.7, fpHz: 40, qp: 0.5),
                        RoutingLinkwitz(f0Hz: 60, q0: 0.05, fpHz: 40, qp: 0.5),
                        RoutingLinkwitz(f0Hz: 60, q0: 0.7, fpHz: 0.5 * rate, qp: 0.5),
                        RoutingLinkwitz(f0Hz: 60, q0: 0.7, fpHz: 40, qp: 25),
                        RoutingLinkwitz(f0Hz: .nan, q0: 0.7, fpHz: 40, qp: 0.5)] {
                var way = RoutedWay(name: "W", endpoint: ep(0))
                way.linkwitz = bad
                let result = config(way).validate(in: context(rate: rate, enforce: false))
                XCTAssertTrue(result.errors.contains { if case .invalidLinkwitz = $0 { return true } else { return false } },
                              "\(bad) refused at \(rate)")
            }
        }
    }

    func testEditorEnablesClampsAndClears() throws {
        // Roles off: extreme values the boost guard would rightly refuse.
        let m = SpeakerRoutingEditorModel(context: context(rate: 48_000, enforce: false))
        m.addSpeaker(name: "L", source: .program(0), endpoint: ep(0))
        let speaker = m.configuration.speakers[0], way = speaker.ways[0]
        m.setLinkwitzEnabled(true, way: way.id, speaker: speaker.id)
        XCTAssertEqual(m.configuration.speakers[0].ways[0].linkwitz, RoutingLinkwitz())
        m.setLinkwitz(f0Hz: 1_000_000, q0: 100, fpHz: -3, qp: 0.01, way: way.id, speaker: speaker.id)
        let lt = try XCTUnwrap(m.configuration.speakers[0].ways[0].linkwitz)
        XCTAssertEqual(lt.f0Hz, 0.49 * 48_000, accuracy: 1e-9)
        XCTAssertEqual(lt.q0, 20)
        XCTAssertEqual(lt.fpHz, 1)
        XCTAssertEqual(lt.qp, 0.1)
        m.setLinkwitzEnabled(false, way: way.id, speaker: speaker.id)
        XCTAssertNil(m.configuration.speakers[0].ways[0].linkwitz)
    }

    // MARK: Boost guard (G15)

    func testGuardCountsLinkwitzBoostAtEveryRate() {
        // 80 Hz / 0.9 to 40 Hz / 0.5 boosts about +9 dB near 40 Hz and more below; add trim to pass +12 and +18.
        for rate in Self.rates {
            var way = RoutedWay(name: "W", endpoint: ep(0), highPass: CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 20))
            way.linkwitz = sealedBox
            let ctx = context(rate: rate)
            let peak = RoutingBoostGuard.passbandPeak(way, sampleRate: rate)
            XCTAssertGreaterThan(peak.gainDB, 6, "the transform's boost is counted at \(rate)")
            way.trimDB = 4
            XCTAssertTrue(config(way).validate(in: ctx).warnings.contains { if case .boostHigh = $0 { return true } else { return false } },
                          "warns at \(rate)")
            way.trimDB = 14
            XCTAssertTrue(config(way).validate(in: ctx).errors.contains { if case .boostTooHigh = $0 { return true } else { return false } },
                          "refused at \(rate)")
        }
    }

    func testGuardCountsALinearisationAsItsBoostBound() {
        let capture = CrossoverCore.ResponseCapture(frequenciesHz: [100, 1_000, 10_000], levelsDB: [80, 80, 80])
        for rate in Self.rates {
            var way = RoutedWay(name: "W", endpoint: ep(0), highPass: CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 100))
            way.trimDB = 8
            let plain = RoutingBoostGuard.passbandPeak(way, sampleRate: rate).gainDB
            way.linearisation = RoutedWayLinearisation(nearField: capture)
            let lin = RoutingBoostGuard.passbandPeak(way, sampleRate: rate).gainDB
            XCTAssertEqual(lin - plain, CrossoverCore.DriverLinearisation.maximumBoostDB, accuracy: 1e-9)
            XCTAssertTrue(config(way).validate(in: context(rate: rate)).warnings.contains { if case .boostHigh = $0 { return true } else { return false } },
                          "+8 trim and the +6 bound warn at \(rate)")
        }
    }

    func testBoostBelowTheSafeFrequencyCountsTheTransform() {
        for rate in Self.rates {
            var way = RoutedWay(name: "W", endpoint: ep(0), highPass: CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 300),
                                role: .midrange)
            way.linkwitz = RoutingLinkwitz(f0Hz: 300, q0: 0.7, fpHz: 100, qp: 0.5)
            let errors = config(way).validate(in: context(rate: rate)).errors
            XCTAssertTrue(errors.contains { if case .boostBelowSafe = $0 { return true } else { return false } }, "refused at \(rate)")
        }
    }

    // MARK: Engine

    private func render(_ host: UnifiedGraphHost, rate: Double, seconds: Double, amp: Float, hz: Double) throws -> [[Float]] {
        let total = Int(rate * seconds) / block * block
        var out: [[Float]] = []
        var position = 0
        while position < total {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(host.inputChannels))
            input[0] = (0..<block).map { amp * Float(sin(2.0 * .pi * hz * Double(position + $0) / rate)) }
            let result = try host.processOffline(input: input, frames: block)
            if out.isEmpty { out = result.map { _ in [] } }
            for lane in 0..<result.count { out[lane] += result[lane] }
            position += block
        }
        return out
    }

    private func rms(_ x: [Float]) -> Double {
        let tail = x[(x.count * 3 / 4)...]
        return (tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(tail.count)).squareRoot()
    }

    private func compiled(rate: Double, linkwitz: RoutingLinkwitz?) throws -> UnifiedGraphConfiguration {
        var routing = SpeakerRoutingConfiguration(speakers: [
            RoutedSpeaker(name: "L", source: .program(0), ways: [RoutedWay(name: "W", endpoint: ep(0))]),
            RoutedSpeaker(name: "R", source: .program(1), ways: [RoutedWay(name: "W", endpoint: ep(1))])])
        for index in routing.speakers.indices { routing.speakers[index].ways[0].linkwitz = linkwitz }
        var base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        base.outputProtection = nil
        return try SpeakerRoutingCompiler.compile(routing, onto: base)
    }

    func testCompiledStageCarriesTheTransformAtEveryRate() throws {
        for rate in Self.rates {
            let spec = try compiled(rate: rate, linkwitz: sealedBox).makeSpec()
            let xover = try XCTUnwrap(spec.stages.first { $0.kind == N60_STAGE_XOVER.rawValue })
            XCTAssertEqual(Array(xover.params[8...12]), [1, 80, 0.9, 40, 0.5], "at \(rate)")
            let off = try compiled(rate: rate, linkwitz: nil).makeSpec()
            let offXover = try XCTUnwrap(off.stages.first { $0.kind == N60_STAGE_XOVER.rawValue })
            XCTAssertEqual(Array(offXover.params[8...12]), [0, 0, 0, 0, 0])
        }
    }

    func testRenderedGainMatchesTheCoreDesignAtEveryRate() throws {
        let amp: Float = 0.05
        for rate in Self.rates {
            let spec = try compiled(rate: rate, linkwitz: sealedBox).makeSpec()
            for hz in [40.0, 160] {
                let out = try render(try UnifiedGraphHost(spec: spec), rate: rate, seconds: 1.0, amp: amp, hz: hz)
                let measured = 20 * log10(rms(out[2]) / (Double(amp) / 2.0.squareRoot()))
                XCTAssertEqual(measured, try referenceDB(sealedBox, atHz: hz, rate: rate), accuracy: 0.5, "\(hz) Hz at \(rate)")
            }
        }
    }
}
