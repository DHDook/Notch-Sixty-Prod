import SwiftUI
import XCTest
@testable import NotchSixty

/// A canned engine for the Signal path page: a snapshot to read and a live value to poll.
@MainActor
final class FakeSignalPathSource: SignalPathSource {
    var health: [OutputGroupDeviceHealth] = []
    func deviceHealth() -> [OutputGroupDeviceHealth] { health }
    var running = true
    var snap: SignalPathSnapshot?
    var liveValue: SignalPathLive?
    private(set) var began = 0
    private(set) var ended = 0

    init(_ snap: SignalPathSnapshot?) { self.snap = snap }
    var isRunning: Bool { running }
    func snapshot() -> SignalPathSnapshot? { snap }
    func beginLive() { began += 1 }
    func endLive() { ended += 1 }
    func live() -> SignalPathLive? { liveValue }
}

enum SignalPathFixtures {
    static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    static let int24 = OutputStreamFormat(firstChannel: 0, channelCount: 2, bitsPerChannel: 24, isSignedInteger: true, isFloat: false)
    static let int16 = OutputStreamFormat(firstChannel: 0, channelCount: 2, bitsPerChannel: 16, isSignedInteger: true, isFloat: false)

    static func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, mask: UInt64 = 0, capacity: UInt32 = 0,
                      params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: 0, laneMask: mask, capacityFrames: capacity, params: params)
    }

    /// Stereo: a neutral chain with a linear-phase FIR (group delay 63) and the hard limit.
    static func stereo(_ rate: Double) -> UnifiedGraphSpec {
        var fir = [Float](repeating: 0, count: 64)
        fir[63] = 1
        return UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [
            stage(N60_STAGE_SANITISE, id: 1),
            stage(N60_STAGE_METER_IN, id: 2),
            stage(N60_STAGE_GAIN, id: 3, params: [1]),
            stage(N60_STAGE_FIR, id: 4, laneA: 0, mask: 3, capacity: 63, params: fir),
            stage(N60_STAGE_METER_OUT, id: 5),
            stage(N60_STAGE_PROTECTION, id: 6, params: UnifiedGraphOutputProtection.hardLimitParameters),
            stage(N60_STAGE_FINAL_METER, id: 7),
        ], denoiserPark: nil)
    }

    /// 5.1 with a subwoofer on lane 3: a gain, and a 480-sample delay on the sub only.
    static func fivePointOne(_ rate: Double) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 6, outputChannels: 6, stages: [
            stage(N60_STAGE_SANITISE, id: 1),
            stage(N60_STAGE_GAIN, id: 2, params: [0.5]),
            stage(N60_STAGE_DELAY, id: 3, laneA: 3, capacity: 1_024, params: [480]),
            stage(N60_STAGE_PROTECTION, id: 4, params: UnifiedGraphOutputProtection.hardLimitParameters),
            stage(N60_STAGE_FINAL_METER, id: 5),
        ], denoiserPark: nil)
    }

    static func snapshot(
        _ spec: UnifiedGraphSpec, format: OutputStreamFormat? = int24, rack: SignalPathRack? = nil,
        satellites: [SignalPathSatelliteRow] = [], buffer: Double? = 0.005, device: Double? = 0.012
    ) -> SignalPathSnapshot {
        SignalPathSnapshot(
            spec: spec, laneLabels: (0..<Int(spec.outputChannels)).map { "Output \($0 + 1)" }, outputFormat: format, rack: rack,
            satellites: satellites, bufferSeconds: buffer, deviceSeconds: device)
    }

    static func report(_ uid: String, state: UInt32) -> SatelliteReport {
        SatelliteReport(
            uid: uid, state: .running, addedLatencySeconds: 0.003, followerState: state, ratioPpm: 12.5, underruns: 0, overruns: 0,
            lockCount: 1)
    }
}

/// E31 S2: the Signal path page, hosted against a fake engine. The harness reads AppKit controls only (the E33 G107 limit), so
/// the text of each row is read from the model the page filled, through `SignalPathRowText`, the functions the page itself calls.
@MainActor
final class SignalPathViewTests: XCTestCase {
    private func filled(_ snapshot: SignalPathSnapshot, live: SignalPathLive? = nil) async -> (SignalPathPageModel, FakeSignalPathSource) {
        let source = FakeSignalPathSource(snapshot)
        source.liveValue = live
        let model = SignalPathPageModel(source: source)
        await model.pollOnce()
        return (model, source)
    }

    func testStereoRowsFollowTheSpecAndTotalsAddTheBufferAtEveryRate() async throws {
        for rate in SignalPathFixtures.rates {
            let spec = SignalPathFixtures.stereo(rate)
            let (page, _) = await filled(SignalPathFixtures.snapshot(spec))
            let model = try XCTUnwrap(page.model, "model at \(rate)")
            XCTAssertEqual(model.rows.dropLast().map(\.stageId), spec.stages.map(\.stageId))
            let fir = try XCTUnwrap(model.rows.first { $0.kind == N60_STAGE_FIR.rawValue })
            XCTAssertGreaterThan(fir.latencyFrames, 63, "the FIR row carries the linear-phase delay")
            let totals = try XCTUnwrap(page.totals)
            XCTAssertEqual(totals.graphFrames, model.graphLatencyFrames)
            XCTAssertEqual(totals.addedSeconds, Double(model.graphLatencyFrames) / rate + 0.005, accuracy: 1e-12)
            XCTAssertEqual(try XCTUnwrap(totals.toSpeakerSeconds), totals.addedSeconds + 0.012, accuracy: 1e-12)
            XCTAssertEqual(SignalPathRowText.latency(fir), "\(fir.latencyFrames) fr · " + SignalPathTotals.milliseconds(Double(fir.latencyFrames) / rate))
            XCTAssertTrue(totals.hint(virtualDriverInput: false).contains(totals.addedText))
        }
    }

    func testFivePointOneLanePickerShowsEachLanesOwnPath() async throws {
        let (page, _) = await filled(SignalPathFixtures.snapshot(SignalPathFixtures.fivePointOne(48_000)))
        XCTAssertEqual(page.laneLabels.count, 6)
        XCTAssertEqual(page.model?.lane, 0)
        XCTAssertEqual(page.model?.laneLatencyFrames, 0)
        page.lane = 3
        await page.pollOnce()
        XCTAssertEqual(page.model?.lane, 3)
        XCTAssertEqual(page.model?.laneLatencyFrames, 480, "the sub's delay is on its lane only")
        XCTAssertEqual(page.model?.graphLatencyFrames, 480)
        XCTAssertEqual(page.totals?.graphFrames, 480, "the total is the lane maximum")
        let delay = try XCTUnwrap(page.model?.rows.first { $0.kind == N60_STAGE_DELAY.rawValue })
        XCTAssertTrue(delay.onLane)
        page.lane = 0
        await page.pollOnce()
        XCTAssertFalse(try XCTUnwrap(page.model?.rows.first { $0.kind == N60_STAGE_DELAY.rawValue }).onLane)
    }

    func testTwoSatellitesShowPathLatencyOffsetAndTheLockLine() async throws {
        let reports = [
            SignalPathFixtures.report("SAT-A", state: N60_CLOCK_STATE_BYPASS), SignalPathFixtures.report("SAT-B", state: N60_CLOCK_STATE_LOCKED),
        ]
        let entries: [String: DeviceLatencyCompensation.Entry] = [
            "MASTER": .init(seconds: 0.004, measured: true), "SAT-A": .init(seconds: 0.010, measured: true),
            "SAT-B": .init(seconds: 0.013, measured: false),
        ]
        let rows = SignalPathSatelliteRow.rows(reports: reports, devices: [], masterUID: "MASTER", entries: entries)
        XCTAssertEqual(rows.map(\.uid), ["SAT-A", "SAT-B"])
        XCTAssertEqual(rows[0].offsetFromMasterSeconds, 0.006, accuracy: 1e-12)
        XCTAssertEqual(rows[1].offsetFromMasterSeconds, 0.009, accuracy: 1e-12)
        XCTAssertTrue(rows[0].lockLine.hasPrefix("Locked to"), rows[0].lockLine)
        XCTAssertTrue(rows[0].lockLine.hasSuffix("no resampling"))
        XCTAssertFalse(rows[0].resampling)
        XCTAssertTrue(rows[1].lockLine.contains("resampling +12.5 ppm"), rows[1].lockLine)
        XCTAssertTrue(rows[1].resampling)
        XCTAssertEqual(rows[1].latencyText, "13.0 ms (estimated)")
        let (page, _) = await filled(SignalPathFixtures.snapshot(SignalPathFixtures.stereo(48_000), satellites: rows))
        XCTAssertEqual(page.satellites, rows)
        XCTAssertFalse(page.verdict?.isBitExact ?? true, "a resampling satellite breaks bit-exact")
        XCTAssertTrue(page.verdict?.reasons.contains(.satelliteResampling) ?? false)
    }

    func testBitExactBadgeFollowsFormatAndLiveGainReduction() async throws {
        var spec = SignalPathFixtures.stereo(48_000)
        spec.stages.removeAll { $0.kind == N60_STAGE_FIR.rawValue }
        let (neutral, _) = await filled(SignalPathFixtures.snapshot(spec))
        XCTAssertEqual(neutral.verdict?.reasons, [], "a neutral chain on a 24-bit output is bit-exact")
        // Part (d): the limiter reduces this second.
        var live = SignalPathLive()
        live.reductionDB[N60_STAGE_PROTECTION.rawValue] = 1.5
        let (reducing, _) = await filled(SignalPathFixtures.snapshot(spec), live: live)
        XCTAssertEqual(reducing.verdict?.reasons, [.liveGainReduction("Protection")])
        XCTAssertEqual(reducing.verdict?.reasons.first?.text, "Protection is reducing the level right now")
        // A negligible reduction does not count.
        live.reductionDB[N60_STAGE_PROTECTION.rawValue] = 0.01
        let (idle, _) = await filled(SignalPathFixtures.snapshot(spec), live: live)
        XCTAssertEqual(idle.verdict?.isBitExact, true)
        let (sixteen, _) = await filled(SignalPathFixtures.snapshot(spec, format: SignalPathFixtures.int16))
        XCTAssertEqual(sixteen.verdict?.reasons, [.outputFormat("16-bit integer")])
    }

    func testLivePeaksAndReductionsReachTheRows() async throws {
        var live = SignalPathLive()
        live.peakDBFS[N60_STAGE_FINAL_METER.rawValue] = [-6.5, -7.25]
        live.reductionDB[N60_STAGE_PROTECTION.rawValue] = 2.25
        let (page, _) = await filled(SignalPathFixtures.snapshot(SignalPathFixtures.stereo(48_000)), live: live)
        let model = try XCTUnwrap(page.model)
        let final = try XCTUnwrap(model.rows.first { $0.kind == N60_STAGE_FINAL_METER.rawValue })
        XCTAssertEqual(SignalPathRowText.live(final, live: page.live, lane: 1), "peak -7.2 dBFS")
        let protection = try XCTUnwrap(model.rows.first { $0.kind == N60_STAGE_PROTECTION.rawValue })
        XCTAssertEqual(SignalPathRowText.live(protection, live: page.live, lane: 0), "−2.2 dB")
        let gain = try XCTUnwrap(model.rows.first { $0.kind == N60_STAGE_GAIN.rawValue })
        XCTAssertEqual(SignalPathRowText.live(gain, live: page.live, lane: 0), "")
    }

    func testRackRowAndLinearPhaseDelayAreInTheTotal() async throws {
        let rack = SignalPathRack(latencyFrames: 256, channelCount: 2)
        let spec = SignalPathFixtures.stereo(48_000)
        let (without, _) = await filled(SignalPathFixtures.snapshot(spec))
        let (with, _) = await filled(SignalPathFixtures.snapshot(spec, rack: rack))
        let row = try XCTUnwrap(with.model?.rows.first { $0.kind == N60_STAGE_EXTERNAL.rawValue })
        XCTAssertEqual(row.latencyFrames, 256)
        XCTAssertEqual(row.detail, "Declared latency 256 frames")
        XCTAssertEqual(row.name, "Audio Unit rack")
        XCTAssertEqual(with.totals?.rackFrames, 256)
        XCTAssertEqual(try XCTUnwrap(with.model?.graphLatencyFrames), try XCTUnwrap(without.model?.graphLatencyFrames) + 256)
        // The rack comes after the FIR (program EQ) and before the post-EQ meter's successors, in the spec's own order.
        let kinds = try XCTUnwrap(with.model).rows.compactMap(\.kind)
        XCTAssertLessThan(try XCTUnwrap(kinds.firstIndex(of: N60_STAGE_FIR.rawValue)), try XCTUnwrap(kinds.firstIndex(of: N60_STAGE_EXTERNAL.rawValue)))
        // A spec that already carries the rack stage is not given a second one.
        let carried = spec.insertingExternalRackStage(latencyFrames: 256)
        let (again, _) = await filled(SignalPathFixtures.snapshot(carried, rack: rack))
        XCTAssertEqual(again.model?.rows.filter { $0.kind == N60_STAGE_EXTERNAL.rawValue }.count, 1)
        XCTAssertEqual(again.model?.graphLatencyFrames, with.model?.graphLatencyFrames)
    }

    func testStoppedEngineShowsNoModelAndLiveDemandFollowsThePage() async throws {
        let source = FakeSignalPathSource(SignalPathFixtures.snapshot(SignalPathFixtures.stereo(48_000)))
        source.running = false
        let model = SignalPathPageModel(source: source)
        await model.pollOnce()
        XCTAssertNil(model.model)
        XCTAssertEqual(model.message, "Start processing to see the signal path.")
        let task = Task { await model.run() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(source.began, 1)
        task.cancel()
        _ = await task.value
        XCTAssertEqual(source.ended, 1, "the meter demand is released when the page goes away")
    }

    /// Screen fit (AGENTS.md section 13) at 1280x800 and 1920x1000 with a populated page (5.1 plus two satellites).
    func testPageFitsAtTheOwnerSizesWhenPopulated() async throws {
        let sat = [SignalPathFixtures.report("SAT-A", state: N60_CLOCK_STATE_BYPASS), SignalPathFixtures.report("SAT-B", state: N60_CLOCK_STATE_LOCKED)]
        let rows = SignalPathSatelliteRow.rows(reports: sat, devices: [], masterUID: "M", entries: [:])
        let snap = SignalPathFixtures.snapshot(SignalPathFixtures.fivePointOne(48_000), satellites: rows)
        // Loudest on the lane with the longest text, and over full scale.
        let live = SignalPathLive(peakDBFS: [N60_STAGE_FINAL_METER.rawValue: [-60, -60, -60, -60, -60, 3.25]])
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let snapshots = ConfigurationSnapshotService(
            engine: rig.engine, profiles: rig.profiles,
            store: ConfigurationSnapshotStore(url: rig.root.appendingPathComponent("fit-snapshots.json")))
        _ = snapshots.save(named: "Evening")
        _ = snapshots.save(named: String(repeating: "A long snapshot name ", count: 12))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let (page, _) = await filled(snap, live: live)
            let hosted = HostedPage(ProductionSignalPathView(model: page, snapshots: snapshots), size: size)
            hosted.settle()
            XCTAssertNotNil(hosted.field("Snapshot name"), "the snapshots card is on the page")
            let texts = hosted.selectableTexts
            XCTAssertTrue(texts.contains { $0.text == "-3.2 dB · Output 6" }, "the margin card is on the page: \(texts.map(\.text))")
            XCTAssertEqual(texts.filter { $0.text == "Not measured" }.count, 4, "this fixture has no other meter")
            for (text, view) in texts {
                let frame = view.convert(view.bounds, to: hosted.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(text) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(text) at \(size.width)")
            }
            for control in hosted.controls {
                let frame = control.view.convert(control.view.bounds, to: hosted.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) at \(size.width)")
            }
        }
    }

    /// S7 part 4: with the graduated flag switched off (`-NotchSixtyFeatures -e31.signal-path`) the app is as before: a page
    /// records no undo and the driver gets no delay. Runs in both flag modes.
    func testTheOffPathStillWorks() throws {
        let flags = FeatureFlags()
        defer { flags.resetOverrides() }
        flags.setEnabled(false, for: .signalPath)
        XCTAssertFalse(flags.isEnabled(.signalPath))
        XCTAssertFalse(ProductionSection.sidebarGroups(signalPath: false).flatMap(\.sections).contains(.signalPath))
        XCTAssertNil(LipSyncLatencySource.make(totals: { XCTFail("not read"); return nil })())
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = HostedPage(
            ProductionSpeakersView(engine: rig.engine, profiles: rig.profiles), size: CGSize(width: 1_280, height: 2_400))
        try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingConfiguration(
            enabled: false, speakers: [RoutedSpeaker(name: "Alpha", source: RoutingSource(kind: .program, index: 0), ways: [
                RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: 0))])]))
        page.settle()
        XCTAssertNotEqual(page.window.undoManager?.canUndo, true)
    }
}
