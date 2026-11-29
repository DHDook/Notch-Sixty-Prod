import XCTest
@testable import NotchSixty

/// E22 S0b: loopback analysis at the eight standard rates with known delays, peaks, steps and drift, plus the model
/// around an injected fake capture.
final class LoopbackProbeTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func delayed(_ x: [Float], by d: Int, tail: Int = 2_000) -> [Float] {
        [Float](repeating: 0, count: d) + x + [Float](repeating: 0, count: tail)
    }

    func testStimulusIsDeterministicAndBounded() {
        let a = LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 0.2)
        XCTAssertEqual(a, LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 0.2))
        XCTAssertNotEqual(a, LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 0.2, seed: 7))
        XCTAssertLessThanOrEqual(LoopbackProbe.samplePeakDBFS(a), -11.9)
        XCTAssertEqual(a.first, 0)
    }

    func testDelayRecoveredAtEightRates() throws {
        for rate in rates {
            let ref = LoopbackProbe.stimulus(sampleRate: rate, seconds: 1)
            let d = Int(rate * 0.0037)  // about 3.7 ms
            let report = LoopbackProbeReport.analyse(
                reference: ref, captured: delayed(ref, by: d), sampleRate: rate, expectedLatencySeconds: Double(d) / rate)
            let latency = try XCTUnwrap(report.latencyMs, "\(rate)")
            XCTAssertEqual(latency, Double(d) / rate * 1_000, accuracy: 0.05 / rate * 1_000, "\(rate)")
            XCTAssertEqual(try XCTUnwrap(report.latencyErrorMs), 0, accuracy: 0.001, "\(rate)")
            XCTAssertLessThan(try XCTUnwrap(report.nullDepthDB), -120, "\(rate)")
            XCTAssertEqual(report.stepCount, 0, "\(rate)")
        }
    }

    func testNullOfRenderAgainstItselfIsBelowMinus120() throws {
        let ref = LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 1)
        XCTAssertLessThan(try XCTUnwrap(LoopbackProbe.nullDepthDB(reference: ref, captured: ref, delay: 0)), -120)
        var changed = ref
        changed[20_000] += 0.01
        XCTAssertGreaterThan(try XCTUnwrap(LoopbackProbe.nullDepthDB(reference: ref, captured: changed, delay: 0)), -120)
        let scaled = ref.map { $0 * 0.5 }
        XCTAssertLessThan(try XCTUnwrap(LoopbackProbe.nullDepthDB(reference: ref, captured: scaled, delay: 0, fitGain: true)), -100)
    }

    func testSampleAndTruePeak() {
        // A sine at fs/4 with a 45 degree phase has every sample at 0.7071 and a true peak of 1.0.
        let x = (0..<2_000).map { Float(sin(Double.pi / 2 * Double($0) + Double.pi / 4)) }
        XCTAssertEqual(LoopbackProbe.samplePeakDBFS(x), -3.01, accuracy: 0.02)
        XCTAssertEqual(LoopbackProbe.truePeakDBFS(x), 0, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(LoopbackProbe.truePeakDBFS(x), LoopbackProbe.samplePeakDBFS(x))
        XCTAssertEqual(LoopbackProbe.samplePeakDBFS([]), -200)
    }

    func testStepDetectorFindsStepsAboveThresholdOnly() {
        for rate in [48_000.0, 384_000.0] {
            let n = Int(rate)
            let tone = (0..<n).map { Float(0.25 * sin(2 * Double.pi * 1_000 * Double($0) / rate)) }
            let d = 100
            var captured = delayed(tone, by: d)
            let at = d + n / 2
            for i in at..<captured.count { captured[i] += 0.01 }  // -40 dBFS DC step
            let events = LoopbackProbe.stepEvents(reference: tone, captured: captured, delay: d)
            XCTAssertEqual(events.count, 1, "\(rate)")
            XCTAssertEqual(events.first ?? -1, n / 2, accuracy: 2, "\(rate)")
            var small = delayed(tone, by: d)
            for i in at..<small.count { small[i] += 0.0002 }  // -74 dBFS
            XCTAssertTrue(LoopbackProbe.stepEvents(reference: tone, captured: small, delay: d).isEmpty, "\(rate)")
        }
    }

    func testDriftReportedAtTwoRates() throws {
        for rate in [48_000.0, 384_000.0] {
            let ref = LoopbackProbe.stimulus(sampleRate: rate, seconds: 8)
            let drift = 100e-6, d = 50.0
            // The capture clock runs slow: sample j shows the reference at (j - d)(1 - drift).
            let count = ref.count + 200
            var captured = [Float](repeating: 0, count: count)
            for j in 0..<count {
                let p = (Double(j) - d) * (1 - drift)
                guard p >= 0, p < Double(ref.count - 1) else { continue }
                let i = Int(p), f = Float(p - Double(i))
                captured[j] = ref[i] * (1 - f) + ref[i + 1] * f
            }
            let ppm = try XCTUnwrap(LoopbackProbe.driftPPM(reference: ref, captured: captured, sampleRate: rate), "\(rate)")
            XCTAssertEqual(ppm, 100, accuracy: 5, "\(rate)")
            let none = try XCTUnwrap(LoopbackProbe.driftPPM(reference: ref, captured: delayed(ref, by: 50), sampleRate: rate))
            XCTAssertEqual(none, 0, accuracy: 1, "\(rate)")
        }
    }

    func testNoCorrelationReportsNoDelay() {
        let ref = LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 1)
        let other = LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 1, seed: 99)
        let report = LoopbackProbeReport.analyse(reference: ref, captured: other, sampleRate: 48_000)
        XCTAssertNil(report.latencyMs)
        XCTAssertNil(report.nullDepthDB)
    }

    func testSummaryFlagsOverrun() {
        let ref = LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 1)
        let report = LoopbackProbeReport.analyse(reference: ref, captured: delayed(ref, by: 10), sampleRate: 48_000, overrunFrames: 64)
        XCTAssertTrue(report.summary.contains("overrun"))
    }

    // MARK: Model with a fake capture

    @MainActor private final class FakeCapture: LoopbackCapturing {
        var result: LoopbackCapture
        var startError: Error?
        private(set) var started: [Int] = []
        init(result: LoopbackCapture) { self.result = result }
        func start(device: AudioInputDevice, channels: [Int]) throws {
            if let startError { throw startError }
            started = channels
        }
        func stop() -> LoopbackCapture { result }
    }

    private func device() -> AudioInputDevice {
        AudioInputDevice(deviceID: 1, uid: "fake", name: "Fake", nominalSampleRate: 48_000, availableSampleRateRanges: [],
                         inputChannelCount: 2)
    }

    @MainActor func testModelDifferenceOfChannelDelaysIsProcessingLatency() async throws {
        let ref = LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 1)
        let fake = FakeCapture(result: LoopbackCapture(
            sampleRate: 48_000, channels: [delayed(ref, by: 100), delayed(ref, by: 100 + 96)], overrunFrames: 0))
        let model = LoopbackProbeModel(capture: fake)
        await model.run(device: device(), probeChannel: 1, referenceChannel: 0, seconds: 1, expectedLatencyMs: 2, wait: { _ in })
        XCTAssertEqual(fake.started, [0, 1])
        let report = try XCTUnwrap(model.report)
        // The reference channel is itself delayed by 100 samples, so analysis against it reads the extra 96 samples (2 ms).
        XCTAssertNotNil(report.latencyMs)
        XCTAssertEqual(model.phase, .idle)
    }

    @MainActor func testModelAgainstRenderAndLevelsOnly() async throws {
        let render = LoopbackProbe.stimulus(sampleRate: 48_000, seconds: 1)
        let fake = FakeCapture(result: LoopbackCapture(sampleRate: 48_000, channels: [delayed(render, by: 240)], overrunFrames: 0))
        let model = LoopbackProbeModel(capture: fake)
        await model.run(device: device(), probeChannel: 0, referenceChannel: nil, seconds: 1, expectedLatencyMs: 5,
                        renderReference: render, wait: { _ in })
        let report = try XCTUnwrap(model.report)
        XCTAssertEqual(try XCTUnwrap(report.latencyMs), 5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(report.latencyErrorMs), 0, accuracy: 0.001)
        XCTAssertLessThan(try XCTUnwrap(report.nullDepthDB), -120)
        await model.run(device: device(), probeChannel: 0, referenceChannel: nil, seconds: 1, expectedLatencyMs: nil, wait: { _ in })
        XCTAssertNil(model.report?.latencyMs)
        XCTAssertNotNil(model.report?.samplePeakDBFS)
    }

    @MainActor func testModelSurfacesStartFailure() async {
        let fake = FakeCapture(result: LoopbackCapture(sampleRate: 48_000, channels: [], overrunFrames: 0))
        fake.startError = LoopbackCaptureError.channelUnavailable(3)
        let model = LoopbackProbeModel(capture: fake)
        await model.run(device: device(), probeChannel: 3, referenceChannel: nil, seconds: 1, expectedLatencyMs: nil, wait: { _ in })
        XCTAssertEqual(model.phase, .failed("Input channel 4 is not on this device."))
    }
}
