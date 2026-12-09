import XCTest
@testable import NotchSixty

/// E38 S15 (I7): Transients & Contrast end to end through production wiring at the eight rates. The page's parameter specs switch the
/// module on and set Attacks, the engine's stored configuration is translated as a session publishes it, the graph is rendered
/// offline with the Limiter absent, and the readback and the content A/B loudness reference are checked against the rendered audio.
@MainActor
final class DynamicsRestoreShipEndToEndTests: XCTestCase {
    private let flags = FeatureFlags()
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    override func setUp() {
        super.setUp()
        flags.setEnabled(true, for: .dynamicsRestore)
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func engine(rate: Double) throws -> AudioIOEngine {
        let output = AudioOutputDevice(
            deviceID: 9_439, uid: "restore-ship-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "restore-ship-out")
        return engine
    }

    private func spec(_ engine: AudioIOEngine, rate: Double) throws -> UnifiedGraphSpec {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let extras = DynamicsGraphExtras.make(engine.dynamicsConfiguration, sampleRate: rate, flagOn: false)
        return try UnifiedGraphTranslator.stereoEligibility(
            snapshot: &snapshot, sampleRate: rate,
            compressorExtras: extras?.compressor, expanderExtras: extras?.expander, multibandExtras: extras?.multiband,
            restoreParams: extras?.restore
        ).get().makeSpec()
    }

    /// The page: the module switched on and Attacks set through the parameter spec the slider uses.
    private func switchOn(_ engine: AudioIOEngine, attacks: Double, contrast: Double) throws {
        var d = engine.dynamicsConfiguration
        d.dynamicsRestore.enabled = true
        DynamicsParameterSpec.restoreAttacks.apply(attacks, to: &d)
        DynamicsParameterSpec.restoreContrast.apply(contrast, to: &d)
        try engine.replaceDynamicsConfiguration(d)
    }

    /// A drum-like master: a steady bed with a 1 kHz hit every 250 ms (1 ms attack, 60 ms decay), peaking near `peak`.
    private func master(rate: Double, seconds: Double, peak: Float, bed: Float) -> [Float] {
        let n = Int(rate * seconds), period = Int(rate * 0.25)
        let attack = max(1, Int(rate * 0.001)), decay = rate * 0.06
        return (0..<n).map { i in
            let t = Double(i) / rate
            let k = i % period
            let env: Double = k < attack ? Double(k) / Double(attack) : exp(-Double(k - attack) / decay)
            let hit = Double(peak - bed) * env * sin(2 * .pi * 1_000 * t)
            let bedSignal = Double(bed) * sin(2 * .pi * 313 * t) * 0.7 + Double(bed) * 0.3 * sin(2 * .pi * 2_713 * t)
            return Float(hit + bedSignal)
        }
    }

    private func render(_ host: UnifiedGraphHost, _ x: [Float]) throws -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(x.count)
        var i = 0
        while i < x.count {
            let n = min(4_096, x.count - i)
            let block = Array(x[i..<(i + n)])
            let y = try host.processOffline(input: [block, block], frames: n)
            out.append(contentsOf: y[0])
            i += n
        }
        return out
    }

    private func rmsDB(_ x: ArraySlice<Float>) -> Double {
        let p = x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count))
        return 10 * log10(max(p, 1e-20))
    }

    func testPunchRisesTheCeilingHoldsAndTheMeterMovesAtEveryRate() throws {
        for rate in rates {
            let e = try engine(rate: rate)
            let offSpec = try spec(e, rate: rate)
            try switchOn(e, attacks: 100, contrast: 0)
            let onSpec = try spec(e, rate: rate)
            XCTAssertEqual(onSpec.stages.filter { $0.kind == N60_STAGE_DYN_RESTORE.rawValue }.count, 1, "\(rate)")
            let latency = Int((rate * 0.001).rounded())

            // No sample above max(C, |r|), r being the input delayed by the stage latency, with the Limiter absent.
            let hot = master(rate: rate, seconds: 1.2, peak: 0.95, bed: 0.15)
            let hotOn = try render(try UnifiedGraphHost(spec: onSpec), hot)
            XCTAssertEqual(hotOn.count, hot.count)
            var worst: Float = -1
            for i in 0..<hotOn.count {
                let r = i >= latency ? abs(hot[i - latency]) : 0
                worst = max(worst, abs(hotOn[i]) - max(0.8913, r))
            }
            XCTAssertLessThanOrEqual(worst, 1e-3, "ceiling at \(rate)")

            // Onset-to-sustain ratio (first 5 ms against 50 to 150 ms after the hit) rises against the module off.
            let period = Int(rate * 0.25)
            func ratio(_ y: [Float]) -> Double {
                var total = 0.0
                for h in 2...3 {
                    let s = h * period + latency
                    total += rmsDB(y[s..<(s + Int(rate * 0.005))]) - rmsDB(y[(s + Int(rate * 0.05))..<(s + Int(rate * 0.15))])
                }
                return total / 2
            }
            let quiet = master(rate: rate, seconds: 1.2, peak: 0.4, bed: 0.1)
            let offQuiet = try render(try UnifiedGraphHost(spec: offSpec), quiet)
            let host = try UnifiedGraphHost(spec: onSpec)
            let onQuiet = try render(host, quiet)
            XCTAssertGreaterThan(ratio(onQuiet) - ratio(offQuiet), 1.0, "punch rise at \(rate)")

            // The meter moves.
            let reading = try XCTUnwrap(host.restoreReading())
            XCTAssertGreaterThan(reading.liftMaxDB.max() ?? 0, 0.3, "meter at \(rate)")
            XCTAssertEqual(Int(reading.latencyFrames), latency, "\(rate)")
        }
    }

    func testContentABReferenceIncludesTheAverageLiftAndEQABIsUnchanged() throws {
        for rate in rates {
            let e = try engine(rate: rate)
            let x = master(rate: rate, seconds: 4.0, peak: 0.5, bed: 0.1)
            let off = try render(try UnifiedGraphHost(spec: try spec(e, rate: rate)), x)
            try switchOn(e, attacks: 100, contrast: 50)
            let host = try UnifiedGraphHost(spec: try spec(e, rate: rate))
            let on = try render(host, x)
            let tail = 3 * Int(rate)
            let measured = rmsDB(on[(on.count - tail)...]) - rmsDB(off[(off.count - tail)...])
            let lift = Double(try XCTUnwrap(host.restoreReading()).averageLiftDB)
            XCTAssertEqual(lift, measured, accuracy: 0.5, "readback against the rendered change at \(rate)")

            // The readback sits upstream of the stage, so the side with the module on adds its lift to its reference.
            let a = ContentABComparisonController.loudnessReference(shortTermLUFS: -18, restoreAverageLiftDB: lift)
            let b = ContentABComparisonController.loudnessReference(shortTermLUFS: -18, restoreAverageLiftDB: nil)
            XCTAssertEqual(a - b, lift, accuracy: 1e-9)
            let plan = try XCTUnwrap(ContentABLoudnessMatchPlan.make(aLUFS: a, bLUFS: b))
            if lift > 0.05 {
                XCTAssertEqual(plan.attenuationA_DB, -lift, accuracy: 1e-9, "the lifted side is trimmed by its lift at \(rate)")
                XCTAssertEqual(plan.attenuationB_DB, 0, accuracy: 1e-9)
            }
            // Off on both sides is unchanged.
            XCTAssertEqual(ContentABComparisonController.loudnessReference(shortTermLUFS: -18, restoreAverageLiftDB: nil), -18)
            XCTAssertEqual(ContentABLoudnessMatchPlan.make(aLUFS: b, bLUFS: b)?.attenuationA_DB, 0)
            // EQ A/B compares EQ slots under the same dynamics; the common lift cancels in the difference.
            XCTAssertEqual(
                ContentABComparisonController.loudnessReference(shortTermLUFS: -20, restoreAverageLiftDB: lift)
                    - ContentABComparisonController.loudnessReference(shortTermLUFS: -23, restoreAverageLiftDB: lift),
                3, accuracy: 1e-9)
        }
    }
}
