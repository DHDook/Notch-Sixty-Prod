import CoreAudio
import XCTest
@testable import NotchSixty

/// E19 S12c-sub (graph ABI v51): the probe feed stage in the graph. The spec places `N60_STAGE_PROBE_FEED` directly before the
/// MIMO stage with the group words of the stage's sources; the sweep enters at the stage input, so every source (mains, subs,
/// routed speakers) plays alone through the plant the design models; a posted cue never rebuilds; and the production capturer
/// recovers each source's plant from a synthetic room through the real engine seam, with an unknown offset and clock drift.
/// The core arithmetic (groups, solo, cue, silence, refusals) is in `core/tests/test_probe_feed.cpp`.
@MainActor
final class MIMOProbeFeedGraphTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    // MARK: Fixtures

    private func filters(rate: Double, sources: Int, taps: Int = 16) throws -> MIMOTreatmentFilterSet {
        let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
        return MIMOTreatmentFilterSet(
            sampleRate: rate, lowRateHz: low.lowRateHz, decimation: low.decimation, sourceCount: sources, tapCount: taps,
            tauSeconds: 0.015, taps: [Float](repeating: 0, count: sources * sources * taps), solved: [], gridLowHz: 0, gridBins: 0)
    }

    private func sweepSettings(rate: Double, seconds: Double = 0.6) -> SignalGeneratorSettings {
        var s = SignalGeneratorSettings()
        s.kind = .sweep
        s.lowHz = 20
        s.highHz = min(2_000, 0.45 * rate)
        s.periodFrames = Int(seconds * rate)
        s.muteOtherAudio = true
        return s
    }

    private func feedParams(_ s: SignalGeneratorSettings, rate: Double, solo: Int = 0, cue: Int = 0, active: Bool = true) throws -> [Float] {
        try XCTUnwrap(s.cuedStageParams(active: active, sampleRate: rate, solo: solo, cue: cue))
    }

    /// Two mains and two subs behind bass management: the unrouted stage's sources are lanes 0 to 3.
    private func unroutedConfiguration(rate: Double) throws -> UnifiedGraphConfiguration {
        var config = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        config.bassManagement = UnifiedGraphBassManagement(
            lfeLane: nil, subwoofers: [UnifiedGraphSubwoofer(), UnifiedGraphSubwoofer()])
        config.outputProtection = UnifiedGraphOutputProtection()
        config.mimo = try UnifiedGraphMIMOStage(filters: filters(rate: rate, sources: 4), sourceLanes: [0, 1, 2, 3])
        return config
    }

    private func ep(_ channel: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "DEV", channelIndex: channel) }
    private func way(_ name: String, _ channel: UInt32, high: CrossoverCore.FilterSpec? = nil, low: CrossoverCore.FilterSpec? = nil) -> RoutedWay {
        var w = RoutedWay(endpoint: ep(channel))
        w.name = name
        w.highPass = high
        w.lowPass = low
        return w
    }
    private func lr(_ hz: Double) -> CrossoverCore.FilterSpec { .init(family: .linkwitzRiley, order: 4, cornerHz: hz) }

    /// Two bi-amped mains: outputs 0 and 1 are speaker L's two in-band ways, 2 and 3 speaker R's.
    private func routedConfiguration(rate: Double) throws -> UnifiedGraphConfiguration {
        var left = RoutedSpeaker(source: .program(0), ways: [way("L low", 0, low: lr(300)), way("L mid", 1, high: lr(300))])
        left.name = "Left"
        var right = RoutedSpeaker(source: .program(1), ways: [way("R low", 2, low: lr(300)), way("R mid", 3, high: lr(300))])
        right.name = "Right"
        var base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        base.outputProtection = UnifiedGraphOutputProtection()
        var config = try SpeakerRoutingCompiler.compile(SpeakerRoutingConfiguration(speakers: [left, right]), onto: base)
        config.mimo = try UnifiedGraphMIMOStage(
            filters: filters(rate: rate, sources: 2),
            routed: .init(firstOutputLane: 2, outputCount: 4, inputPositions: [0, 2], injectionPositions: [[0, 1], [2, 3]]))
        return config
    }

    private func render(_ host: UnifiedGraphHost, frames: Int, level: Float = 0.1, rate: Double) throws -> [[Float]] {
        var out = [[Float]](repeating: [], count: Int(host.outputChannels))
        var done = 0
        while done < frames {
            let n = min(4_096, frames - done)
            var input = [[Float]](repeating: [Float](repeating: 0, count: n), count: Int(host.inputChannels))
            for lane in input.indices {
                for i in 0..<n { input[lane][i] = level * Float(sin(2 * Double.pi * (110 + 55 * Double(lane)) * Double(done + i) / rate)) }
            }
            let block = try host.processOffline(input: input, frames: n)
            for lane in out.indices { out[lane] += block[lane] }
            done += n
        }
        return out
    }

    // MARK: Spec

    func testTheFeedSitsDirectlyBeforeTheStageWithTheSourceGroupsAtEveryRate() throws {
        for rate in rates {
            let sweep = try feedParams(sweepSettings(rate: rate), rate: rate)
            for routed in [false, true] {
                var config = routed ? try routedConfiguration(rate: rate) : try unroutedConfiguration(rate: rate)
                let plain = try config.makeSpec()
                XCTAssertFalse(plain.stages.contains { $0.kind == N60_STAGE_PROBE_FEED.rawValue }, "flag off or not installed: no feed (\(rate))")
                config.probeFeedParams = sweep
                let spec = try config.makeSpec()
                let feedIndex = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_PROBE_FEED.rawValue }, "\(rate)")
                let stage = spec.stages[feedIndex + 1]
                XCTAssertEqual(stage.kind, routed ? N60_STAGE_MIMO_ROUTED.rawValue : N60_STAGE_MIMO.rawValue)
                let feed = spec.stages[feedIndex]
                XCTAssertEqual(feed.laneMask, stage.laneMask, "same lanes as the stage")
                XCTAssertEqual(feed.laneA, 0)
                XCTAssertEqual(Array(feed.params.prefix(13)), sweep)
                XCTAssertEqual(Array(feed.params.dropFirst(13)), routed ? [1, 1, 2, 2] : [1, 2, 3, 4], "groups, rate \(rate)")
                XCTAssertEqual(spec.stages.count, plain.stages.count + 1)
            }
            var bare = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
            bare.probeFeedParams = sweep
            XCTAssertThrowsError(try bare.makeSpec(), "a feed needs a stage")
            var short = try unroutedConfiguration(rate: rate)
            short.probeFeedParams = Array(sweep.prefix(11))
            XCTAssertThrowsError(try short.makeSpec(), "an 11-value block is not a cued sweep")
        }
    }

    func testTheArmFingerprintIgnoresTheFeedAndTheGroupsFollowTheRoutedLayout() throws {
        let rate = 48_000.0
        var config = try unroutedConfiguration(rate: rate)
        let before = MIMOGraphTreatment.chainDigest(of: config)
        config.probeFeedParams = try feedParams(sweepSettings(rate: rate), rate: rate, solo: 2, cue: 3)
        XCTAssertEqual(MIMOGraphTreatment.chainDigest(of: config), before, "the probe is not part of what an arm binds")
        config.generatorParams = try feedParams(sweepSettings(rate: rate), rate: rate)
        XCTAssertEqual(MIMOGraphTreatment.chainDigest(of: config), before, "nor is the v48 generator")
        let stage = try UnifiedGraphMIMOStage(
            filters: filters(rate: rate, sources: 3),
            routed: .init(firstOutputLane: 2, outputCount: 6, inputPositions: [0, 2, 4], injectionPositions: [[0, 1], [2], [4, 5]]))
        XCTAssertEqual(stage.probeFeedGroups, [1, 1, 2, 0, 3, 3])
        let tweeter = try UnifiedGraphMIMOStage(
            filters: filters(rate: rate, sources: 2),
            routed: .init(firstOutputLane: 2, outputCount: 6, inputPositions: [0, 3], injectionPositions: [[0], [3]]))
        XCTAssertEqual(tweeter.probeFeedGroups, [1, 0, 0, 2, 0, 0], "out-of-band ways stay silent")
    }

    // MARK: Graph

    func testEachSourcePlaysAloneThroughTheGraphAndNeverRebuildsAtEveryRate() throws {
        for rate in rates {
            for routed in [false, true] {
                var config = routed ? try routedConfiguration(rate: rate) : try unroutedConfiguration(rate: rate)
                let settings = sweepSettings(rate: rate)
                config.probeFeedParams = try feedParams(settings, rate: rate)
                let installed = try config.makeSpec()
                let host = try UnifiedGraphHost(spec: installed)
                defer { host.release() }
                let stageSpec = try XCTUnwrap(installed.stages.first { $0.kind == N60_STAGE_MIMO.rawValue || $0.kind == N60_STAGE_MIMO_ROUTED.rawValue })
                let mask = (0..<64).filter { stageSpec.laneMask & (UInt64(1) << UInt64($0)) != 0 }
                let groups = routed ? [1, 1, 2, 2] : [1, 2, 3, 4]
                let latency = Int(try XCTUnwrap(config.mimo).latencyFrames)
                // A cue is held until the running sweep ends, so each solo renders the whole sweep (0.6 s) and the 100 ms ramps.
                let frames = latency + Int(0.9 * rate)

                // Active, no cue: exact silence on every lane of the stage, programme or not, once the 100 ms ramp has run.
                _ = try render(host, frames: Int(0.15 * rate), rate: rate)
                let idle = try render(host, frames: 4_096, rate: rate)
                // The low-rate filters ring down from the programme (below -180 dBFS after the ramp): silence to 1e-9.
                for lane in mask { XCTAssertLessThan(idle[lane].map(abs).max() ?? 1, 1e-9, "idle lane \(lane), rate \(rate)") }

                var perSource: [[[Float]]] = []
                for solo in 1...groups.max()! {
                    var cued = config
                    cued.probeFeedParams = try feedParams(settings, rate: rate, solo: solo, cue: solo)
                    guard case .posted = try host.applyPostOnly(try cued.makeSpec()) else { return XCTFail("a cue is a post") }
                    let out = try render(host, frames: frames, rate: rate)
                    for (position, lane) in mask.enumerated() {
                        let peak = out[lane].map(abs).max() ?? 0
                        if groups[position] == solo {
                            XCTAssertGreaterThan(peak, 1e-3, "solo \(solo) plays on lane \(lane) (routed \(routed), \(rate))")
                        } else {
                            XCTAssertLessThan(peak, 1e-9, "solo \(solo): lane \(lane) is silent (routed \(routed), \(rate))")
                        }
                    }
                    perSource.append(out)
                }
                // Solo 0 plays every grouped lane; each lane carries the same sweep it carried alone.
                var all = config
                all.probeFeedParams = try feedParams(settings, rate: rate, solo: 0, cue: 10)
                guard case .posted = try host.applyPostOnly(try all.makeSpec()) else { return XCTFail("a cue is a post") }
                let together = try render(host, frames: frames, rate: rate)
                for (position, lane) in mask.enumerated() {
                    let alone = perSource[groups[position] - 1][lane]
                    var worst: Float = 0
                    for n in 0..<frames { worst = max(worst, abs(together[lane][n] - alone[n])) }
                    XCTAssertLessThan(worst, 1e-6, "lane \(lane) is independent of the other sources (routed \(routed), \(rate))")
                }
                // Removing the feed is a topology change: refused as a post, nothing changes.
                var removed = config
                removed.probeFeedParams = nil
                XCTAssertThrowsError(try host.applyPostOnly(try removed.makeSpec())) { XCTAssertEqual($0 as? UnifiedGraphError, .requiresRebuild) }
                XCTAssertEqual(try host.applyPostOnly(try all.makeSpec()), .unchanged, "the recorded spec is still the cued one")
                // A group word is topology: a different grouping is refused as a post as well.
                var regrouped = try all.makeSpec()
                if let index = regrouped.stages.firstIndex(where: { $0.kind == N60_STAGE_PROBE_FEED.rawValue }) {
                    regrouped.stages[index].params[13] = 2
                    XCTAssertThrowsError(try host.applyPostOnly(regrouped)) { XCTAssertEqual($0 as? UnifiedGraphError, .requiresRebuild) }
                }
            }
        }
    }

    func testTheCoreRefusesAFeedWhoseGroupsDisagreeWithTheStage() throws {
        let rate = 48_000.0
        var config = try routedConfiguration(rate: rate)
        config.probeFeedParams = try feedParams(sweepSettings(rate: rate), rate: rate)
        var spec = try config.makeSpec()
        let index = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_PROBE_FEED.rawValue })
        spec.stages[index].params[13] = 0  // the left speaker's first injection lane is no longer in its group
        XCTAssertThrowsError(try UnifiedGraphHost(spec: spec))
    }

    // MARK: Engine

    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    /// A running 5.1 session with bass management into one sub, and a stage on lanes 0, 1 (L, R) and 6 (the sub).
    private func makeEngine(rate: Double, stage: Bool = true) throws -> (AudioIOEngine, CoreAudioNChannelTransportSession) {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture", physicalChannelCount: 7,
            programPhysicalChannels: [5, 4, 3, N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED, 1, 0],
            subwooferPhysicalChannels: [6], subwooferCount: 1, bassManagementEnabled: true,
            speakerCalibrations: [:], subwooferCalibrations: [nil])
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bass)
        let descriptions = Self.labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        var configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bass))
        configuration.outputProtection = UnifiedGraphOutputProtection()
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        let engine = AudioIOEngine()
        try engine.replaceBassManagementConfiguration(bass)
        try engine.installTestingNChannelSession(session)
        if stage {
            try requireLaunchHardLimit()
            let mimo = try UnifiedGraphMIMOStage(filters: filters(rate: rate, sources: 3), sourceLanes: [0, 1, 6])
            engine.mimoGraphTreatment.stage(mimo)
            try session.applyMIMOStage(mimo)
        }
        return (engine, session)
    }

    func testTheEngineReportsEverySourceAddressableAndHostsTheFeedAtEveryRate() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e19.mimo-treatment off (no stage attaches), and off wins over a test override")
        for rate in rates {
            let (engine, session) = try makeEngine(rate: rate)
            defer { engine.removeTestingNChannelSession() }
            let sources = engine.probeSources()
            XCTAssertEqual(sources.map(\.source), [.speaker(.frontLeft), .speaker(.frontRight), .subwoofer(0)], "mains are addressable too (\(rate))")
            XCTAssertEqual(sources.map(\.group), [1, 2, 3])
            let host = try XCTUnwrap(session.unifiedGraphReadback)
            try engine.installProbeStimulus(sweepSettings(rate: rate))
            XCTAssertTrue(engine.probeStimulusInstalled)
            let installed = host.spec
            let feed = try XCTUnwrap(installed.stages.first { $0.kind == N60_STAGE_PROBE_FEED.rawValue })
            XCTAssertEqual(Array(feed.params.dropFirst(13)), [1, 2, 3])
            XCTAssertThrowsError(try engine.setLiveGenerator(sweepSettings(rate: rate))) {
                XCTAssertEqual($0 as? MIMOProbeFeedError, .generatorBusy)
            }
            XCTAssertThrowsError(try engine.installProbeStimulus(sweepSettings(rate: rate))) {
                XCTAssertEqual($0 as? MIMOProbeFeedError, .generatorBusy)
            }
            // A cue and a solo are posts: the topology is the installed one and the cue words moved.
            try engine.cueProbeStimulus(solo: 3)
            XCTAssertTrue(host.spec.hasSameTopology(as: installed))
            let cued = try XCTUnwrap(host.spec.stages.first { $0.kind == N60_STAGE_PROBE_FEED.rawValue })
            XCTAssertEqual(cued.params[11], 3)
            XCTAssertEqual(cued.params[12], 1)
            try engine.setProbeStimulusActive(false)
            XCTAssertEqual(try XCTUnwrap(host.spec.stages.first { $0.kind == N60_STAGE_PROBE_FEED.rawValue }).params[9], 0)
            try engine.setProbeStimulusActive(true)
            // The end: the feed goes only through the normal republish, and the generator slot is free again.
            try engine.removeProbeStimulus()
            XCTAssertFalse(engine.probeStimulusInstalled)
            XCTAssertFalse(host.spec.stages.contains { $0.kind == N60_STAGE_PROBE_FEED.rawValue })
            XCTAssertNoThrow(try engine.setLiveGenerator(nil))
        }
    }

    func testTheEngineRefusesTheFeedWithoutAStage() throws {
        let (engine, session) = try makeEngine(rate: 48_000, stage: false)
        defer { engine.removeTestingNChannelSession() }
        XCTAssertTrue(engine.probeSources().isEmpty)
        XCTAssertThrowsError(try engine.installProbeStimulus(sweepSettings(rate: 48_000))) {
            XCTAssertEqual($0 as? MIMOProbeFeedError, .noStage)
        }
        XCTAssertFalse(try XCTUnwrap(session.unifiedGraphReadback).spec.stages.contains { $0.kind == N60_STAGE_PROBE_FEED.rawValue })
        XCTAssertThrowsError(try engine.cueProbeStimulus(solo: 1)) { XCTAssertEqual($0 as? MIMOProbeFeedError, .notInstalled) }
    }

    // MARK: Capturer through the engine

    @MainActor
    private final class HostRecorder: ProbeMicrophoneRecording {
        let sampleRate: Double
        var samples: [Float] = []
        init(rate: Double) { sampleRate = rate }
        func begin() throws {}
        var overrunFrames: UInt64 = 0
        func finish() -> [Float] { samples }
    }

    private func room(rate: Double, flight: Double) -> n60_measure_room_params {
        var room = n60_measure_room_params()
        n60_measure_room_defaults(rate, &room)
        room.direct_delay_seconds = (flight * rate).rounded() / rate
        room.latency_seconds = 0.037
        room.drift_ppm = 100
        room.noise_dbfs = -90
        room.noise_seed = 3
        room.ir_seconds = 0.4
        room.mode_frequencies_hz = (55, 80, 110, 140)
        room.rt60_seconds = (0.5, 0.5, 0.5, 0.4, 0.4, 0.3, 0.3)
        return room
    }

    private func magnitudes(_ ir: [Float], rate: Double) -> [Double] {
        [25.0, 31.5, 40, 50, 63, 80, 100, 125, 160].map { fc in
            var acc = 0.0
            let steps = 7
            for k in 0..<steps {
                let f = fc * pow(2.0, (Double(k) / Double(steps - 1) - 0.5) / 3)
                var re = 0.0, im = 0.0
                let w = 2 * Double.pi * f / rate
                for (n, x) in ir.enumerated() { re += Double(x) * cos(w * Double(n)); im -= Double(x) * sin(w * Double(n)) }
                acc += re * re + im * im
            }
            return 10 * log10(acc / Double(steps))
        }
    }

    /// G58: with bass management on, each source's control capture (a sweep played alone through the real graph at the stage
    /// input, recorded in a synthetic room with an unknown offset and 100 ppm drift) matches that source's own plant within 0.1 dB
    /// per third octave from 25 to 160 Hz. Mains and the sub are measured the same way.
    func testEachSourcesControlCaptureMatchesItsPlantThroughTheRealGraphAtEveryRate() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e19.mimo-treatment off (no stage attaches), and off wins over a test override")
        for rate in rates {
            let (engine, session) = try makeEngine(rate: rate)
            defer { engine.removeTestingNChannelSession() }
            let host = try XCTUnwrap(session.unifiedGraphReadback)
            let stage = try XCTUnwrap(engine.mimoGraphTreatment.stage)
            let recorder = HostRecorder(rate: rate)
            let flights = [0.0123, 0.0211, 0.0302]
            var rendered = 0
            let capturer = MIMOTreatmentProbeCapturer(
                treatment: engine.mimoGraphTreatment, feed: engine, makeRecorder: { recorder },
                seatSweep: { RoomCorrectionSweepSettings(sampleRate: $0) },
                sleep: { [unowned engine] _ in
                    // The sleep after a cue is where the recording happens: run the graph and record the soloed lane in its room.
                    guard let probe = engine.liveGenerator?.probe, probe.cue > rendered else { return }
                    rendered = probe.cue
                    let source = probe.solo - 1
                    let seconds = MIMOTreatmentProbeCapturer.sweepSeconds(sourceCount: 3) ?? 5
                    let frames = Int(stage.latencyFrames) + Int((seconds + 1.0) * rate)
                    let lane = try self.render(host, frames: frames, level: 0, rate: rate)[stage.sourceLanes[source]]  // programme is muted by the stopped-programme path in production
                    var params = self.room(rate: rate, flight: flights[source])
                    var length: UInt64 = 0
                    _ = n60_measure_room_capture_length(&params, UInt64(lane.count), &length)
                    var out = [Float](repeating: 0, count: Int(length))
                    var produced: UInt64 = 0
                    _ = n60_measure_room_capture(&params, lane, UInt64(lane.count), &out, length, &produced)
                    recorder.samples = out
                })
            try capturer.setProgrammeStopped(true)
            XCTAssertTrue(engine.mimoGraphTreatment.probeProgrammeMuted)
            // Live audio runs between the install and the first cue, so the feed's 100 ms mix ramp has finished by then.
            _ = try render(host, frames: Int(0.2 * rate), level: 0, rate: rate)
            let result = try await capturer.capture(seatID: UUID(), treated: false)
            XCTAssertEqual(result.map(\.source), [.speaker(.frontLeft), .speaker(.frontRight), .subwoofer(0)], "\(rate)")
            for (index, measurement) in result.enumerated() {
                var params = room(rate: rate, flight: flights[index])
                var length: UInt64 = 0
                XCTAssertEqual(n60_measure_room_ir_length(&params, &length), N60_MEASURE_OK)
                var reference = [Float](repeating: 0, count: Int(length))
                XCTAssertEqual(n60_measure_room_ir(&params, &reference, length, &length), N60_MEASURE_OK)
                let got = magnitudes(measurement.channel.impulseResponse, rate: rate)
                let want = magnitudes(reference, rate: rate)
                for (band, pair) in zip(got, want).enumerated() {
                    XCTAssertEqual(pair.0, pair.1, accuracy: band == 0 ? 0.2 : 0.1, "\(rate) Hz source \(index) band \(band)")
                }
            }
            try capturer.setProgrammeStopped(false)
            XCTAssertFalse(engine.probeStimulusInstalled)
            XCTAssertFalse(host.spec.stages.contains { $0.kind == N60_STAGE_PROBE_FEED.rawValue })
        }
    }

    // MARK: Routed engine fixture and the armed stage (E19 S12c-ui-c: G59, G60, G62)

    /// A running routed session: two bi-amped mains (Left on outputs 0 and 1, Right on 2 and 3, 300 Hz LR4), a routed stage on
    /// the four way outputs (source k is `routing.speakers[k]`).
    /// The engine republishes with the process-wide output protection policy, and a MIMO stage needs its hard limit. Say so
    /// plainly instead of failing later with `specRejected` when something left the policy off (E23 G72).
    private func requireLaunchHardLimit() throws {
        _ = try XCTUnwrap(UnifiedGraphOutputProtection.current(),
                          "output protection is off in this process: the launch policy was not restored by an earlier test")
    }

    private func makeRoutedEngine(rate: Double) throws -> (AudioIOEngine, CoreAudioNChannelTransportSession) {
        try requireLaunchHardLimit()
        var left = RoutedSpeaker(source: .program(0), ways: [way("L low", 0, low: lr(300)), way("L mid", 1, high: lr(300))])
        left.name = "Left"
        var right = RoutedSpeaker(source: .program(1), ways: [way("R low", 2, low: lr(300)), way("R mid", 3, high: lr(300))])
        right.name = "Right"
        let routing = SpeakerRoutingConfiguration(speakers: [left, right])
        let device = AudioOutputDevice(
            deviceID: 78, uid: "DEV", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: [device], sampleRate: rate, selectedOutputUID: "DEV", bassManagementEnabled: false)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration())
        let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let engine = AudioIOEngine()
        engine.transport.setSpeakerRoutingConfiguration(routing)
        var configuration = try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: plan, sampleRate: rate, inputs: engine.currentLiveGraphInputs)
        configuration.outputProtection = UnifiedGraphOutputProtection()
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        try engine.installTestingNChannelSession(session)
        let mimo = try UnifiedGraphMIMOStage(
            filters: filters(rate: rate, sources: 2),
            routed: .init(firstOutputLane: 2, outputCount: 4, inputPositions: [0, 2], injectionPositions: [[0, 1], [2, 3]]))
        engine.mimoGraphTreatment.stage(mimo)
        try session.applyMIMOStage(mimo)
        return (engine, session)
    }

    private func dbAtBand(_ x: [Float], rate: Double, hz: Double) -> Double {
        var acc = 0.0
        let steps = 7
        for k in 0..<steps {
            let f = hz * pow(2.0, (Double(k) / Double(steps - 1) - 0.5) / 3)
            var re = 0.0, im = 0.0
            let w = 2 * Double.pi * f / rate
            for (n, v) in x.enumerated() { re += Double(v) * cos(w * Double(n)); im -= Double(v) * sin(w * Double(n)) }
            acc += re * re + im * im
        }
        return 10 * log10(max(acc / Double(steps), 1e-30))
    }

    /// G62 and G59: the routed engine reports each speaker as one addressable source, hosts the feed, and a routed solo plays only
    /// that speaker's ways; the two ways of the soloed speaker differ by the offline crossover's own magnitude ratio per third octave.
    func testTheRoutedEngineProbesEachSpeakerAndTheWaysFollowTheOfflineCrossoverAtEveryRate() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e19.mimo-treatment off (no stage attaches), and off wins over a test override")
        for rate in rates {
            let (engine, session) = try makeRoutedEngine(rate: rate)
            defer { engine.removeTestingNChannelSession() }
            let sources = engine.probeSources()
            XCTAssertEqual(sources.map(\.source), [.speaker(.frontLeft), .speaker(.frontRight)], "\(rate)")
            XCTAssertEqual(sources.map(\.name), ["Left", "Right"])
            XCTAssertEqual(sources.map(\.group), [1, 2])
            let host = try XCTUnwrap(session.unifiedGraphReadback)
            try engine.installProbeStimulus(sweepSettings(rate: rate))
            let feed = try XCTUnwrap(host.spec.stages.first { $0.kind == N60_STAGE_PROBE_FEED.rawValue })
            XCTAssertEqual(Array(feed.params.dropFirst(13)), [1, 1, 2, 2], "\(rate)")
            let stageSpec = try XCTUnwrap(host.spec.stages.first { $0.kind == N60_STAGE_MIMO_ROUTED.rawValue })
            let mask = (0..<64).filter { stageSpec.laneMask & (UInt64(1) << UInt64($0)) != 0 }
            let latency = Int(try XCTUnwrap(engine.mimoGraphTreatment.stage).latencyFrames)
            _ = try render(host, frames: Int(0.2 * rate), level: 0, rate: rate)
            let installed = host.spec
            try engine.cueProbeStimulus(solo: 1)
            XCTAssertTrue(host.spec.hasSameTopology(as: installed), "a routed cue is a post")
            let out = try render(host, frames: latency + Int(0.9 * rate), level: 0, rate: rate)
            XCTAssertGreaterThan(out[mask[0]].map(abs).max() ?? 0, 1e-3, "Left's low way plays, \(rate)")
            XCTAssertGreaterThan(out[mask[1]].map(abs).max() ?? 0, 1e-3, "Left's mid way plays")
            XCTAssertLessThan(out[mask[2]].map(abs).max() ?? 1, 1e-9, "Right is silent")
            XCTAssertLessThan(out[mask[3]].map(abs).max() ?? 1, 1e-9, "Right is silent")
            // Offline reference: the two ways of one speaker carry the same sweep through LR4 low and high pass at 300 Hz.
            let low = try CrossoverCore.design(.init(family: .linkwitzRiley, order: 4, cornerHz: 300), highPass: false, sampleRate: rate)
            let high = try CrossoverCore.design(.init(family: .linkwitzRiley, order: 4, cornerHz: 300), highPass: true, sampleRate: rate)
            for hz in [100.0, 160, 250, 400, 630, 1_000] {
                let measured = dbAtBand(out[mask[0]], rate: rate, hz: hz) - dbAtBand(out[mask[1]], rate: rate, hz: hz)
                let expected = try low.magnitudeDB(atHz: hz) - high.magnitudeDB(atHz: hz)
                XCTAssertEqual(measured, expected, accuracy: 1.0, "way ratio at \(hz) Hz, \(rate)")
            }
            try engine.removeProbeStimulus()
        }
    }

    /// G60: on an armed engine (a permit through every gate and the user's Arm), a cue and a solo are posts: the arm survives
    /// every one, the stage word stays armed, and only the feed's own removal (a rebuild) disarms.
    func testAnArmedStageSurvivesCuesThroughThePermitGatesOnTheEngineAtEveryRate() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e19.mimo-treatment off (no stage attaches), and off wins over a test override")
        for rate in rates {
            for routed in [false, true] {
                let (engine, session) = routed ? try makeRoutedEngine(rate: rate) : try makeEngine(rate: rate)
                defer { engine.removeTestingNChannelSession() }
                let treatment = engine.mimoGraphTreatment
                treatment.publish = { _ in }
                treatment.settle = {}
                let host = try XCTUnwrap(session.unifiedGraphReadback)
                try engine.installProbeStimulus(sweepSettings(rate: rate))
                engine.startMIMOPoll()
                defer { engine.stopMIMOPoll() }
                let context = engine.mimoTreatmentContext()
                let stage = try XCTUnwrap(treatment.stage)
                treatment.setPermit(.init(fingerprint: treatment.currentFingerprint(stage, context)))
                try await engine.requestMIMOTreatmentArm()
                XCTAssertTrue(treatment.isArmed, "armed through the permit gates, routed \(routed), \(rate)")
                let installed = host.spec
                for solo in [1, 2, 0] {
                    try engine.cueProbeStimulus(solo: solo)
                    XCTAssertTrue(host.spec.hasSameTopology(as: installed), "a cue is a post")
                    XCTAssertTrue(treatment.isArmed, "a cue never disarms: solo \(solo), routed \(routed), \(rate)")
                    XCTAssertEqual(treatment.stage?.armed, true)
                }
                try engine.setProbeStimulusActive(false)
                XCTAssertTrue(treatment.isArmed, "ending the sweep is a post too")
                // A rebuild (installing a second generator, or removing the feed) is refused or disarms; never a silent live change.
                XCTAssertThrowsError(try engine.installProbeStimulus(sweepSettings(rate: rate)))
                try engine.removeProbeStimulus()
                XCTAssertFalse(treatment.isArmed, "removing the feed rebuilds the graph and disarms")
            }
        }
    }
}
