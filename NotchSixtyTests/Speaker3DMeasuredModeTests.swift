import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E35 S3 part 4 (G5): "3D sound from two speakers" designed from an in-ear measurement. The four speaker-to-ear responses
/// are put on one time base by the front-left timing chirp in both passes; the canceller designed from them separates the
/// ears of the true plant like the model does, at the eight standard rates, whatever the latency of each pass. Also the
/// capture path from raw ear recordings, the swapped-ear refusal, the store, settings decoding, the runtime's measured
/// design and rate refusal, the controller, the guided flow, the live environment through the calibration route, and the
/// card's screen fit.
@MainActor
final class Speaker3DMeasuredModeTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("speaker3d-measured-\(UUID().uuidString)")
    }

    override func tearDown() {
        flags.resetOverrides()
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: Free-field plant (independent of the designer: point ears, no head model)

    private static let speedOfSound = 343.0
    private static let earSpacing = 0.175

    /// Path length from speaker `s` (0 left, 1 right) to ear `e` (0 left, 1 right), speakers at +-30 degrees and 2 m.
    private static func path(ear e: Int, speaker s: Int) -> Double {
        let angle = 30.0 * Double.pi / 180
        let sx = (s == 0 ? -1.0 : 1.0) * 2 * sin(angle)
        let ex = (e == 0 ? -1.0 : 1.0) * earSpacing / 2
        return hypot(sx - ex, 2 * cos(angle))
    }

    private static let nearest = (0..<2).flatMap { e in (0..<2).map { s in path(ear: e, speaker: s) } }.min()!

    private static func gain(ear e: Int, speaker s: Int) -> Double { nearest / path(ear: e, speaker: s) }

    /// Adds a band-limited impulse (Hann-windowed sinc) of `gain` at fractional frame `at`.
    private static func addImpulse(_ x: inout [Float], at: Double, gain: Double, half: Int = 48) {
        let centre = Int(at.rounded(.down))
        for n in max(0, centre - half + 1)...min(x.count - 1, centre + half) {
            let t = Double(n) - at
            let sinc = t == 0 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
            x[n] += Float(gain * sinc * (0.5 + 0.5 * cos(Double.pi * t / Double(half))))
        }
    }

    /// The flight time from speaker `s` to ear `e`, in frames.
    private static func flight(ear e: Int, speaker s: Int, rate: Double) -> Double {
        path(ear: e, speaker: s) / speedOfSound * rate
    }

    /// A pass as the capture would hand it over: both ears' responses from the start of the sweep, with `latency` frames
    /// of output-to-input latency before the flight time, and the chirp's arrival at the left ear on the same clock.
    private static func syntheticPass(speaker s: Int, latency: Double, rate: Double, level: Double = 0.02) -> Speaker3DSpeakerPass {
        let frames = Int(latency + flight(ear: 1, speaker: s, rate: rate)) + Int(0.06 * rate)
        var ears: [[Float]] = [[Float](repeating: 0, count: frames), [Float](repeating: 0, count: frames)]
        for e in 0..<2 { addImpulse(&ears[e], at: latency + flight(ear: e, speaker: s, rate: rate), gain: level * gain(ear: e, speaker: s)) }
        return Speaker3DSpeakerPass(
            leftEar: ears[0], rightEar: ears[1],
            leftArrivalFrames: latency + flight(ear: 0, speaker: s, rate: rate),
            rightArrivalFrames: latency + flight(ear: 1, speaker: s, rate: rate),
            // The chirp plays on the front-left speaker, a fixed slot position ahead of the sweep, in both passes.
            referenceArrivalFrames: 2_400.25 + latency + flight(ear: 0, speaker: 0, rate: rate))
    }

    /// Own ear over other ear (power sums, 300 Hz to min(8 kHz, 0.45 fs)) of the canceller `parameters` on the TRUE plant.
    private static func trueSeparationDB(_ parameters: [Float], rate: Double) -> Double {
        let taps = Int(parameters[0])
        let filters = (0..<4).map { k in Array(parameters[(4 + k * taps)..<(4 + (k + 1) * taps)]) }
        func dtft(_ x: [Float], _ w: Double) -> (re: Double, im: Double) {
            // Horner in z = e^{-jw}: sum x[n] z^n.
            let zr = cos(w), zi = -sin(w)
            var ar = 0.0, ai = 0.0
            for v in x.reversed() {
                let r = ar * zr - ai * zi + Double(v)
                ai = ar * zi + ai * zr
                ar = r
            }
            return (ar, ai)
        }
        var own = 0.0, other = 0.0
        let high = min(8_000, 0.45 * rate)
        var f = 300.0
        while f <= high {
            let w = 2 * Double.pi * f / rate
            let c = filters.map { dtft($0, w) }  // c[s * 2 + j]: speaker s from input j
            for j in 0..<2 {
                for e in 0..<2 {
                    var re = 0.0, im = 0.0
                    for s in 0..<2 {
                        let phase = -2 * Double.pi * f * path(ear: e, speaker: s) / speedOfSound
                        let hr = gain(ear: e, speaker: s) * cos(phase), hi = gain(ear: e, speaker: s) * sin(phase)
                        let cs = c[s * 2 + j]
                        re += hr * cs.re - hi * cs.im
                        im += hr * cs.im + hi * cs.re
                    }
                    if e == j { own += re * re + im * im } else { other += re * re + im * im }
                }
            }
            f *= pow(2, 1.0 / 6)
        }
        return 10 * log10(own / other)
    }

    // MARK: One time base

    func testMeasuredCancellerSeparatesTheTruePlantLikeTheModelAtEveryRate() throws {
        for rate in Self.rates {
            let latency = (0.0123 * rate).rounded()
            let drift = (0.0007 * rate).rounded()  // the second pass's transport came up 0.7 ms later
            let left = Self.syntheticPass(speaker: 0, latency: latency, rate: rate)
            let right = Self.syntheticPass(speaker: 1, latency: latency + drift, rate: rate)
            let measurement = try Speaker3DMeasurementAssembler.combine(left: left, right: right, sampleRate: rate)
            XCTAssertEqual(measurement.passOffsetFrames, Int(drift), "\(rate)")
            XCTAssertEqual(measurement.leftSpeakerLeftEar.count,
                           Speaker3DMeasurementAssembler.frames(0.002, rate) + Speaker3DMeasurementAssembler.frames(0.05, rate))
            let design = try measurement.design()
            let separation = Self.trueSeparationDB(design.parameters, rate: rate)
            let model = try CrosstalkCancellerDesign.model(sampleRate: rate, halfAngleDegrees: 30, distanceMeters: 2, strength: 1)
            XCTAssertGreaterThan(separation, 15, "\(rate)")
            // The core's figure is a power sum over linear bins from 200 Hz to 8 kHz, not this log-grid average, so it is
            // compared with the model design's own figure rather than with the true separation.
            XCTAssertEqual(design.predictedSeparationDB, model.predictedSeparationDB, accuracy: 1.5, "predicted figure like the model at \(rate)")
            XCTAssertEqual(separation, Self.trueSeparationDB(model.parameters, rate: rate), accuracy: 1.5, "like the model at \(rate)")

            // Each pass on its own clock (what G5 fixed): the relative timing of the speakers is wrong and so is the canceller.
            let ownClocks = try Speaker3DMeasurementAssembler.combine(left: left, right: right, sampleRate: rate, alignOnReference: false)
            let lost = Self.trueSeparationDB(try ownClocks.design().parameters, rate: rate)
            XCTAssertLessThan(lost, separation - 6, "\(rate): \(lost) dB without the shared chirp, \(separation) dB with it")
        }
    }

    func testLatencyOfEitherPassDoesNotChangeTheMeasurement() throws {
        for rate in [48_000.0, 384_000] {
            let base = (0.01 * rate).rounded()
            func measured(_ l: Double, _ r: Double) throws -> Speaker3DMeasurement {
                try Speaker3DMeasurementAssembler.combine(
                    left: Self.syntheticPass(speaker: 0, latency: l, rate: rate),
                    right: Self.syntheticPass(speaker: 1, latency: r, rate: rate), sampleRate: rate)
            }
            let reference = try measured(base, base)
            for (l, r) in [(base, base + 37), (base + 211, base + 211), (base + 90, base - 45)] {
                let other = try measured(l, r)
                XCTAssertEqual(other.passOffsetFrames, Int(r - l), "\(rate)")
                for (a, b) in [(reference.leftSpeakerLeftEar, other.leftSpeakerLeftEar),
                               (reference.leftSpeakerRightEar, other.leftSpeakerRightEar),
                               (reference.rightSpeakerLeftEar, other.rightSpeakerLeftEar),
                               (reference.rightSpeakerRightEar, other.rightSpeakerRightEar)] {
                    XCTAssertEqual(a.count, b.count)
                    XCTAssertLessThan(zip(a, b).map { abs($0 - $1) }.max() ?? 1, 1e-6, "\(rate), latencies \(l) and \(r)")
                }
            }
        }
    }

    func testSwappedEarMicrophonesAreRefused() throws {
        let rate = 96_000.0
        func swapped(_ p: Speaker3DSpeakerPass) -> Speaker3DSpeakerPass {
            Speaker3DSpeakerPass(leftEar: p.rightEar, rightEar: p.leftEar, leftArrivalFrames: p.rightArrivalFrames,
                                 rightArrivalFrames: p.leftArrivalFrames, referenceArrivalFrames: p.referenceArrivalFrames)
        }
        let left = Self.syntheticPass(speaker: 0, latency: 900, rate: rate)
        let right = Self.syntheticPass(speaker: 1, latency: 900, rate: rate)
        XCTAssertThrowsError(try Speaker3DMeasurementAssembler.combine(left: swapped(left), right: swapped(right), sampleRate: rate)) {
            XCTAssertEqual($0 as? Speaker3DMeasurementError, .earsSwapped)
        }
        XCTAssertNoThrow(try Speaker3DMeasurementAssembler.combine(left: left, right: right, sampleRate: rate))
    }

    // MARK: Capture path

    /// Raw ear recordings of both passes, laid out as the transport plays them (chirp slot, then the sweep), through the
    /// production processing: the chirp is read, the slot removed, the sweep deconvolved, and the result designs like
    /// the direct responses. 48 and 384 kHz.
    func testRawRecordingsOfBothPassesDesignLikeTheDirectResponses() throws {
        for rate in [48_000.0, 384_000] {
            let program = try RoomCorrectionSweepGenerator().makeProgram(settings: RoomCorrectionSweepSettings(
                sampleRate: rate, startFrequencyHz: 50, endFrequencyHz: min(20_000, 0.45 * rate), durationSeconds: 0.5,
                levelDBFS: -12, leadInSeconds: 0.05, tailSeconds: 0.2, fadeSeconds: 0.01))
            let timing = try SeparateDeviceTiming(program: program)
            let total = timing.extendedFrameCount(of: program)
            let latency = (0.004 * rate).rounded()
            let drift = (0.0005 * rate).rounded()
            /// What ear `e` records when `signal` plays on speaker `s` from frame `start`, `delay` frames of latency later.
            func heard(_ signal: [Float], start: Int, ear e: Int, speaker s: Int, delay: Double, into out: inout [Float]) {
                var ir = [Float](repeating: 0, count: Int(Self.flight(ear: 1, speaker: 1, rate: rate)) + 200)
                let at = Self.flight(ear: e, speaker: s, rate: rate)
                Self.addImpulse(&ir, at: at, gain: 0.5 * Self.gain(ear: e, speaker: s))
                let offset = start + Int(delay)
                for (k, h) in ir.enumerated() where h != 0 {
                    for (i, v) in signal.enumerated() where offset + k + i < out.count { out[offset + k + i] += h * v }
                }
            }
            var captures: [[[Float]]] = []
            for s in 0..<2 {
                let delay = s == 0 ? latency : latency + drift
                var ears = [[Float](repeating: 0, count: total), [Float](repeating: 0, count: total)]
                for e in 0..<2 {
                    heard(timing.chirp, start: timing.chirpStartFrame, ear: e, speaker: 0, delay: delay, into: &ears[e])
                    heard(program.sweepSamples, start: program.leadInFrames + timing.extraFrames, ear: e, speaker: s,
                          delay: delay, into: &ears[e])
                }
                captures.append(ears)
            }
            let left = try Speaker3DMeasurementCapture.process(captures: captures[0], timing: timing, program: program, sampleRate: rate)
            let right = try Speaker3DMeasurementCapture.process(captures: captures[1], timing: timing, program: program, sampleRate: rate)
            XCTAssertTrue(left.quality.isAcceptable && right.quality.isAcceptable, "\(rate)")
            XCTAssertEqual(right.pass.referenceArrivalFrames - left.pass.referenceArrivalFrames, drift, accuracy: 0.25, "\(rate)")
            let measurement = try Speaker3DMeasurementAssembler.combine(left: left.pass, right: right.pass, sampleRate: rate)
            XCTAssertEqual(measurement.passOffsetFrames, Int(drift), "\(rate)")
            let captured = Self.trueSeparationDB(try measurement.design().parameters, rate: rate)
            let direct = Self.trueSeparationDB(try Speaker3DMeasurementAssembler.combine(
                left: Self.syntheticPass(speaker: 0, latency: 1_000, rate: rate),
                right: Self.syntheticPass(speaker: 1, latency: 1_000, rate: rate), sampleRate: rate).design().parameters, rate: rate)
            XCTAssertEqual(captured, direct, accuracy: 1.5, "\(rate)")
        }
    }

    // MARK: Store and settings

    private func measurement(rate: Double = 48_000) throws -> Speaker3DMeasurement {
        try Speaker3DMeasurementAssembler.combine(
            left: Self.syntheticPass(speaker: 0, latency: 600, rate: rate),
            right: Self.syntheticPass(speaker: 1, latency: 620, rate: rate), sampleRate: rate,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testStoreRoundTripsBitExactAndNamesAMissingFile() throws {
        let store = Speaker3DMeasurementStore(rootURL: root)
        let m = try measurement(rate: 352_800)
        let reference = try store.save(m)
        XCTAssertEqual(reference, m.reference)
        XCTAssertEqual(try store.load(reference), m)
        var other = reference
        other.id = UUID()
        XCTAssertThrowsError(try store.load(other)) { XCTAssertEqual($0 as? Speaker3DMeasurementError, .notFound) }
        var wrongRate = reference
        wrongRate.sampleRate = 48_000
        XCTAssertThrowsError(try store.load(wrongRate)) { XCTAssertEqual($0 as? Speaker3DMeasurementError, .notFound) }
    }

    func testSettingsKeepTheSourceAndOlderOrNewerFilesFallBackToTheModel() throws {
        let reference = try measurement().reference
        let settings = Speaker3DSettings(enabled: true, source: .measured, measurement: reference)
        XCTAssertEqual(try JSONDecoder().decode(Speaker3DSettings.self, from: JSONEncoder().encode(settings)), settings)
        let older = #"{"enabled":true,"strength":0.5,"halfAngleDegrees":20,"distanceMeters":1.5}"#
        let decodedOlder = try JSONDecoder().decode(Speaker3DSettings.self, from: Data(older.utf8))
        XCTAssertEqual(decodedOlder.source, .model)
        XCTAssertNil(decodedOlder.measurement)
        let newer = #"{"enabled":true,"source":"hologram","measurement":{"bogus":1}}"#
        let decodedNewer = try JSONDecoder().decode(Speaker3DSettings.self, from: Data(newer.utf8))
        XCTAssertEqual(decodedNewer.source, .model)
        XCTAssertNil(decodedNewer.measurement)
        XCTAssertEqual(Speaker3DSettings(enabled: true, source: .measured).issue, .noMeasurement)
    }

    // MARK: Runtime

    func testRuntimeDesignsFromTheStoredMeasurementOnceAndRefusesAnotherRate() throws {
        let store = Speaker3DMeasurementStore(rootURL: root)
        let m = try measurement(rate: 96_000)
        let reference = try store.save(m)
        let runtime = Speaker3DRuntime()
        runtime.measurementStore = store
        let settings = Speaker3DSettings(enabled: true, strength: 0.6, source: .measured, measurement: reference)
        let staged = runtime.stage(settings, sampleRate: 96_000, placement: .stereo(headphones: false))
        let parameters = try XCTUnwrap(staged.parameters, "\(staged.status)")
        let expected = try m.design()
        XCTAssertEqual(Array(parameters[3...]), Array(expected.parameters[3...]), "the stage carries the measured design")
        XCTAssertEqual(parameters[2], 0.6)
        guard case .active(let separation, _, _) = staged.status else { return XCTFail("\(staged.status)") }
        XCTAssertEqual(separation, expected.predictedSeparationDB, accuracy: 1e-9)
        XCTAssertEqual(runtime.designCount, 1)

        // Cached by measurement: the file is not read again.
        try FileManager.default.removeItem(at: root)
        XCTAssertNotNil(runtime.stage(settings, sampleRate: 96_000, placement: .stereo(headphones: false)).parameters)
        XCTAssertEqual(runtime.designCount, 1)

        // Another output rate is named, never resampled.
        XCTAssertEqual(runtime.stage(settings, sampleRate: 48_000, placement: .stereo(headphones: false)).status,
                       .refused(Speaker3DStatus.measurementRateReason(measured: 96_000, output: 48_000)))
        // A measurement that is gone is named too.
        var gone = settings
        gone.measurement = Speaker3DMeasurementReference(id: UUID(), sampleRate: 96_000, createdAt: Date())
        XCTAssertEqual(runtime.stage(gone, sampleRate: 96_000, placement: .stereo(headphones: false)).status,
                       .refused(Speaker3DMeasurementError.notFound.errorDescription ?? ""))
        var none = settings
        none.measurement = nil
        XCTAssertEqual(runtime.stage(none, sampleRate: 96_000, placement: .stereo(headphones: false)).status,
                       .refused(Speaker3DError.noMeasurement.errorDescription ?? ""))
        // The model source still designs from the angle.
        var model = settings
        model.source = .model
        XCTAssertNotNil(runtime.stage(model, sampleRate: 48_000, placement: .stereo(headphones: false)).parameters)
    }

    // MARK: Controller

    private final class FakeEngine: Speaker3DEngine {
        var speaker3DSettings = Speaker3DSettings()
        var speaker3DStatus: Speaker3DStatus = .off
        var prepared: [UUID] = []
        var discarded: [UUID] = []
        func applySpeaker3D(_ settings: Speaker3DSettings) throws { speaker3DSettings = settings }
        func prepareMeasuredDesign(_ reference: Speaker3DMeasurementReference) async { prepared.append(reference.id) }
        func discardMeasurement(_ reference: Speaker3DMeasurementReference) throws { discarded.append(reference.id) }
    }

    private func stereoArrangement() -> SystemArrangement {
        let uid = "speaker3d-measured-dac"
        return SystemArrangement(
            outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
            layout: .stereo, bass: .fullRange, subwooferCount: 0,
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 1)))])
    }

    func testControllerSwitchesSourceOnlyWithAMeasurementAndUsesANewOne() async throws {
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        try profiles.replaceSelectedSystemArrangement(stereoArrangement())
        let engine = FakeEngine()
        let controller = Speaker3DController(engine: engine, profiles: profiles, roomGeometry: { nil })
        controller.setSource(.measured)
        XCTAssertEqual(controller.lastError, Speaker3DError.noMeasurement.errorDescription)
        XCTAssertEqual(engine.speaker3DSettings.source, .model)
        XCTAssertNil(controller.measurementNote)

        let reference = try measurement().reference
        await controller.useMeasurement(reference)
        XCTAssertEqual(engine.speaker3DSettings.source, .measured)
        XCTAssertEqual(engine.speaker3DSettings.measurement, reference)
        XCTAssertTrue(engine.speaker3DSettings.enabled)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.systemArrangement?.speaker3D, engine.speaker3DSettings)
        XCTAssertNotNil(controller.measurementNote)

        controller.setSource(.model)
        XCTAssertEqual(engine.speaker3DSettings.source, .model)
        XCTAssertEqual(engine.speaker3DSettings.measurement, reference, "switching back keeps the measurement")
        controller.setSource(.measured)
        XCTAssertEqual(engine.speaker3DSettings.source, .measured)
    }

    /// G11: the delete reaches the engine only when no System profile refers to the measurement; the replaced one goes too.
    func testControllerDeletesAMeasurementOnceNoProfileUsesIt() async throws {
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        try profiles.replaceSelectedSystemArrangement(stereoArrangement())
        let engine = FakeEngine()
        let controller = Speaker3DController(engine: engine, profiles: profiles, roomGeometry: { nil })
        let first = try measurement().reference
        let second = try measurement().reference
        await controller.useMeasurement(first)
        XCTAssertEqual(engine.prepared, [first.id], "designed off the main actor before the settings publish")
        await controller.useMeasurement(second)
        XCTAssertEqual(engine.discarded, [first.id], "the replaced measurement's file goes")
        controller.deleteMeasurement()
        XCTAssertNil(engine.speaker3DSettings.measurement)
        XCTAssertEqual(engine.speaker3DSettings.source, .model)
        XCTAssertNil(controller.measurementNote)
        XCTAssertEqual(engine.discarded, [first.id, second.id])
        controller.deleteMeasurement()
        XCTAssertEqual(engine.discarded.count, 2, "nothing left to delete")
    }

    /// G20: a stored measured source is read and designed off the main actor when the profiles load, so the first graph
    /// build hits the cache; with the flag off nothing is read.
    func testLaunchPreloadsTheStoredMeasuredDesignOffTheMainActor() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let store = Speaker3DMeasurementStore(rootURL: root)
        let reference = try store.save(try measurement())
        var arrangement = stereoArrangement()
        arrangement.speaker3D = Speaker3DSettings(enabled: true, source: .measured, measurement: reference)
        let url = root.appendingPathComponent("profiles.json")
        let first = ProductProfileController(engine: AudioIOEngine(), storageURL: url)
        try first.replaceSelectedSystemArrangement(arrangement)

        flags.setEnabled(false, for: .speaker3D)  // graduated (default on): the off path needs the override
        let offEngine = AudioIOEngine()
        offEngine.speaker3DRuntime.measurementStore = store
        let off = ProductProfileController(engine: offEngine, storageURL: url)
        XCTAssertNil(off.measuredSpeaker3DPreload, "flag off: nothing is read")
        XCTAssertEqual(offEngine.speaker3DRuntime.designCount, 0)

        flags.setEnabled(true, for: .speaker3D)
        let engine = AudioIOEngine()
        engine.speaker3DRuntime.measurementStore = store
        let launched = ProductProfileController(engine: engine, storageURL: url)
        await launched.measuredSpeaker3DPreload?.value
        XCTAssertEqual(engine.speaker3DRuntime.designCount, 1)
        try FileManager.default.removeItem(at: root)
        let settings = Speaker3DSettings(enabled: true, source: .measured, measurement: reference)
        XCTAssertNotNil(engine.speaker3DRuntime.stage(settings, sampleRate: 48_000, placement: .stereo(headphones: false)).parameters)
        XCTAssertEqual(engine.speaker3DRuntime.designCount, 1, "graph build reads no file")
    }

    // MARK: Store delete and prepare

    func testStoreDeletesAndPrunesUnreferencedFiles() throws {
        let store = Speaker3DMeasurementStore(rootURL: root)
        let a = try store.save(try measurement()), b = try store.save(try measurement()), c = try store.save(try measurement())
        XCTAssertEqual(Set(store.savedIDs()), [a.id, b.id, c.id])
        try store.delete(a)
        XCTAssertThrowsError(try store.load(a))
        XCTAssertNoThrow(try store.delete(a), "a missing file is not an error")
        XCTAssertEqual(store.prune(keeping: [b.id]), 1)
        XCTAssertEqual(store.savedIDs(), [b.id])
        XCTAssertNoThrow(try store.load(b))
    }

    /// G13: the design is made before the graph build, so the build reads no file.
    @MainActor
    func testPrepareMeasuredFillsTheCacheOffTheMainActorAndRemembersARefusal() async throws {
        let store = Speaker3DMeasurementStore(rootURL: root)
        let reference = try store.save(try measurement(rate: 96_000))
        let runtime = Speaker3DRuntime()
        runtime.measurementStore = store
        await runtime.prepareMeasured(reference)
        XCTAssertEqual(runtime.designCount, 1)
        await runtime.prepareMeasured(reference)
        XCTAssertEqual(runtime.designCount, 1, "already cached")
        try FileManager.default.removeItem(at: root)
        let settings = Speaker3DSettings(enabled: true, source: .measured, measurement: reference)
        XCTAssertNotNil(runtime.stage(settings, sampleRate: 96_000, placement: .stereo(headphones: false)).parameters)
        XCTAssertEqual(runtime.designCount, 1, "the stage hit the prepared design")

        let missing = Speaker3DMeasurementReference(id: UUID(), sampleRate: 96_000, createdAt: Date())
        await runtime.prepareMeasured(missing)
        var gone = settings
        gone.measurement = missing
        XCTAssertEqual(runtime.stage(gone, sampleRate: 96_000, placement: .stereo(headphones: false)).status,
                       .refused(Speaker3DMeasurementError.notFound.errorDescription ?? ""))
        runtime.forgetMeasured(reference.id)
        XCTAssertNil(runtime.stage(settings, sampleRate: 96_000, placement: .stereo(headphones: false)).parameters,
                     "a forgotten design is read again, and the file is gone")
    }

    // MARK: Flow

    private final class FakeEnvironment: Speaker3DMeasureEnvironment {
        var begins = 0, finishes = 0
        var passes: [OutputProgramRole] = []
        var qualities: [BRIRPassQuality] = []
        var saved: [Speaker3DMeasurement] = []
        let rate: Double
        init(rate: Double) { self.rate = rate }
        func beginSession() throws { begins += 1 }
        func finishSession() { finishes += 1 }
        func speakerPass(role: OutputProgramRole, ears: MeasurementSeatPlan, sampleRate: Double) async throws
            -> (pass: Speaker3DSpeakerPass, quality: BRIRPassQuality) {
            passes.append(role)
            let quality = qualities.isEmpty ? BRIRPassQuality(snrDB: 60, clippedSamples: 0) : qualities.removeFirst()
            return (Speaker3DMeasuredModeTests.syntheticPass(speaker: role == .frontLeft ? 0 : 1, latency: 500, rate: rate), quality)
        }
        func save(_ measurement: Speaker3DMeasurement) throws -> Speaker3DMeasurementReference {
            saved.append(measurement)
            return measurement.reference
        }
    }

    private func device(_ id: UInt32) -> AudioInputDevice {
        AudioInputDevice(deviceID: id, uid: "ears-\(id)", name: "Ears \(id)", nominalSampleRate: 48_000, availableSampleRateRanges: [])
    }

    func testFlowCapturesBothSpeakersRetriesABadPassAndSavesOnlyAtTheEnd() async throws {
        let environment = FakeEnvironment(rate: 48_000)
        let flow = Speaker3DMeasureFlow(environment: environment, sampleRate: 48_000)
        XCTAssertNotNil(flow.blocker)
        flow.leftEar = MeasurementSeat(device: device(1), channelIndex: 0)
        flow.rightEar = MeasurementSeat(device: device(2), channelIndex: 1)
        XCTAssertEqual(flow.blocker, Speaker3DMeasurementError.invalidMicrophones.errorDescription, "one interface, one clock")
        flow.rightEar = MeasurementSeat(device: device(1), channelIndex: 0)
        XCTAssertNotNil(flow.blocker, "two different channels")
        flow.rightEar = MeasurementSeat(device: device(1), channelIndex: 1)
        XCTAssertNil(flow.blocker)
        flow.advance()
        XCTAssertEqual(flow.step, .capture)

        environment.qualities = [BRIRPassQuality(snrDB: 60, clippedSamples: 0), BRIRPassQuality(snrDB: 60, clippedSamples: 40)]
        await flow.capture()
        XCTAssertEqual(flow.currentSpeaker, .frontRight)
        await flow.capture()
        XCTAssertNotNil(flow.problem, "a clipped pass is offered again")
        XCTAssertEqual(flow.currentSpeaker, .frontRight)
        XCTAssertEqual(flow.step, .capture)
        XCTAssertTrue(environment.saved.isEmpty)
        await flow.capture()
        XCTAssertEqual(flow.step, .review)
        XCTAssertEqual(environment.passes, [.frontLeft, .frontRight, .frontRight])
        XCTAssertEqual([environment.begins, environment.finishes], [1, 1], "one session over both passes, released before review")
        XCTAssertNotNil(flow.result)
        XCTAssertTrue(environment.saved.isEmpty, "nothing is stored before Save")

        let reference = try XCTUnwrap(flow.save())
        XCTAssertEqual(flow.step, .saved)
        XCTAssertEqual(environment.saved.map(\.reference), [reference])
    }

    func testFlowCancelReleasesTheSessionAndDropsThePasses() async throws {
        let environment = FakeEnvironment(rate: 48_000)
        let flow = Speaker3DMeasureFlow(environment: environment, sampleRate: 48_000)
        flow.leftEar = MeasurementSeat(device: device(1), channelIndex: 0)
        flow.rightEar = MeasurementSeat(device: device(1), channelIndex: 1)
        flow.advance()
        await flow.capture()
        XCTAssertEqual(flow.passes.count, 1)
        flow.cancel()
        XCTAssertEqual(flow.step, .microphones)
        XCTAssertTrue(flow.passes.isEmpty)
        XCTAssertEqual([environment.begins, environment.finishes], [1, 1])
        XCTAssertTrue(environment.saved.isEmpty)
    }

    // MARK: Live environment through the calibration route

    /// The production environment on the offline reference rig (a real calibration controller, the speaker arrangement
    /// and the multi-microphone runner over a simulated room): the left pass carries its own chirp, the right pass plays
    /// it on the front-left channel, and a latency change between the passes is measured from the chirp.
    func testLiveEnvironmentRunsBothPassesThroughTheCalibrationRouteWithTheChirp() async throws {
        let rate = 48_000.0
        let rig = try OfflineSetupRig(rate: rate)
        defer { rig.tearDown() }
        rig.chooseTwoPointOneThroughWizard()
        rig.calibration.prepareForUse()
        let transports = rig.transports
        let environment = Speaker3DLiveMeasureEnvironment(
            calibration: rig.calibration, store: Speaker3DMeasurementStore(rootURL: root),
            transport: { pass in
                { primary, additional in
                    try transports.makeMultiMic(
                        program: pass.program, outputChannel: pass.physicalOutputChannel, primary: primary,
                        additional: additional, outputSweepSamples: pass.outputSweepSamples, referenceProgram: pass.referenceProgram)
                }
            })
        let mic = try XCTUnwrap(rig.microphone.inputDevices.first)
        let ears = try MeasurementSeatPlan(seats: [MeasurementSeat(device: mic, channelIndex: 0), MeasurementSeat(device: mic, channelIndex: 1)])
        try environment.beginSession()
        XCTAssertThrowsError(try rig.calibration.beginExternalPass(), "the measurement path is claimed")
        let left = try await environment.speakerPass(role: .frontLeft, ears: ears, sampleRate: rate)
        transports.clockOffsetFrames = [37, 37]
        let right = try await environment.speakerPass(role: .frontRight, ears: ears, sampleRate: rate)
        environment.finishSession()
        XCTAssertNoThrow(try rig.calibration.beginExternalPass(), "released")
        rig.calibration.endExternalPass()

        XCTAssertEqual(transports.passSweeps.map(\.chirp), [true, true])
        XCTAssertEqual(transports.passSweeps.map(\.selfChirp), [true, false], "front left carries its own chirp")
        XCTAssertTrue(left.quality.isAcceptable && right.quality.isAcceptable)
        XCTAssertEqual(right.pass.referenceArrivalFrames - left.pass.referenceArrivalFrames, 37, accuracy: 0.5)
        do {
            _ = try await environment.speakerPass(role: .frontLeft, ears: ears, sampleRate: 96_000)
            XCTFail("a pass at another rate is refused")
        } catch {
            XCTAssertEqual(error as? Speaker3DMeasurementError, .sampleRateChanged)
        }
    }

    // MARK: Card

    /// G12: the "Measure at my ears…" action, called directly (the hosted-page harness cannot see the button).
    func testMeasureLauncherBuildsAFlowAtTheOutputRate() throws {
        let rig = try OfflineSetupRig(rate: 96_000)
        defer { rig.tearDown() }
        let flow = try XCTUnwrap(Speaker3DMeasureLauncher.makeFlow(calibration: rig.calibration))
        XCTAssertEqual(flow.sampleRate, 96_000)
        XCTAssertEqual(flow.step, .microphones)
    }

    func testCardWithMeasureButtonFitsAtBothReferenceSizes() throws {
        flags.setEnabled(true, for: .speaker3D)
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        try rig.profiles.replaceSelectedSystemArrangement(stereoArrangement())
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                // The Playback > 3D sound page as the root view hosts it, with the calibration controller in the environment.
                ProductionSpeaker3DView(engine: rig.engine, profiles: rig.profiles).environment(\.speaker3DCalibration, rig.calibration),
                size: size)
            // A plain SwiftUI button is drawn, not hosted as an NSButton, so the harness cannot see "Measure at my ears"
            // (G107 limit); the segmented "Design from" picker in the same reflowing row is checked instead.
            XCTAssertTrue(page.has("My in-ear measurement"), page.outline)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "laid-out width at \(size.width)")
            for control in page.controls where [.popup, .segmented, .toggle, .slider, .button].contains(control.kind) {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) at \(size.width)")
            }
        }
    }
}
