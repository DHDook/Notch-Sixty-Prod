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
        var offset = MeasurementOffsetCorrection.none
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
            return (OffsetMarkingCalibrationTransport.wrapping(t, correction: offset, sampleRate: rate), nil)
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

    func testFlagIsGraduatedAndStaysInTheFlagList() {
        XCTAssertTrue(FeatureFlag.measureWithMusic.graduated)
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

    func testATakeOnAGroupMemberIsAdvancedByItsOffsetAndSaysWhenItIsAnEstimate() async throws {
        for (offset, delay, label) in [
            (MeasurementOffsetCorrection(offsetSeconds: 240 / 48_000, deviceUID: "B"), 90.0, false),
            (MeasurementOffsetCorrection(offsetSeconds: 240 / 48_000, isEstimated: true, deviceUID: "B"), 90, true),
            (MeasurementOffsetCorrection(isEstimated: true, deviceUID: "B"), 330, true),
        ] {
            let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0, delay: 330) }
            env.offset = offset
            let c = MusicTakeController(environment: env)
            c.settings.durationSeconds = 10
            await runTake(c)
            XCTAssertEqual(c.phase, .result)
            XCTAssertEqual(c.analysis?.confidence.delaySamples ?? 0, delay, accuracy: 1)
            XCTAssertEqual(c.warnings.contains(MeasurementOffsetCorrection.estimatedWarning), label)
        }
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

    // MARK: S39 (Q49 coverage rule, shading, export, end to end)

    private func musicRecord(
        name: String, ranges: [(Double, Double)], rate: Double = 48_000, noise: Bool = false
    ) -> MeasurementRecord {
        var record = MeasurementRecord(name: name, group: "Music", createdAt: Date(), sampleRate: rate)
        record.method = .music
        record.responseKind = .complex
        let grid = (0..<100).map { 20 * pow(1_000, Double($0) / 99) }
        record.response = RoomCorrectionFrequencyResponse(frequenciesHz: grid, magnitudeDB: grid.map { _ in 0 }, phaseRadians: nil)
        record.confidence = MusicTakeConfidence(
            confidentRanges: ranges.map { .init(lowHz: $0.0, highHz: $0.1) }, sourceName: "Pink noise", durationSeconds: 30,
            frameSize: 32_768, framesUsed: 100, delaySamples: 90, removedSamples: 42, driftPPM: 0, driftCorrected: false,
            noiseDuringTake: noise, burstSeconds: 0, levelGainDB: 0)
        return record
    }

    func testTheTakeButtonIsAvailableByDefaultOnceGraduated() throws {
        try requireGraduated(.measureWithMusic)
        XCTAssertTrue(MusicTakeLauncher.isAvailable)
    }

    func testPickerAcceptsFullBandPinkAndRefusesSparseTrebleWithTheReason() throws {
        let full = musicRecord(name: "Pink full", ranges: [(10, 20_000)])
        XCTAssertNil(MusicTakeCoverage.refusal(for: full))
        let sparse = musicRecord(name: "Pink sparse", ranges: [(10, 6_000)])
        let reason = try XCTUnwrap(MusicTakeCoverage.refusal(for: sparse))
        XCTAssertTrue(reason.contains("Pink sparse"), reason)
        XCTAssertTrue(reason.contains("10 Hz to 6 kHz"), reason)
        XCTAssertTrue(reason.contains("30 Hz to 20 kHz"), reason)
        XCTAssertTrue(reason.contains("90%"), reason)
        XCTAssertTrue(try XCTUnwrap(MusicTakeCoverage.refusal(for: musicRecord(name: "None", ranges: []))).contains("nowhere"))
        // The band is capped at 0.45 of the rate, so a 44.1 kHz record is not refused for the grid's last 200 Hz.
        XCTAssertNil(MusicTakeCoverage.refusal(for: musicRecord(name: "44k", ranges: [(10, 19_900)], rate: 44_100)))
        // A sweep or an import is never judged.
        var sweep = MeasurementRecord(name: "Sweep", group: "", createdAt: Date(), sampleRate: 48_000)
        sweep.method = .sweep
        XCTAssertNil(MusicTakeCoverage.refusal(for: sweep))
        XCTAssertEqual(MusicTakeCoverage.minimumCoverage, N60_MEASURE_MUSIC_COVERAGE_MIN)
    }

    func testLibraryHandOffRefusesASparseMusicRecordBeforeAnythingIsCopied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("n60-music-pick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeasurementLibrary(root: root)
        let ir = [Float](repeating: 0, count: 64)
        let full = try library.save(musicRecord(name: "Pink full", ranges: [(10, 20_000)]), impulseResponse: ir)
        let sparse = try library.save(musicRecord(name: "Pink sparse", ranges: [(10, 6_000)]), impulseResponse: ir)
        XCTAssertNoThrow(try library.roomCorrectionAnalysis(left: full, right: full))
        XCTAssertThrowsError(try library.roomCorrectionAnalysis(left: full, right: sparse)) {
            XCTAssertTrue(($0 as? LocalizedError)?.errorDescription?.contains("Pink sparse") == true, "\($0)")
        }
    }

    func testOverlayShadesOnlyMusicRecordsWhereTheyAreNotTrustworthy() {
        let sparse = musicRecord(name: "Sparse", ranges: [(100, 6_000)])
        var sweep = MeasurementRecord(name: "Sweep", group: "", createdAt: Date(), sampleRate: 48_000)
        sweep.method = .sweep
        let bands = MeasurementOverlayShading.bands(records: [sparse, sweep], overlayIDs: [sweep.id, sparse.id])
        XCTAssertEqual(bands.count, 1)
        XCTAssertEqual(bands.first?.id, sparse.id)
        XCTAssertEqual(bands.first?.ranges.map(\.lowHz), [20, 6_000])
        XCTAssertEqual(bands.first?.ranges.map(\.highHz), [100, 20_000])
        XCTAssertTrue(MeasurementOverlayShading.bands(records: [sparse], overlayIDs: []).isEmpty)
    }

    func testAnalysisSourceCarriesTheShadingForMusicRecordsOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("n60-music-ana-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeasurementLibrary(root: root)
        let music = try library.save(musicRecord(name: "Music", ranges: [(100, 6_000)]), impulseResponse: [1, 0, 0, 0])
        var plain = MeasurementRecord(name: "Sweep", group: "", createdAt: Date(), sampleRate: 48_000)
        plain.method = .sweep
        let sweep = try library.save(plain, impulseResponse: [1, 0, 0, 0])
        let a = try MeasurementAnalysisSource.library(music, from: library)
        XCTAssertEqual(a.confidence?.confidentRanges.first?.highHz, 6_000)
        XCTAssertNotNil(a.response)
        let b = try MeasurementAnalysisSource.library(sweep, from: library)
        XCTAssertNil(b.confidence)
        XCTAssertNil(b.response)
    }

    func testExportCarriesTheConfidentRangesAndOtherExportsAreUnchanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("n60-music-exp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeasurementLibrary(root: root)
        let music = try library.save(musicRecord(name: "Music", ranges: [(100, 6_000)], noise: true), impulseResponse: nil)
        for format in [MeasurementTextFormat.rew, .frd] {
            let text = String(decoding: try library.exportCurve(id: music.id, format: format), as: UTF8.self)
            XCTAssertTrue(text.contains("* Confident ranges: 100 Hz to 6 kHz"), text)
            XCTAssertTrue(text.contains("not trustworthy"), text)
            XCTAssertTrue(text.contains("noise during the take"), text)
            let curve = try MeasurementFormats.parse(text, format: format)
            XCTAssertEqual(curve.frequenciesHz.count, 100)
        }
        var plain = MeasurementRecord(name: "Sweep", group: "", createdAt: Date(), sampleRate: 48_000)
        plain.response = music.response
        let sweep = try library.save(plain, impulseResponse: nil)
        XCTAssertFalse(String(decoding: try library.exportCurve(id: sweep.id, format: .rew), as: UTF8.self).contains("Confident"))
    }

    func testStoredArrivalIsTheImpulseResponseIndexNotTheBulkDelay() async throws {
        for rate in Self.rates {
            let env = FakeEnvironment(rate: rate) { Self.echoCapture($0, delay: 200) }
            let c = MusicTakeController(environment: env)
            c.settings.durationSeconds = 10
            await runTake(c)
            let record = try XCTUnwrap(c.record())
            let analysis = try XCTUnwrap(c.analysis)
            let arrival = try XCTUnwrap(record.quality.directArrivalSeconds)
            let index = Int((arrival * rate).rounded())
            let peak = analysis.impulseResponse.indices.max { abs(analysis.impulseResponse[$0]) < abs(analysis.impulseResponse[$1]) }
            XCTAssertEqual(Double(peak ?? -1), Double(index), accuracy: 2, "\(rate): IR peak against stored arrival")
            // True time is the stored index plus the removed whole samples (G143).
            XCTAssertEqual(Double(index + analysis.confidence.removedSamples), 200, accuracy: 2, "\(rate)")
            XCTAssertNil(record.response?.phaseRadians, "the record keeps no phase; it is in the impulse response")
        }
    }

    private func projectFixture() throws -> (root: URL, projects: RoomCorrectionProjectController) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("n60-music-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [])),
            storageURL: root.appendingPathComponent("profiles.json"))
        let projects = RoomCorrectionProjectController(
            profiles: profiles, store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("rc")))
        return (root, projects)
    }

    /// Library button to saved record to correction source, through the production take controller, library model and project.
    func testPinkTakeSavedThenUsedAsACorrectionSourceEndToEnd() async throws {
        let (root, projects) = try projectFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0) }
        let c = MusicTakeController(environment: env)
        c.settings.durationSeconds = 12
        await runTake(c)
        XCTAssertEqual(c.phase, .result)
        let library = MeasurementLibrary(root: root.appendingPathComponent("lib"))
        let saved = try XCTUnwrap(try c.save(to: library))
        let model = MeasurementLibraryModel(library: library)
        model.reload()
        XCTAssertNil(MusicTakeCoverage.refusal(for: try XCTUnwrap(model.records.first { $0.id == saved.id })),
                     "coverage \(MusicTakeCoverage.coverage(of: saved.confidence?.confidentRanges ?? [], band: MusicTakeCoverage.correctionBand(sampleRate: 48_000)))")
        model.useInRoomCorrection(left: saved.id, right: saved.id, projects: projects)
        XCTAssertTrue(model.message?.hasPrefix("Copied") == true, model.message ?? "nil")
        let position = try XCTUnwrap(projects.project?.measurements.first)
        XCTAssertEqual(position.left.impulseResponse.count, Int(saved.confidence?.frameSize ?? -1))
        XCTAssertNil(position.left.transferFunction?.phaseRadians)
    }

    func testSparseFileTakeSavedThenRefusedAsACorrectionSourceWithTheReason() async throws {
        let (root, projects) = try projectFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // A seeded multitone from 40 Hz to 5 kHz: nothing above it.
        let src = 44_100.0
        var phase: [Double] = []
        var seed: UInt64 = 7
        let tones = (0..<240).map { 40 * pow(125, Double($0) / 239) }
        for _ in tones { seed = seed &* 6_364_136_223_846_793_005 &+ 1; phase.append(Double(seed >> 11) / Double(1 << 53) * 2 * .pi) }
        let samples = (0..<Int(src * 12)).map { n -> Float in
            let t = Double(n) / src
            return Float(tones.indices.reduce(0.0) { $0 + sin(2 * .pi * tones[$1] * t + phase[$1]) } * 0.02)
        }
        let reader = FakeReader(section: MusicFileSection(interleaved: samples, channels: 1, sampleRate: src))
        let env = FakeEnvironment(rate: 48_000) { Self.echoCapture($0) }
        let c = MusicTakeController(environment: env, reader: reader)
        c.settings.source = .file(URL(fileURLWithPath: "/tmp/sparse.wav"))
        c.settings.durationSeconds = 10
        await runTake(c)
        XCTAssertEqual(c.phase, .result, "\(c.phase)")
        let library = MeasurementLibrary(root: root.appendingPathComponent("lib"))
        let saved = try XCTUnwrap(try c.save(to: library))
        let model = MeasurementLibraryModel(library: library)
        model.reload()
        model.useInRoomCorrection(left: saved.id, right: saved.id, projects: projects)
        XCTAssertTrue(model.message?.contains("Room Correction needs at least 90%") == true, model.message ?? "nil")
        XCTAssertTrue(projects.project?.measurements.isEmpty ?? true)
    }
}
