import XCTest
@testable import NotchSixty

/// E38: a Dynamics frequency a user drags or types (18.3 Hz, a raw slider 18.0371...) must publish to the stereo graph at
/// every rate; the engine used to refuse any frequency that was not exactly a float.
@MainActor
final class DynamicsFloatExactFrequencyTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func publishes(_ d: DynamicsConfiguration, rate: Double) throws -> Bool {
        let output = AudioOutputDevice(
            deviceID: 9_451, uid: "dynfloat-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dynfloat-out")
        try engine.replaceDynamicsConfiguration(d)
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        if case .failure = UnifiedGraphTranslator.stereoEligibility(
            snapshot: &snapshot, sampleRate: rate,
            compressorExtras: d.compressor.coreExtras(sampleRate: rate),
            expanderExtras: d.expander.coreExtras(),
            multibandExtras: d.multibandCompressor.coreExtras(sampleRate: rate)) { return false }
        return true
    }

    func testInfrasonicCutoffNonFloatValuesPublishAtEveryRate() throws {
        for hz in [18.3, 18.037123456789, 29.999999, 10.0000001] {
            for rate in rates {
                var d = DynamicsConfiguration()
                d.infrasonicFilter.enabled = true
                d.infrasonicFilter.cutoffHz = hz
                XCTAssertTrue(try publishes(d, rate: rate), "infrasonic \(hz) at \(rate)")
            }
        }
    }

    func testOtherFrequenciesNonFloatValuesPublishAtEveryRate() throws {
        for rate in rates {
            var d = DynamicsConfiguration()
            d.deHarsh.enabled = true
            d.deHarsh.frequencyHz = 3_517.123456789
            XCTAssertTrue(try publishes(d, rate: rate), "de-harsh at \(rate)")

            d = DynamicsConfiguration()
            d.deEsser.enabled = true
            d.deEsser.frequencyHz = 6_512.3456789
            XCTAssertTrue(try publishes(d, rate: rate), "de-esser at \(rate)")

            d = DynamicsConfiguration()
            d.stereoWidener.enabled = true
            d.stereoWidener.lowMidFrequencyHz = 203.3456789
            d.stereoWidener.midHighFrequencyHz = 4_011.123456789
            XCTAssertTrue(try publishes(d, rate: rate), "widener at \(rate)")

            d = DynamicsConfiguration()
            d.multibandCompressor.enabled = true
            d.multibandCompressor.lowMidFrequencyHz = 123.456789
            d.multibandCompressor.midHighFrequencyHz = 3_512.3456789
            XCTAssertTrue(try publishes(d, rate: rate), "multiband at \(rate)")

            d = DynamicsConfiguration()
            d.mainsNotch.enabled = true
            d.mainsNotch.detectedFundamentalHz = 49.9731
            XCTAssertTrue(try publishes(d, rate: rate), "mains notch at \(rate)")
        }
    }

    func testOutOfRangeCutoffIsStillRefused() throws {
        var d = DynamicsConfiguration()
        d.infrasonicFilter.enabled = true
        d.infrasonicFilter.cutoffHz = 31
        XCTAssertThrowsError(try publishes(d, rate: 96_000))
    }

    func testSliderPositionSnapsToStep() {
        let spec = DynamicsParameterSpec.infrasonicFilterCutoffHz
        for i in 0...200 {
            let v = spec.value(atPosition: Double(i) / 200 + 0.00037)
            XCTAssertEqual(v, v.rounded(), accuracy: 1e-9)
            XCTAssertTrue(spec.slider.contains(v))
        }
        XCTAssertEqual(spec.value(atPosition: 0), 10)
        XCTAssertEqual(spec.value(atPosition: 1), 30)
        let ratio = DynamicsParameterSpec.deEsserRatio
        for i in 0...100 {
            let v = ratio.value(atPosition: Double(i) / 100)
            XCTAssertEqual(v * 2, (v * 2).rounded(), accuracy: 1e-9)
        }
    }

    func testCoreSettersStoreTheNearestFloat() {
        for rate in rates {
            var s = N60DynamicsSnapshot()
            N60DynamicsSnapshotInitBypassed(&s, rate)
            XCTAssertTrue(N60DynamicsSnapshotSetInfrasonicFilter(&s, rate, true, 18.0371234, N60InfrasonicSlope(rawValue: 0)))
            XCTAssertEqual(s.infrasonicFilter.cutoffHz, Double(Float(18.0371234)))
            XCTAssertTrue(N60DynamicsSnapshotSetDeHarsh(&s, rate, true, -1.5, 3_517.123456789))
            XCTAssertEqual(s.deHarsh.frequencyHz, Double(Float(3_517.123456789)))
            XCTAssertFalse(N60DynamicsSnapshotSetInfrasonicFilter(&s, rate, true, 31, N60InfrasonicSlope(rawValue: 0)))
        }
    }
}
