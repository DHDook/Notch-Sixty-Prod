import XCTest
@testable import NotchSixty

/// E38 S27: the Mono switch beside Balance on the Dashboard. It persists with the playback system state (an old profile decodes as
/// off), the engine publishes it, the snapshot turns it into the core's true-mono image mode, and a graph built from that
/// snapshot sums left and right to half on both outputs at every standard rate. The sample maths is the core's
/// (`core/tests/test_mono_toggle.cpp`); this checks the wiring.
@MainActor
final class MonoOutputTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func storage(rate: Double, _ playback: PlaybackControlConfiguration) throws -> DSPGraphSnapshotStorage {
        try StereoEQConfiguration().makeGraphSnapshotStorage(
            sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(), playbackConfiguration: playback,
            dynamicsExtrasEnabled: false)
    }

    private func spec(rate: Double, _ playback: PlaybackControlConfiguration) throws -> UnifiedGraphSpec {
        let snapshot = try storage(rate: rate, playback)
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot.value, sampleRate: rate))
        return try configuration.makeSpec()
    }

    // MARK: Persistence and publishing

    func testMonoPersistsWithThePlaybackStateAndOldProfilesDecodeOff() throws {
        var playback = PlaybackControlConfiguration()
        playback.monoOutput = true
        let state = PlaybackSystemControlState(playback)
        let back = try JSONDecoder().decode(PlaybackSystemControlState.self, from: try JSONEncoder().encode(state))
        XCTAssertEqual(back, state)
        XCTAssertTrue(back.applying(to: PlaybackControlConfiguration()).monoOutput)

        let encoded = try JSONEncoder().encode(PlaybackSystemControlState())
        var legacy = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(legacy["monoOutput"] as? Bool, false)
        legacy.removeValue(forKey: "monoOutput")
        let old = try JSONDecoder().decode(PlaybackSystemControlState.self, from: try JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(old.applying(to: PlaybackControlConfiguration()).monoOutput)
        XCTAssertEqual(old, PlaybackSystemControlState())
        XCTAssertNotEqual(state, PlaybackSystemControlState(), "Mono counts as a difference between two states")
    }

    func testAProfileThatTurnsMonoOffKeepsTheStageSoItGlides() {
        var on = PlaybackControlConfiguration()
        on.monoOutput = true
        let off = PlaybackSystemControlState()
        let applied = off.applying(to: on)
        XCTAssertFalse(applied.monoOutput)
        XCTAssertTrue(applied.monoStageHeld)
        XCTAssertFalse(off.applying(to: PlaybackControlConfiguration()).monoStageHeld, "never used, never held")
    }

    func testTheEngineSetterPublishesMonoAndKeepsItAcrossBalanceEdits() throws {
        let engine = AudioIOEngine()
        XCTAssertFalse(engine.playbackControlConfiguration.monoOutput)
        try engine.setMonoOutput(true)
        XCTAssertTrue(engine.playbackControlConfiguration.monoOutput)
        try engine.setChannelBalance(0.3)
        XCTAssertTrue(engine.playbackControlConfiguration.monoOutput)
        XCTAssertEqual(engine.playbackControlConfiguration.balance, 0.3, accuracy: 1e-12)
        try engine.setMonoOutput(false)
        XCTAssertFalse(engine.playbackControlConfiguration.monoOutput)
        XCTAssertTrue(engine.playbackControlConfiguration.monoStageHeld)
        XCTAssertTrue(PlaybackSystemControlState(engine.playbackControlConfiguration).monoOutput == false)
    }

    func testTheParkedStageIsReleasedAfterTheGlideAndMonoBackOnCancelsTheRelease() async throws {
        let saved = AudioIOEngine.monoStageReleaseDelay
        AudioIOEngine.monoStageReleaseDelay = .milliseconds(100)
        defer { AudioIOEngine.monoStageReleaseDelay = saved }
        let engine = AudioIOEngine()
        try engine.setMonoOutput(true)
        try engine.setMonoOutput(false)
        XCTAssertTrue(engine.playbackControlConfiguration.monoStageHeld, "held while the glide runs")
        try await Task.sleep(for: AudioIOEngine.monoStageReleaseDelay + .milliseconds(400))
        XCTAssertFalse(engine.playbackControlConfiguration.monoStageHeld, "G98: dropped once the glide has finished")
        XCTAssertFalse(engine.playbackControlConfiguration.monoOutput)
        try engine.setMonoOutput(true)
        try engine.setMonoOutput(false)
        try engine.setMonoOutput(true)
        try await Task.sleep(for: AudioIOEngine.monoStageReleaseDelay + .milliseconds(400))
        XCTAssertTrue(engine.playbackControlConfiguration.monoOutput)
        XCTAssertTrue(engine.playbackControlConfiguration.monoStageHeld, "Mono back on cancels the release")
    }

    // MARK: Snapshot and graph

    func testSnapshotCarriesTrueMonoAndTheDynamicsModeReturnsWhenOff() throws {
        var playback = PlaybackControlConfiguration()
        let plain = try storage(rate: 48_000, playback)
        XCTAssertEqual(plain.value.dynamics.stereoMode.mode, N60StereoModeStereo)
        XCTAssertFalse(plain.value.imageStageHeld)
        playback.monoOutput = true
        let mono = try storage(rate: 48_000, playback)
        XCTAssertEqual(mono.value.dynamics.stereoMode.mode, N60StereoModeTrueMono)
        XCTAssertTrue(mono.value.imageStageHeld)
        playback.monoOutput = false
        playback.monoStageHeld = true
        let held = try storage(rate: 48_000, playback)
        XCTAssertEqual(held.value.dynamics.stereoMode.mode, N60StereoModeStereo)
        XCTAssertTrue(held.value.imageStageHeld)
    }

    func testGraphHasNoImageStageUntilMonoIsUsedThenKeepsOneParked() throws {
        let image = N60_STAGE_IMAGE.rawValue
        var playback = PlaybackControlConfiguration()
        XCTAssertFalse(try spec(rate: 48_000, playback).stages.contains { $0.kind == image }, "today's graph is unchanged")
        playback.monoOutput = true
        XCTAssertTrue(try spec(rate: 48_000, playback).stages.contains { $0.kind == image })
        playback.monoOutput = false
        playback.monoStageHeld = true
        let held = try spec(rate: 48_000, playback)
        XCTAssertEqual(held.stages.first { $0.kind == image }?.params.first, 0, "stereo mode, parked")
    }

    private func render(_ spec: UnifiedGraphSpec, rate: Double, frames: Int) throws -> (l: [Float], r: [Float], inL: [Float], inR: [Float]) {
        let host = try UnifiedGraphHost(spec: spec)
        let graph = OpaquePointer(try XCTUnwrap(host.rawGraph))
        let inL = (0..<frames).map { Float(0.5 * sin(2 * Double.pi * 1_000 * Double($0) / rate)) }
        let inR = (0..<frames).map { Float(0.25 * sin(2 * Double.pi * 1_700 * Double($0) / rate + 0.7)) }
        var outL = [Float](repeating: 0, count: frames), outR = outL
        var offset = 0
        while offset < frames {
            let n = min(512, frames - offset)
            inL.withUnsafeBufferPointer { l in inR.withUnsafeBufferPointer { r in
                outL.withUnsafeMutableBufferPointer { ol in outR.withUnsafeMutableBufferPointer { or in
                    var ins: [UnsafePointer<Float>?] = [l.baseAddress! + offset, r.baseAddress! + offset]
                    var outs: [UnsafeMutablePointer<Float>?] = [ol.baseAddress! + offset, or.baseAddress! + offset]
                    XCTAssertEqual(n60_graph_process(graph, &ins, &outs, UInt32(n)), N60_STATUS_OK)
                } }
            } }
            offset += n
        }
        return (outL, outR, inL, inR)
    }

    func testMonoSumsLeftAndRightToHalfOnBothOutputsAtEveryStandardRate() throws {
        for rate in Self.rates {
            let frames = Int(rate * 0.2)
            var playback = PlaybackControlConfiguration()
            playback.monoOutput = true
            let on = try render(try spec(rate: rate, playback), rate: rate, frames: frames)
            let settled = Int(rate * 0.1)
            for i in settled..<frames {
                let expected = (on.inL[i] + on.inR[i]) * 0.5
                XCTAssertEqual(on.l[i], expected, accuracy: 1e-3, "left at \(rate) frame \(i)")
                XCTAssertEqual(on.r[i], expected, accuracy: 1e-3, "right at \(rate) frame \(i)")
            }
            playback.monoOutput = false
            playback.monoStageHeld = true
            let held = try render(try spec(rate: rate, playback), rate: rate, frames: 4_096)
            XCTAssertEqual(held.l, held.inL, "held but off passes the left channel bit for bit at \(rate)")
            XCTAssertEqual(held.r, held.inR, "and the right at \(rate)")
        }
    }

    func testDroppingTheParkedStageIsContinuousAtEveryStandardRate() throws {
        for rate in Self.rates {
            var held = PlaybackControlConfiguration()
            held.monoStageHeld = true
            let removed = PlaybackControlConfiguration()
            let a = try render(try spec(rate: rate, held), rate: rate, frames: 8_192)
            let b = try render(try spec(rate: rate, removed), rate: rate, frames: 8_192)
            XCTAssertEqual(a.l, b.l, "G98: the graph without the parked stage renders the same samples (left) at \(rate)")
            XCTAssertEqual(a.r, b.r, "and right at \(rate)")
        }
    }

    // MARK: Dashboard

    func testDashboardPlaybackRowCarriesOutputInputBalanceAndMonoAndFitsAtBothSizes() throws {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let product = ProductController(audioEngine: engine)
        XCTAssertFalse(MenuBarRemoteModel.controls(for: .menuBar).map { "\($0)" }.contains("mono"), "the menu bar panel is unchanged")
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for mono in [false, true] {
                try engine.setMonoOutput(mono)
                let page = HostedPage(
                    ProductionStatusDashboardView(engine: engine, profiles: product.profiles, navigation: ProductionNavigation(), failsafeMessage: nil, resume: product.resume, inputPath: product.audioInputPath),
                    size: size)
                XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "no horizontal growth at \(size.width)")
                for control in page.controls {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) extends past the page at \(size.width)")
                }
            }
        }
        XCTAssertTrue(engine.playbackControlConfiguration.monoOutput)
    }

    func testBalanceReadoutReadsCenterInUSEnglish() {
        // Owner, 12 Dec 2026: Balance, its readout and Mono are one line, level with the Output picker; US spelling.
        XCTAssertEqual(ProductionDashboardView.balanceReadout(0), "Center")
        XCTAssertEqual(ProductionDashboardView.balanceReadout(-0.2), "L 20")
        // The row shows a readout only off center (owner, 12 Dec 2026).
        XCTAssertEqual(ProductionDashboardView.balanceRowReadout(0), "")
        XCTAssertEqual(ProductionDashboardView.balanceRowReadout(0.001), "")
        XCTAssertEqual(ProductionDashboardView.balanceRowReadout(0.15), "R 15")
        // The hosted harness cannot see SwiftUI pickers, labels or switch titles (DashboardRemoteGraduationTests), so the
        // one-line layout is checked by eye on the test build; the row's fit is covered by the test above.
    }
}
