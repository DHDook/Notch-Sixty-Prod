import XCTest
@testable import NotchSixty

/// E23 K2b: the processing halves of the dynamics, dynamic EQ and fractional delay were deleted with the kernel. These tests
/// keep the configuration setters (still the snapshot path); the processing behaviour is covered by `core/tests/test_dsp.c`
/// and the double-reference parity harnesses (`core/tests/test_{loudness,multiband,cleanup,image}_parity.c`).
final class DynamicsTests: XCTestCase {
    func testDynamicsConfigurationRejectsNonFiniteAndOutOfRangeParameters() {
        var config = DynamicsConfiguration()
        config.compressor.enabled = true
        config.compressor.ratio = .infinity
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))

        config = DynamicsConfiguration()
        config.expander.rangeDB = 1
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))

        config = DynamicsConfiguration()
        config.pauseGate.hysteresisDB = 7
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))
    }

    func testKernelGlobalBypassOverridesDynamics() throws {
        guard let kernel = GraphStereoRig.create() else {
            return XCTFail("Unable to create render kernel")
        }
        defer { kernel.destroy() }

        var graph = N60DSPGraphSnapshotMakeUnity(96_000)
        var dynamics = N60DynamicsSnapshotMakeBypassed(96_000)
        XCTAssertTrue(N60DynamicsSnapshotSetCompressor(&dynamics, 96_000, true, -40, 20, 0, 0.1, 20, 0))
        graph.dynamics = dynamics
        graph.bypassed = true
        XCTAssertTrue(kernel.publish(graph))

        for _ in 0..<2_000 {
            var left: Float = 0
            var right: Float = 0
            kernel.processFrame(0.5, -0.25, &left, &right)
            XCTAssertEqual(left, 0.5, accuracy: 0.000_001)
            XCTAssertEqual(right, -0.25, accuracy: 0.000_001)
        }
    }

    func testPR28ConfigurationRejectsOutOfRangeControls() {
        var config = DynamicsConfiguration()
        config.deEsser.frequencyHz = 1_999
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))

        config = DynamicsConfiguration()
        config.multibandCompressor.lowMidFrequencyHz = 39
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))

        config = DynamicsConfiguration()
        config.multibandCompressor.highThresholdDB = 1
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))
    }

    func testKernelGlobalBypassOverridesPR28Dynamics() throws {
        guard let kernel = GraphStereoRig.create() else {
            return XCTFail("Unable to create render kernel")
        }
        defer { kernel.destroy() }

        var graph = N60DSPGraphSnapshotMakeUnity(96_000)
        var dynamics = N60DynamicsSnapshotMakeBypassed(96_000)
        XCTAssertTrue(N60DynamicsSnapshotSetDeEsser(&dynamics, 96_000, true, 6_500, -50, true))
        XCTAssertTrue(N60DynamicsSnapshotSetMultibandCompressor(
            &dynamics, 96_000, true, 120, 3_500,
            N60CrossoverTopologyLinkwitzRiley48, -40, -40, -40
        ))
        graph.dynamics = dynamics
        graph.bypassed = true
        XCTAssertTrue(kernel.publish(graph))

        for _ in 0..<4_000 {
            var left: Float = 0
            var right: Float = 0
            kernel.processFrame(0.5, -0.25, &left, &right)
            XCTAssertEqual(left, 0.5, accuracy: 0.000_001)
            XCTAssertEqual(right, -0.25, accuracy: 0.000_001)
        }
    }

    func testPR32ControlRangesRejectInvalidValues() {
        var config = DynamicsConfiguration()
        config.compressor.sidechainHighPassHz = 301
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))
        config = DynamicsConfiguration()
        config.deEsser.detectionQ = 8.1
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))
        config = DynamicsConfiguration()
        config.multibandCompressor.highRatio = 101
        XCTAssertThrowsError(try config.makeSnapshot(sampleRate: 96_000))
    }

    func testDynamicEQConfigurationRejectsInvalidBandAndSupportsSixtyFourBandsAt384k() throws {
        var invalid = DynamicsConfiguration()
        invalid.dynamicEQ.enabled = true
        invalid.dynamicEQ.bands = [DynamicEQBandConfiguration()]
        invalid.dynamicEQ.bands[0].q = 9.0
        XCTAssertThrowsError(try invalid.makeSnapshot(sampleRate: 96_000))

        var config = DynamicsConfiguration()
        config.dynamicEQ.enabled = true
        config.dynamicEQ.bands = (0..<64).map { index in
            var band = DynamicEQBandConfiguration()
            band.frequencyHz = 40.0 * pow(1.35, Double(index))
            band.frequencyHz = min(band.frequencyHz, 18_000.0)
            band.q = 1.2
            band.thresholdDB = -24
            return band
        }
        let snapshot = try config.makeSnapshot(sampleRate: 384_000)
        XCTAssertEqual(snapshot.dynamicEQ.bandCount, 64)
        XCTAssertTrue(N60DynamicEQSnapshotIsValid(snapshot.dynamicEQ))
    }

}
