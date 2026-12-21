import SwiftUI
import XCTest

@testable import NotchSixty

/// E38 S38 (I16): the music take's controller, source building, refusals, saved record and sheet fit.
@MainActor
final class MeasureWithMusicTakeTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 384_000]

    // MARK: Fakes

    private final class FakeTransport: MultichannelCalibrationTransporting {
        let capture: MultichannelCalibrationCapture
        private(set) var cancelled = false
        private(set) var started = false
        init(capture: MultichannelCalibrationCapture) { self.capture = capture }
        func start() throws { started = true }
        func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? {
            var s = N60TargetedRoomMeasurementBridgeSnapshot()
            s.complete = true
            return s
        }
        func finishAndMaterialize() throws -> MultichannelCalibrationCapture { capture }
        func cancel() { cancelled = true }
    }

    private final class FakeEnvironment: MusicTakeEnvironment {
        var rate: Double
        var delay: Double?
        /// Builds the capture from what the controller asked the transport to play.
        var captureFor: (RoomCorrectionSweepProgram) -> [Float]
        private(set) var program: RoomCorrectionSweepProgram?
        private(set) var transport: FakeTransport?
        private(set) var delayRequests = 0
        init(rate: Double, captureFor: @escaping (RoomCorrectionSweepProgram) -> [Float]) {
            self.rate = rate
            self.captureFor = captureFor
        }
        var readinessReason: String? { nil }
        var laneChoices: [MusicTakeLane] { [MusicTakeLane(index: 0, name: "Left")] }
        var outputSampleRate: Double? { rate }
        var sweepLevelDBFS: Double { -18 }
        var microphoneName: String? { "Test mic" }
        var microphoneCalibration: RoomCorrectionMicrophoneCalibration? { nil }
        var captureStamp: RoomCaptureStamp? { nil }
        func makeTransport(lane: Int, program: RoomCorrectionSweepProgram) throws
            -> (transport: any MultichannelCalibrationTransporting, notice: String?) {
            self.program = program
            let t = FakeTransport(
                capture: MultichannelCalibrationCapture(samples: captureFor(program), referenceSamples: nil, seatSamples: []))
            transport = t
            return (t, nil)
        }
        func loopbackDelaySamples(capture: MultichannelCalibrationCapture, prerollFrames: Int) -> Double? {
            delayRequests += 1
            return delay
        }
        func observeOutputUID(_ onChange: @escaping @MainActor (String?) -> Void) -> AnyObject { NSObject() }
        func beginDropoutWatch(ioDevice: UInt32?) {}
        func endDropoutWatch() -> UInt64 { 0 }
    }

    private struct FakeReader: MusicFileReading {
        var section: MusicFileSection?
        var error: MusicTakeRefusal?
        func read(url: URL, startSeconds: Double, durationSeconds: Double) throws -> MusicFileSection {
            if let error { throw error }
            return section!
        }
    }

    /// The played signal delayed by `delay` samples at 0.5 gain, after the lead-in's silence, plus a tiny noise floor.
    private static func echoCapture(_ program: RoomCorrectionSweepProgram, delay: Int = 90) -> [Float] {
        let total = program.leadInFrames + program.sweepSamples.count + program.tailFrames
        var out = [Float](repeating: 0, count: total)
        var seed: UInt32 = 12_345
        for i in 0..<total {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            out[i] = (Float(seed >> 8) / Float(1 << 24) - 0.5) * 1e-5
        }
        for (i, v) in program.sweepSamples.enumerated() {
            let j = program.leadInFrames + i + delay
            if j < total { out[j] += 0.5 * v }
        }
        return out
    }

    private func peakDBFS(_ x: [Float]) -> Double { 20 * log10(Double(x.map { abs($0) }.max() ?? 0)) }

    private func runTake(_ c: MusicTakeController) async {
        await c.start()
        for _ in 0..<50 where { if case .playing = c.phase { return true } else { return false } }() { await c.poll() }
    }

    // MARK: Tests

    func testFlagDefaultsOff() {
        XCTAssertFalse(FeatureFlag.measureWithMusic.graduated)
        XCTAssertTrue(FeatureFlag.all.contains(.measureWithMusic))
    }

    func testPinkTakeAtEveryRateIsPeakCappedAndAnalysed() async throws {
        for rate in Self.rates {
            let env = FakeEnvironment(rate: rate) { Self.echoCapture($0) }
            let c = MusicTakeController(environment: env)
            c.settings.durationSeconds = 10
            await runTake(c)
            XCTAssertEqual(c.phase, .result, "\(rate)")
            let played = try XCTUnwrap(env.program).sweepSamples
            XCTAssertEqual(played.count, Int(rate * 10), "\(rate)")
            XCTAssertLessThanOrEqual(peakDBFS(played), MusicTakeSettings.peakCapDBFS + 0.01, "\(rate)")
            XCTAssertEqual(env.program?.leadInFrames, Int((MusicTakeSettings.prerollSeconds * rate).rounded()))
            XCTAssertEqual(c.analysis?.confidence.delaySamples ?? 0, 90, accuracy: 1, "\(rate)")
            XCTAssertFalse(try XCTUnwrap(c.analysis).confidence.confidentRanges.isEmpty, "\(rate)")
        }
    }

    func testFileIsResampledToDeviceRateLevelMatchedAndCapped() async throws {
        let src = 44_100.0
        let tone = (0..<Int(src * 12)).map { Float(0.9 * sin(2 * .pi * 1_000 * Double($0) / src)) }
        let reader = FakeReader(section: MusicFileSection(interleaved: tone, channels: 1, sampleRate: src))
        for rate in Self.rates {
            let env = FakeEnvironment(rate: rate) { Self.echoCapture($0) }
            let c = MusicTakeController(environment: env, reader: reader)
            c.settings.source = .file(URL(fileURLWithPath: "/tmp/x.wav"))
            c.settings.durationSeconds = 10
            await c.start()
            let played = try XCTUnwrap(env.program).sweepSamples
            XCTAssertEqual(Double(played.count), rate * 12, accuracy: rate * 0.01 + 2, "\(rate)")
            XCTAssertLessThanOrEqual(peakDBFS(played), MusicTakeSettings.peakCapDBFS + 0.01, "\(rate)")
            c.cancel()
        }
    }

    func testCancelReleasesTheTransportAndSavesNothing() async throws {
        let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0) }
        let c = MusicTakeController(environment: env)
        c.settings.durationSeconds = 10
        await c.start()
        XCTAssertEqual(c.phase, .playing(progress: 0))
        c.cancel()
        XCTAssertTrue(try XCTUnwrap(env.transport).cancelled)
        XCTAssertEqual(c.phase, .setup)
        XCTAssertNil(c.record())
    }

    func testFileOutsideTheGrantIsRefusedByName() async {
        let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0) }
        let reader = FakeReader(error: .fileOutsideGrant(name: "song.flac"))
        let c = MusicTakeController(environment: env, reader: reader)
        c.settings.source = .file(URL(fileURLWithPath: "/nowhere/song.flac"))
        await c.start()
        guard case .failed(let message) = c.phase else { return XCTFail("\(c.phase)") }
        XCTAssertTrue(message.contains("song.flac"))
        XCTAssertNil(env.transport)
    }

    func testRealReaderRefusesAnUnreadablePathByName() {
        let url = URL(fileURLWithPath: "/private/var/nonexistent-n60/song.flac")
        XCTAssertThrowsError(try AVMusicFileReader().read(url: url, startSeconds: 0, durationSeconds: 10)) {
            XCTAssertEqual($0 as? MusicTakeRefusal, .fileOutsideGrant(name: "song.flac"))
        }
    }

    func testNoiseOnlyCaptureIsRefusedByName() async {
        let env = FakeEnvironment(rate: 48_000) { program in
            var seed: UInt32 = 7
            return (0..<(program.leadInFrames + program.sweepSamples.count + program.tailFrames)).map { _ in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.2
            }
        }
        let c = MusicTakeController(environment: env)
        c.settings.durationSeconds = 10
        await runTake(c)
        guard case .failed(let message) = c.phase else { return XCTFail("\(c.phase)") }
        XCTAssertTrue(
            message == MusicTakeRefusal.noDelay.errorDescription
                || message.contains(MusicTakeRefusal.tooNoisy(noisyBands: 0, validBands: 0).errorDescription!.prefix(12)),
            message)
        XCTAssertNil(c.record())
    }

    func testKnownLoopbackDelayIsRequestedAndPassedThrough() async throws {
        let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0, delay: 200) }
        env.delay = 200
        let c = MusicTakeController(environment: env)
        c.settings.durationSeconds = 10
        await runTake(c)
        XCTAssertEqual(env.delayRequests, 1)
        XCTAssertEqual(c.phase, .result)
        XCTAssertEqual(c.analysis?.confidence.delaySamples ?? 0, 200, accuracy: 1)
    }

    func testRecordRoundTripsThroughTheLibraryAndOldRecordsDecode() async throws {
        let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0) }
        let c = MusicTakeController(environment: env)
        c.settings.durationSeconds = 10
        await runTake(c)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("n60-music-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeasurementLibrary(root: root)
        let saved = try XCTUnwrap(try c.save(to: library))
        let loaded = try library.loadRecord(id: saved.id)
        XCTAssertEqual(loaded.method, .music)
        XCTAssertEqual(loaded.responseKind, .complex)
        XCTAssertEqual(loaded.confidence, c.analysis?.confidence)
        XCTAssertLessThan(loaded.response?.frequenciesHz.count ?? .max, 2_000)
        let ir = try library.loadImpulseResponse(id: saved.id)
        XCTAssertEqual(ir.count, c.analysis?.impulseResponse.count)
        // A record written before S38 has no confidence key.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(loaded)) as! [String: Any]
        json.removeValue(forKey: "confidence")
        let old = try JSONDecoder().decode(MeasurementRecord.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.confidence)
    }

    func testShadingIsTheComplementOfTheConfidentRanges() {
        let r = [MusicTakeConfidence.MusicTakeRange(lowHz: 100, highHz: 1_000)]
        let s = MusicTakeShading.lowConfidenceRanges(r, low: 20, high: 20_000)
        XCTAssertEqual(s.map(\.lowHz), [20, 1_000])
        XCTAssertEqual(s.map(\.highHz), [100, 20_000])
        XCTAssertEqual(MusicTakeShading.lowConfidenceRanges([], low: 20, high: 20_000).count, 1)
    }

    func testSheetFitsAt1280x800And1920x1000() {
        let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0) }
        let c = MusicTakeController(environment: env)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("n60-music-fit-\(UUID().uuidString)")
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(MusicTakeSheet(controller: c, library: MeasurementLibrary(root: root)), size: size)
            page.settle(0.1)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "\(size)")
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.height, size.height + 0.5, "\(size)")
        }
    }
}
