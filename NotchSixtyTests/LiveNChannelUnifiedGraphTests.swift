import CoreAudio
import XCTest
@testable import NotchSixty

/// E6 S8b2b / E23 K1b: the live N-channel bridge renders through libn60core only. Its output (lanes, bass management,
/// 1 to 8 subs) must equal the same graph rendered offline and mapped to the physical channels, at every standard rate,
/// and a bridge with no graph writes silence and counts the failure.
private final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}

final class LiveNChannelUnifiedGraphTests: XCTestCase {
    private static let standardSampleRates: [Double] = [
        44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000
    ]
    private static let block = 480
    private static let blocks = 24
    // Canonical 5.1 order: FL FR C LFE SL SR, delivered by the tap in the same order.
    private static let streamLabels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    private func plan(
        subs: Int,
        bass: Bool,
        speakers: [OutputProgramRole: SemanticSpeakerCalibration] = [:],
        subCalibrations: [PhysicalSubwooferCalibration?] = []
    ) -> LiveNChannelOutputRoutePlan {
        LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne,
            orderedDeviceUIDs: ["interface"],
            referenceDeviceUID: "interface",
            physicalChannelCount: UInt32(6 + subs),
            // With bass management the LFE lane has no physical output (it feeds the subs).
            programPhysicalChannels: [5, 4, 3, bass ? N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED : 2, 1, 0],
            subwooferPhysicalChannels: (0..<subs).map { UInt32(6 + $0) },
            subwooferCount: UInt32(subs),
            bassManagementEnabled: bass,
            speakerCalibrations: speakers,
            subwooferCalibrations: subCalibrations.isEmpty
                ? [PhysicalSubwooferCalibration?](repeating: nil, count: subs) : subCalibrations
        )
    }

    private func bridge(
        plan: LiveNChannelOutputRoutePlan,
        sampleRate: Double,
        bassConfiguration: BassManagementConfiguration,
        useGraph: Bool,
        host: inout UnifiedGraphHost?
    ) throws -> UnsafeMutablePointer<N60LiveNChannelBridge> {
        let graph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: sampleRate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: bassConfiguration
        )
        let descriptions = Self.streamLabels.map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), graph.programLayout, &inputMap)
        })
        let created = try XCTUnwrap(N60LiveNChannelBridgeCreate(16_384, inputMap, graph, 0, 1))
        if useGraph {
            var configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
                routePlan: plan, sampleRate: sampleRate, gainConfiguration: DSPGainConfiguration(),
                bassManagementConfiguration: bassConfiguration
            ))
            configuration.maxBlockFrames = 4_096
            let newHost = try UnifiedGraphHost(spec: try configuration.makeSpec())
            let raw = try XCTUnwrap(newHost.rawGraph)
            XCTAssertTrue(N60LiveNChannelBridgeAttachGraph(
                created, raw,
                UInt32(configuration.channelCount), configuration.maxBlockFrames
            ))
            host = newHost
        }
        return created
    }

    private static func sample(_ channel: Int, _ index: Int, _ sampleRate: Double) -> Float {
        // A different mix of a bass tone (inside the crossover) and a mid tone per channel.
        let t = Double(index) / sampleRate
        let bass = sin(2 * .pi * (45 + 7 * Double(channel)) * t)
        let mid = sin(2 * .pi * (700 + 130 * Double(channel)) * t)
        return Float(0.08 * bass + 0.06 * mid)
    }

    private static func run(
        _ bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, sampleRate: Double, physical: Int
    ) -> [[Float]] {
        var output = [[Float]](repeating: [], count: physical)
        var position = 0
        for _ in 0..<Self.blocks {
            var input = [Float](repeating: 0, count: Self.block * 6)
            for frame in 0..<Self.block {
                for channel in 0..<6 { input[frame * 6 + channel] = sample(channel, position + frame, sampleRate) }
            }
            position += Self.block
            var timestamp = AudioTimeStamp()
            input.withUnsafeMutableBufferPointer { buffer in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 6,
                        mDataByteSize: UInt32(buffer.count * 4),
                        mData: UnsafeMutableRawPointer(buffer.baseAddress)
                    )
                )
                var unused = AudioBufferList()
                _ = N60LiveNChannelCaptureIOProc(
                    0, &timestamp, &list, &timestamp, &unused, &timestamp, UnsafeMutableRawPointer(bridge))
            }
            var rendered = [Float](repeating: 0, count: Self.block * physical)
            rendered.withUnsafeMutableBufferPointer { buffer in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(physical),
                        mDataByteSize: UInt32(buffer.count * 4),
                        mData: UnsafeMutableRawPointer(buffer.baseAddress)
                    )
                )
                var unused = AudioBufferList()
                _ = N60LiveNChannelOutputIOProc(
                    0, &timestamp, &unused, &timestamp, &list, &timestamp, UnsafeMutableRawPointer(bridge))
            }
            for frame in 0..<Self.block {
                for channel in 0..<physical { output[channel].append(rendered[frame * physical + channel]) }
            }
        }
        return output
    }

    /// The graph rendered offline (blocks of `block` frames, the same input the bridge is fed) and mapped to the plan's
    /// physical channels: program lane i to `programPhysicalChannels[i]`, sub lane j to `subwooferPhysicalChannels[j]`.
    private func offlineExpected(
        plan: LiveNChannelOutputRoutePlan, sampleRate: Double, bass: BassManagementConfiguration
    ) throws -> [[Float]] {
        var configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: sampleRate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: bass))
        configuration.maxBlockFrames = 4_096
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        let lanes = Int(host.inputChannels)
        let physical = Int(plan.physicalChannelCount)
        var output = [[Float]](repeating: [], count: physical)
        var position = 0
        for _ in 0..<Self.blocks {
            var input = [[Float]](repeating: [Float](repeating: 0, count: Self.block), count: lanes)
            for lane in 0..<6 { for frame in 0..<Self.block { input[lane][frame] = Self.sample(lane, position + frame, sampleRate) } }
            position += Self.block
            let rendered = try host.processOffline(input: input, frames: Self.block)
            for channel in 0..<physical { output[channel] += [Float](repeating: 0, count: Self.block) }
            let base = output[0].count - Self.block
            for (program, target) in plan.programPhysicalChannels.enumerated()
                where target != N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED {
                for frame in 0..<Self.block { output[Int(target)][base + frame] = rendered[program][frame] }
            }
            for (sub, target) in plan.subwooferPhysicalChannels.enumerated() {
                for frame in 0..<Self.block { output[Int(target)][base + frame] = rendered[6 + sub][frame] }
            }
        }
        return output
    }

    /// Asserts the bridge's output equals the offline graph render to better than -60 dB of each channel's level (the
    /// 1-frame startup fade excluded), that every mapped channel is not silent, and that no block failed.
    private func assertParity(
        plan: LiveNChannelOutputRoutePlan, bass: BassManagementConfiguration, label: String
    ) throws {
        for sampleRate in Self.standardSampleRates {
            var graphHost: UnifiedGraphHost?
            let graph = try bridge(plan: plan, sampleRate: sampleRate, bassConfiguration: bass,
                                   useGraph: true, host: &graphHost)
            defer {
                N60LiveNChannelBridgeDestroy(graph)
                withExtendedLifetime(graphHost) {}
            }
            let physical = Int(plan.physicalChannelCount)
            let expected = try offlineExpected(plan: plan, sampleRate: sampleRate, bass: bass)
            let actual = Self.run(graph, sampleRate: sampleRate, physical: physical)
            for channel in 0..<physical {
                var error = 0.0, energy = 0.0
                for index in 8..<expected[channel].count {
                    let e = Double(expected[channel][index]), a = Double(actual[channel][index])
                    error += (a - e) * (a - e)
                    energy += e * e
                }
                // With bass management the LFE lane (physical channel 2) has no output.
                let unused = bass.enabled && channel == 2
                if !unused {
                    XCTAssertGreaterThan(energy, 0, "\(label) \(sampleRate) Hz channel \(channel) is silent")
                }
                XCTAssertLessThanOrEqual(
                    error, energy * 1.0e-6,
                    "\(label) \(sampleRate) Hz channel \(channel): error \(error) vs energy \(energy)")
            }
            let snapshot = N60LiveNChannelBridgeGetSnapshot(graph)
            XCTAssertEqual(snapshot.renderFailures, 0, "\(label) \(sampleRate) Hz")
            XCTAssertEqual(snapshot.outputWriteFailures, 0, "\(label) \(sampleRate) Hz")
        }
    }

    /// E6 S12g2: a lane delay sits ahead of the crossover, so the bass sum (and the subs) carry the delay.
    func testLaneDelayUnderBassManagementMatchesTheOfflineGraphAtEveryRate() throws {
        let speakers: [OutputProgramRole: SemanticSpeakerCalibration] = [
            .frontLeft: SemanticSpeakerCalibration(delayMilliseconds: 3),
            .frontRight: SemanticSpeakerCalibration(trimDB: -1.5, delayMilliseconds: 1.25),
            .sideLeft: SemanticSpeakerCalibration(delayMilliseconds: 7.5),
        ]
        var bass = BassManagementConfiguration(enabled: true)
        bass.frequencyHz = 80
        try assertParity(plan: plan(subs: 2, bass: true, speakers: speakers), bass: bass, label: "lane delay + bass")
    }

    func testLanesWithoutBassManagementMatchTheOfflineGraphAtEveryRate() throws {
        let speakers: [OutputProgramRole: SemanticSpeakerCalibration] = [
            .frontLeft: SemanticSpeakerCalibration(
                trimDB: -3, eqBands: [OutputCalibrationEQBand(frequencyHz: 700, gainDB: -4, q: 2)]),
            .frontRight: SemanticSpeakerCalibration(trimDB: -1.5, delayMilliseconds: 2),
            .frontCenter: SemanticSpeakerCalibration(trimDB: -6),
        ]
        try assertParity(
            plan: plan(subs: 0, bass: false, speakers: speakers),
            bass: BassManagementConfiguration(enabled: false), label: "no bass")
    }

    func testBassManagementWithOneAndTwoSubsMatchesTheOfflineGraphAtEveryRate() throws {
        let speakers: [OutputProgramRole: SemanticSpeakerCalibration] = [
            .frontLeft: SemanticSpeakerCalibration(trimDB: -2),
            .sideLeft: SemanticSpeakerCalibration(
                trimDB: -1, eqBands: [OutputCalibrationEQBand(frequencyHz: 1_200, gainDB: -3, q: 1.5)]),
        ]
        let subOne = PhysicalSubwooferCalibration(gainDB: -2)
        let subTwo = PhysicalSubwooferCalibration(
            gainDB: -1, polarityInverted: true,
            eqBands: [OutputCalibrationEQBand(frequencyHz: 60, gainDB: -3, q: 1.2)])
        var bass = BassManagementConfiguration(enabled: true)
        bass.frequencyHz = 80
        try assertParity(
            plan: plan(subs: 1, bass: true, speakers: speakers, subCalibrations: [subOne]),
            bass: bass, label: "1 sub")
        try assertParity(
            plan: plan(subs: 2, bass: true, speakers: speakers, subCalibrations: [subOne, subTwo]),
            bass: bass, label: "2 subs")
    }

    /// E8 A3: with 8 subs on the graph path every sub carries the core bass-management prediction. The prediction is
    /// the 1-sub graph render scaled by the 1/N route gain (identical calibration on every sub), and the speakers
    /// are the 1-sub graph speakers.
    func testEightSubsOnTheGraphPathMatchTheCorePredictionAtEveryRate() throws {
        var bass = BassManagementConfiguration(enabled: true)
        bass.frequencyHz = 80
        let scale = 1.0 / 8.0
        for sampleRate in Self.standardSampleRates {
            var referenceHost: UnifiedGraphHost?
            var graphHost: UnifiedGraphHost?
            let reference = try bridge(plan: plan(subs: 1, bass: true), sampleRate: sampleRate,
                                       bassConfiguration: bass, useGraph: true, host: &referenceHost)
            let eightPlan = plan(subs: 8, bass: true)
            let map = try eightPlan.makeRealtimeOutputMap()
            XCTAssertEqual(map.graphSubLaneCount, 8)
            XCTAssertEqual(map.subwooferCount, 0)
            let eight = try bridge(plan: eightPlan, sampleRate: sampleRate, bassConfiguration: bass,
                                   useGraph: true, host: &graphHost)
            defer {
                N60LiveNChannelBridgeDestroy(reference)
                N60LiveNChannelBridgeDestroy(eight)
                withExtendedLifetime(graphHost) {}
                withExtendedLifetime(referenceHost) {}
            }
            let expected = Self.run(reference, sampleRate: sampleRate, physical: 7)
            let actual = Self.run(eight, sampleRate: sampleRate, physical: 14)
            for channel in 0..<14 where channel != 2 {
                let source = channel < 6 ? channel : 6
                let factor = channel < 6 ? 1.0 : scale
                var error = 0.0, energy = 0.0
                for index in 8..<expected[source].count {
                    let e = Double(expected[source][index]) * factor, a = Double(actual[channel][index])
                    error += (a - e) * (a - e)
                    energy += e * e
                }
                XCTAssertGreaterThan(energy, 0, "\(sampleRate) Hz channel \(channel) is silent")
                // 0.01 dB in amplitude is a squared-error ratio of about 1.3e-6.
                XCTAssertLessThanOrEqual(error, energy * 1.0e-6, "\(sampleRate) Hz channel \(channel)")
            }
            XCTAssertEqual(N60LiveNChannelBridgeGetSnapshot(eight).renderFailures, 0, "\(sampleRate) Hz")
        }
    }

    /// E8 A3: a 5 to 8 sub map with no graph attached is silence and counted failures, never a truncation or an unprocessed render.
    func testFiveToEightSubMapRendersSilenceWithoutAGraph() throws {
        var bass = BassManagementConfiguration(enabled: true)
        bass.frequencyHz = 80
        var host: UnifiedGraphHost?
        let live = try bridge(plan: plan(subs: 5, bass: true), sampleRate: 48_000, bassConfiguration: bass,
                              useGraph: false, host: &host)
        defer { N60LiveNChannelBridgeDestroy(live) }
        let output = Self.run(live, sampleRate: 48_000, physical: 11)
        for channel in 0..<11 { XCTAssertEqual(output[channel].map { abs($0) }.max() ?? 0, 0, "channel \(channel)") }
        XCTAssertGreaterThan(N60LiveNChannelBridgeGetSnapshot(live).renderFailures, 0)
    }

    /// E8 A3: 1 to 4 subs use the map's subwoofer fields (no lane map, same sub fields).
    func testFourSubsUseTheSubwooferFieldsOfTheMap() throws {
        let map = try plan(subs: 4, bass: true).makeRealtimeOutputMap()
        XCTAssertEqual(map.graphSubLaneCount, 0)
        XCTAssertEqual(map.subwooferCount, 4)
        XCTAssertTrue(map.bassManagementEnabled)
        XCTAssertEqual(map.physicalChannelForSubwoofer.0, 6)
        XCTAssertEqual(map.physicalChannelForSubwoofer.3, 9)
    }

    func testTranslatorRefusesWhatTheGraphCannotHost() {
        let gain = DSPGainConfiguration()
        let off = BassManagementConfiguration(enabled: false)
        var bass = BassManagementConfiguration(enabled: true)
        func configuration(_ plan: LiveNChannelOutputRoutePlan, _ bass: BassManagementConfiguration)
            -> UnifiedGraphConfiguration? {
            UnifiedGraphTranslator.nChannelConfiguration(
                routePlan: plan, sampleRate: 48_000, gainConfiguration: gain, bassManagementConfiguration: bass)
        }
        XCTAssertNotNil(configuration(plan(subs: 0, bass: false), off))
        XCTAssertNotNil(configuration(plan(subs: 2, bass: true), bass))

        // E6 S12g: an inverted-polarity lane is a graph lane (negative output gain).
        XCTAssertEqual(configuration(
            plan(subs: 0, bass: false, speakers: [.frontLeft: SemanticSpeakerCalibration(polarityInverted: true)]),
            off)?.lanes[0].polarityInverted, true)
        // E6 S12g2: lane delay under bass management is a LANE_DELAY stage ahead of BASS_MGMT.
        let delayed = configuration(
            plan(subs: 1, bass: true, speakers: [.frontLeft: SemanticSpeakerCalibration(delayMilliseconds: 3)]),
            bass)
        XCTAssertEqual(delayed?.lanes[0].preBassDelayMilliseconds, 3)
        XCTAssertEqual(delayed?.lanes[0].delayMilliseconds, 0)
        // Bass management without a sub is refused (the session fails the start by name); a 48 dB crossover is a graph feature.
        XCTAssertNil(configuration(plan(subs: 0, bass: true), bass))
        bass.topology = .linkwitzRiley48
        XCTAssertEqual(configuration(plan(subs: 1, bass: true), bass)?.bassManagement?.steepSplit, true)
    }

    @MainActor
    func testBridgeReportsGraphLatencyAndProgramMeters() throws {
        let sampleRate = 48_000.0
        let subTwo = PhysicalSubwooferCalibration(delayMilliseconds: 5)
        var bass = BassManagementConfiguration(enabled: true)
        bass.frequencyHz = 80
        let p = plan(subs: 2, bass: true, subCalibrations: [nil, subTwo])
        var host: UnifiedGraphHost?
        let live = try bridge(plan: p, sampleRate: sampleRate, bassConfiguration: bass, useGraph: true, host: &host)
        defer { N60LiveNChannelBridgeDestroy(live) }
        N60LiveNChannelBridgeSetMeteringDemand(live, true)
        _ = Self.run(live, sampleRate: sampleRate, physical: 8)
        let snapshot = N60LiveNChannelBridgeGetSnapshot(live)
        XCTAssertEqual(snapshot.algorithmicLatencyFrames, UInt64(host?.latencyFrames ?? 0))
        XCTAssertGreaterThanOrEqual(snapshot.algorithmicLatencyFrames, 240, "5 ms sub delay at 48 kHz")
        var meter = snapshot.meter
        host?.overlayProgramMeters(&meter)
        XCTAssertTrue(meter.enabled)
        XCTAssertGreaterThan(N60LiveNChannelMeterProgramPeak(&meter, 0), 0)
        XCTAssertGreaterThan(N60LiveNChannelMeterProgramRMS(&meter, 0), 0)
        XCTAssertGreaterThan(N60LiveNChannelMeterPhysicalPeak(&meter, 6), 0)
        let diagnostics = UnifiedGraphDiagnostics(host: host, programChannelCount: 6)
        XCTAssertEqual(diagnostics?.channelCount, 8)
        XCTAssertEqual(diagnostics?.finalMeters.count, 8)
    }

    // MARK: Fallback reasons (review item 2)

    private func reason(
        _ plan: LiveNChannelOutputRoutePlan, _ bass: BassManagementConfiguration,
        gain: DSPGainConfiguration = DSPGainConfiguration()
    ) -> UnifiedGraphFallbackReason? {
        let result = UnifiedGraphTranslator.nChannelEligibility(
            routePlan: plan, sampleRate: 48_000, gainConfiguration: gain, bassManagementConfiguration: bass)
        if case .failure(let reason) = result { return reason }
        return nil
    }

    func testEveryIneligibleSetupReportsItsReason() {
        let off = BassManagementConfiguration(enabled: false)
        var bass = BassManagementConfiguration(enabled: true)
        XCTAssertNil(reason(plan(subs: 0, bass: false), off))
        XCTAssertNil(reason(plan(subs: 2, bass: true), bass))

        // E6 S12g: inverted polarity and the 48 dB crossover are graph features now.
        XCTAssertNil(reason(
            plan(subs: 0, bass: false, speakers: [.frontLeft: SemanticSpeakerCalibration(polarityInverted: true)]),
            off))
        XCTAssertNil(reason(
            plan(subs: 1, bass: true, speakers: [.frontLeft: SemanticSpeakerCalibration(delayMilliseconds: 3)]),
            bass))
        XCTAssertEqual(reason(plan(subs: 0, bass: true), bass), .noSubForBassManagement)
        XCTAssertEqual(reason(plan(subs: 9, bass: true), bass), .tooManySubs)
        XCTAssertEqual(reason(
            plan(subs: 2, bass: true, subCalibrations: [nil]), bass), .subCalibrationMissing)
        XCTAssertEqual(reason(
            plan(subs: 0, bass: false, speakers: [.frontLeft: SemanticSpeakerCalibration(trimDB: 100)]),
            off), .gainOutOfRange)
        let manyBands = [OutputCalibrationEQBand](
            repeating: OutputCalibrationEQBand(frequencyHz: 500, gainDB: -1, q: 1),
            count: UnifiedGraphConfiguration.maxPEQSlotsPerLane + 1)
        XCTAssertEqual(reason(
            plan(subs: 0, bass: false, speakers: [.frontLeft: SemanticSpeakerCalibration(eqBands: manyBands)]),
            off), .laneEQTooLarge)
        // S12g3: more than 16 sections attach (chained PEQ stages).
        let over16 = [OutputCalibrationEQBand](
            repeating: OutputCalibrationEQBand(frequencyHz: 500, gainDB: -1, q: 1),
            count: Int(N60_PEQ_MAX_SECTIONS) + 8)
        XCTAssertNil(reason(
            plan(subs: 0, bass: false, speakers: [.frontLeft: SemanticSpeakerCalibration(eqBands: over16)]),
            off))
        XCTAssertEqual(reason(
            plan(subs: 1, bass: true, subCalibrations: [PhysicalSubwooferCalibration(gainDB: 40)]),
            bass), .subGainOutOfRange)
        XCTAssertEqual(reason(
            plan(subs: 1, bass: true, subCalibrations: [PhysicalSubwooferCalibration(
                eqBands: [OutputCalibrationEQBand](
                    repeating: OutputCalibrationEQBand(frequencyHz: 60, gainDB: -1, q: 1), count: 9))]),
            bass), .subEQTooLarge)
        bass.topology = .linkwitzRiley48
        XCTAssertNil(reason(plan(subs: 1, bass: true), bass))
        let steep = try? UnifiedGraphTranslator.nChannelEligibility(
            routePlan: plan(subs: 1, bass: true), sampleRate: 48_000, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: bass).get().makeSpec()
        let bassStage = steep?.stages.first { $0.kind == N60_STAGE_BASS_MGMT.rawValue }
        // Extension word 0, then LR (family 2) order 8 for both corners.
        XCTAssertEqual(Array((bassStage?.params ?? []).suffix(5)), [0, 2, 8, 2, 8])
        // Every reason has display text for the diagnostics row.
        for reason in UnifiedGraphFallbackReason.allCases { XCTAssertFalse(reason.displayText.isEmpty) }
    }

    func testSessionLevelFallbacksReportTheirReason() throws {
        let off = BassManagementConfiguration(enabled: false)
        let p = plan(subs: 0, bass: false)
        var host: UnifiedGraphHost?
        let unattached = try bridge(plan: p, sampleRate: 48_000, bassConfiguration: off, useGraph: false, host: &host)
        defer { N60LiveNChannelBridgeDestroy(unattached) }
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: p, sampleRate: 48_000, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: off))
        func attempt(rate: Double = 48_000, lanes: Int = 6, frames: UInt32 = 512)
            -> Result<UnifiedGraphHost, UnifiedGraphFallbackReason> {
            CoreAudioNChannelTransportSession.makeUnifiedGraph(
                configuration: configuration, bridge: unattached, sampleRate: rate, laneCount: lanes,
                outputBufferFrames: frames)
        }
        guard case .failure(.sampleRateMismatch) = attempt(rate: 44_100) else { return XCTFail("rate") }
        guard case .failure(.laneCountMismatch) = attempt(lanes: 2) else { return XCTFail("lanes") }
        guard case .failure(.blockSizeTooLarge) = attempt(
            frames: CoreAudioNChannelTransportSession.graphMaxBlockFrames + 1) else { return XCTFail("block") }
        guard case .success = attempt() else { return XCTFail("eligible session must attach") }
    }

    @MainActor
    func testDiagnosticsCarryTheFallbackReason() {
        XCTAssertNil(UnifiedGraphDiagnostics(host: nil, programChannelCount: 6))
        for reason in UnifiedGraphFallbackReason.allCases {
            let diagnostics = UnifiedGraphDiagnostics(host: nil, programChannelCount: 6, fallbackReason: reason)
            XCTAssertEqual(diagnostics?.fallbackReason, reason)
            XCTAssertEqual(diagnostics?.isActive, false)
            XCTAssertEqual(diagnostics?.finalMeters.count, 0)
        }
    }

    // MARK: renderFailures counts blocks (review item 3)

    func testRenderFailuresCountOncePerFailedBlock() throws {
        let off = BassManagementConfiguration(enabled: false)
        let p = plan(subs: 0, bass: false)
        var host: UnifiedGraphHost?
        let live = try bridge(plan: p, sampleRate: 48_000, bassConfiguration: off, useGraph: true, host: &host)
        defer { N60LiveNChannelBridgeDestroy(live); withExtendedLifetime(host) {} }
        // Tell the bridge the graph takes larger blocks than it was built for (4096): process() refuses
        // the 6000-frame block as a whole, which used to count once per frame as well.
        XCTAssertTrue(N60LiveNChannelBridgeAttachGraph(live, try XCTUnwrap(host?.rawGraph), 6, 8_192))
        let frames = 6_000
        var timestamp = AudioTimeStamp()
        var rendered = [Float](repeating: 0, count: frames * 8)
        rendered.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 8, mDataByteSize: UInt32(buffer.count * 4),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)))
            var unused = AudioBufferList()
            _ = N60LiveNChannelOutputIOProc(
                0, &timestamp, &unused, &timestamp, &list, &timestamp, UnsafeMutableRawPointer(live))
        }
        XCTAssertEqual(N60LiveNChannelBridgeGetSnapshot(live).renderFailures, 1)
    }

    // MARK: Meter polling against control calls (review item 1)

    func testMeterPollingIsSafeWhilePublishingAndReleasing() throws {
        let sampleRate = 48_000.0
        var bass = BassManagementConfiguration(enabled: true)
        bass.frequencyHz = 80
        let p = plan(subs: 2, bass: true)
        var host: UnifiedGraphHost?
        let live = try bridge(plan: p, sampleRate: sampleRate, bassConfiguration: bass, useGraph: true, host: &host)
        let graphHost = try XCTUnwrap(host)
        N60LiveNChannelBridgeSetMeteringDemand(live, true)

        func configuration(eqBands: Int) throws -> UnifiedGraphConfiguration {
            let bands = [OutputCalibrationEQBand](
                repeating: OutputCalibrationEQBand(frequencyHz: 900, gainDB: -2, q: 1.2), count: eqBands)
            var c = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
                routePlan: plan(subs: 2, bass: true, speakers: [.frontLeft: SemanticSpeakerCalibration(eqBands: bands)]),
                sampleRate: sampleRate, gainConfiguration: DSPGainConfiguration(),
                bassManagementConfiguration: bass))
            c.maxBlockFrames = 4_096
            return c
        }
        let specs = [try configuration(eqBands: 0).makeSpec(), try configuration(eqBands: 2).makeSpec(),
                     try configuration(eqBands: 4).makeSpec()]

        let finished = TestCounter()
        @Sendable func isFinished() -> Bool { finished.value > 0 }
        let group = DispatchGroup()
        let polls = TestCounter()
        var publishes = 0
        // Unchecked: the bridge is a C object whose render, snapshot and publish calls are safe from different threads,
        // which is what this test checks; it is destroyed only after `group` has finished.
        nonisolated(unsafe) let sharedLive = live
        let renderQueue = DispatchQueue(label: "test.render")
        let pollQueue = DispatchQueue(label: "test.poll")
        group.enter()
        renderQueue.async {
            while !isFinished() { _ = Self.run(sharedLive, sampleRate: sampleRate, physical: 8) }
            group.leave()
        }
        group.enter()
        pollQueue.async {
            while !isFinished() {
                var snapshot = N60LiveNChannelBridgeGetSnapshot(sharedLive)
                graphHost.overlayProgramMeters(&snapshot.meter)
                polls.increment()
            }
            group.leave()
        }
        // Control thread (this one): publish and post repeatedly.
        for round in 0..<60 {
            _ = try graphHost.apply(specs[round % specs.count])
            graphHost.collect()
        }
        publishes = 60
        // Let the poller overlap the publishes: on a loaded runner the 60 rounds can finish before its queue starts.
        let pollDeadline = Date().addingTimeInterval(10)
        while polls.value == 0, Date() < pollDeadline { Thread.sleep(forTimeInterval: 0.001) }
        finished.increment()
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        XCTAssertGreaterThan(polls.value, 0)
        XCTAssertEqual(publishes, 60)

        // Release while a poller is still reading: it sees the graph or nothing, never freed memory.
        N60LiveNChannelBridgeDestroy(live)
        let releasePolls = TestCounter()
        let poller = DispatchQueue(label: "test.poll.release")
        let releaseGroup = DispatchGroup()
        let releaseDone = TestCounter()
        releaseGroup.enter()
        poller.async {
            var meter = N60LiveNChannelMeterSnapshot()
            meter.enabled = true
            meter.programChannelCount = 6
            while true {
                if releaseDone.value > 0 { break }
                graphHost.overlayProgramMeters(&meter)
                _ = graphHost.meter(stageId: N60_LSTAGE_METER_OUT, lane: 0)
                releasePolls.increment()
            }
            releaseGroup.leave()
        }
        usleep(20_000)
        graphHost.release()
        releaseDone.increment()
        XCTAssertEqual(releaseGroup.wait(timeout: .now() + 10), .success)
        XCTAssertNil(graphHost.meter(stageId: N60_LSTAGE_METER_OUT, lane: 0))
        XCTAssertNil(graphHost.rawGraph)
        XCTAssertGreaterThan(releasePolls.value, 0)
    }
}
