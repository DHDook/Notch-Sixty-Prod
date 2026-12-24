import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 S47 through production wiring, on hardware-free sessions of the four kinds: stereo, multichannel, crossovers and Virtual
/// Speakers. The Dynamics page's live values come from the graph that renders (G181), switching Dynamic Gain Rider off lets go
/// at its own speed (G180), and every reader of the always-on hard limit sees each event (G182). Eight standard rates.
@MainActor
final class RiderReleaseTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private enum Kind: String, CaseIterable { case stereo, wide, crossovers, headphones }
    private let block = 512
    private var binauralSessions: [CoreAudioBinauralHeadphoneTransportSession] = []
    private var stereoSessions: [CoreAudioTransportSession] = []
    private var wideEngines: [AudioIOEngine] = []
    private var framesPlayed: [ObjectIdentifier: Int] = [:]

    override func tearDown() async throws {
        framesPlayed.removeAll()
        wideEngines.forEach { $0.removeTestingNChannelSession() }
        wideEngines.removeAll()
        stereoSessions.forEach { $0.stop(fadeOut: false) }
        stereoSessions.removeAll()
        binauralSessions.forEach { $0.stop(fadeOut: false) }
        binauralSessions.removeAll()
    }

    // MARK: Sessions

    private struct Rig {
        let engine: AudioIOEngine
        let host: UnifiedGraphHost
        let rate: Double
    }

    private func rig(_ kind: Kind, rate: Double) throws -> Rig {
        let channels: UInt32 = kind == .wide ? 7 : kind == .crossovers ? 4 : 2
        let device = AudioOutputDevice(
            deviceID: 9_470, uid: "fixture", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: channels)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "fixture")
        let host: UnifiedGraphHost
        switch kind {
        case .stereo:
            let session = try CoreAudioTransportSession(testingSelectedOutput: device, sampleRate: rate)
            stereoSessions.append(session)
            session.markIOStartedForTesting()
            try session.publishDSPGraph(try engine.stereoTransportStartGraphStorage(sampleRate: rate))
            try engine.installTestingStereoSession(session)
            host = try XCTUnwrap(session.unifiedGraphHostForTesting)
        case .wide:
            var bass = BassManagementConfiguration()
            bass.enabled = true
            try engine.replaceBassManagementConfiguration(bass)
            let session = try WideSessionFixture.make(device: device, rate: rate)
            try engine.installTestingNChannelSession(session)
            wideEngines.append(engine)
            host = try XCTUnwrap(session.unifiedGraphReadback)
        case .crossovers:
            let session = try routedSession(engine, device: device, rate: rate)
            try engine.installTestingNChannelSession(session)
            wideEngines.append(engine)
            host = try XCTUnwrap(session.unifiedGraphReadback)
        case .headphones:
            let made = try binauralSession(device: device, rate: rate)
            engine.transport.setBinauralHeadphoneSession(made.session)
            host = made.host
        }
        return Rig(engine: engine, host: host, rate: rate)
    }

    private func routedSession(_ engine: AudioIOEngine, device: AudioOutputDevice, rate: Double) throws -> CoreAudioNChannelTransportSession {
        func ep(_ index: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "fixture", channelIndex: index) }
        var routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "L", endpoints: [ep(0), ep(1)]), .init(lane: 1, name: "R", endpoints: [ep(2), ep(3)])],
            crossoverHz: [2_000]))
        // Without limiters of their own the ways use the page's limiter and rider.
        for speaker in routing.speakers.indices {
            for way in routing.speakers[speaker].ways.indices {
                routing.speakers[speaker].ways[way].limiter = nil
                routing.speakers[speaker].ways[way].limiterDeclined = true
            }
        }
        try engine.replaceSpeakerRoutingConfiguration(routing)
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: [device], sampleRate: rate, selectedOutputUID: "fixture", bassManagementEnabled: false)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: engine.bassManagementConfiguration)
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(N60ProgramInputMapCompile(Self.stereoLabels, 2, renderGraph.programLayout, &inputMap))
        return try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap, sampleRate: rate,
            unifiedGraphConfiguration: try engine.makeRoutedGraphConfiguration(
                routing: routing, routePlan: plan, sampleRate: rate, inputs: engine.currentLiveGraphInputs))
    }

    private static let stereoLabels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
        AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
    }

    /// Virtual Speakers whose responses pass each channel to its own ear unchanged.
    private func binauralSession(device: AudioOutputDevice, rate: Double) throws
        -> (session: CoreAudioBinauralHeadphoneTransportSession, host: UnifiedGraphHost) {
        let taps = 4
        var responses = [Float](repeating: 0, count: 4 * taps)
        responses[0] = 1
        responses[3 * taps] = 1
        let base = try UnifiedGraphTranslator.layoutSpec(
            layoutIdentifier: UInt32(N60_LAYOUT_STEREO.rawValue), sampleRate: rate,
            binaural: UnifiedGraphTranslator.BinauralProfile(
                taps: UInt32(taps), orientations: 1, yawStartDeg: 0, yawStepDeg: 0, wrap: 0, equalEarChannel: -1, responses: responses))
        let spec = try UnifiedGraphTranslator.binauralApplyProgram(base: base, programDSP: nil, programGain: 1).get()
        let layout = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo)
        var descriptor = N60BinauralProfileDescriptor()
        descriptor.sampleRate = rate
        descriptor.programLayout = layout
        descriptor.kind = N60BinauralProfileKindHRTF
        descriptor.lfeMode = N60BinauralLFEModeEqualEar
        descriptor.tapCount = UInt32(taps)
        descriptor.sources.0 = N60BinauralDefaultPositionForRole(layout.channels.0)
        descriptor.sources.1 = N60BinauralDefaultPositionForRole(layout.channels.1)
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(N60ProgramInputMapCompile(Self.stereoLabels, 2, layout, &inputMap))
        let silence = [Float](repeating: 0, count: 2 * taps)
        let bridge = try XCTUnwrap(N60BinauralHeadphoneBridgeCreate(
            65_536, inputMap, descriptor, silence, silence, N60HeadphoneDSPSnapshotMakeUnity(rate),
            N60ProtectionSnapshotMakeBypassed(rate), 1, 1, 1))
        let host = try CoreAudioBinauralHeadphoneTransportSession.makeUnifiedGraph(
            spec: spec, bridge: bridge, sampleRate: rate, laneCount: 2, outputBufferFrames: 512).get()
        let session = CoreAudioBinauralHeadphoneTransportSession(
            testingSelectedOutput: device, programLayout: .stereo, bridge: bridge, graph: host, baseSpec: base)
        binauralSessions.append(session)
        return (session, host)
    }

    private func edit(_ rig: Rig, _ change: (inout DynamicsConfiguration) -> Void) throws {
        var dynamics = rig.engine.dynamicsConfiguration
        change(&dynamics)
        try rig.engine.replaceDynamicsConfiguration(dynamics)
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
    }

    /// Plays a 997 Hz tone on the first two channels, going on from where the last one stopped. Returns the largest sample of any output.
    @discardableResult
    private func play(_ host: UnifiedGraphHost, rate: Double, seconds: Double, amplitude: Double) throws -> Double {
        var peak: Float = 0
        let id = ObjectIdentifier(host), start = framesPlayed[id] ?? 0
        let blocks = Int((rate * seconds / Double(block)).rounded(.up))
        framesPlayed[id] = start + blocks * block
        for index in 0..<blocks {
            let tone = (0..<block).map { Float(amplitude * sin(2 * .pi * 997 * Double(start + index * block + $0) / rate)) }
            let silence = [Float](repeating: 0, count: block)
            let output = try host.processOffline(
                input: (0..<Int(host.inputChannels)).map { $0 < 2 ? tone : silence }, frames: block)
            for lane in output { peak = max(peak, lane.map(abs).max() ?? 0) }
        }
        return Double(peak)
    }

    private func readout(_ rig: Rig, for reader: DynamicsReadingShares.Reader = .meters) throws -> RenderKernelDiagnostics {
        try XCTUnwrap(rig.engine.diagnosticsSnapshot(for: reader).dynamicsReadout)
    }

    // MARK: Live values in every session (G181)

    /// The same tone through the same settings reads the same in every kind of session, at every rate, for both readers.
    func testEverySessionReportsTheSameDynamicsAtEveryRate() throws {
        for rate in Self.rates {
            var stereo: [Float] = []
            for kind in Kind.allCases {
                let rig = try rig(kind, rate: rate), what = "\(kind.rawValue) at \(rate)"
                try edit(rig) {
                    $0.compressor.enabled = true
                    $0.compressor.thresholdDB = -20
                    $0.compressor.attackMs = 5
                    $0.limiter.enabled = true
                    $0.limiter.ceilingDB = -16
                    $0.gainRider = GainRiderConfiguration(enabled: true, targetGainReductionDB: 0.5, maxReductionDB: 6, speed: .fast)
                }
                // The start of the tone is not compared: a crossover's filters answer it in their own way.
                try play(rig.host, rate: rate, seconds: 0.75, amplitude: 0.7)
                for reader in [DynamicsReadingShares.Reader.meters, .snapshots] { _ = try readout(rig, for: reader) }
                try play(rig.host, rate: rate, seconds: 0.75, amplitude: 0.7)
                let first = try readout(rig)
                XCTAssertEqual(rig.engine.diagnosticsSnapshot(for: .meters).renderKernelDiagnostics != nil, kind == .stereo, what)
                let values = [first.compressorGainReductionDB, first.limiterGainReductionDB, first.gainRiderAttenuationDB,
                              first.sustainedLimiterGainReductionDB]
                XCTAssertGreaterThan(values[0], 3, "compressor, \(what)")
                XCTAssertGreaterThan(values[1], 0.5, "limiter, \(what)")
                XCTAssertGreaterThan(values[2], 0.05, "rider, \(what)")
                XCTAssertGreaterThan(values[3], 0.5, "sustained, \(what)")
                if kind == .stereo { stereo = values }
                // A crossover at 2 kHz takes 0.5 dB off the tone ahead of the limiter.
                let accuracy: Float = kind == .crossovers ? 0.8 : 0.15
                for (value, expected) in zip(values, stereo) { XCTAssertEqual(value, expected, accuracy: accuracy, "\(values) against \(stereo), \(what)") }
                // The meters took the maxima; the page's other reader still gets them, once.
                let second = try readout(rig, for: .snapshots)
                XCTAssertEqual(second.compressorGainReductionDB, values[0], what)
                XCTAssertEqual(second.limiterGainReductionDB, values[1], what)
                XCTAssertEqual(try readout(rig, for: .snapshots).compressorGainReductionDB, 0, "nothing played since, \(what)")
                // The Signal Path's graph record is another share: a snapshot for someone else takes nothing from the meters' one.
                if kind != .stereo {
                    try play(rig.host, rate: rate, seconds: 0.1, amplitude: 0.7)
                    let other = try XCTUnwrap(rig.engine.diagnosticsSnapshot(for: .snapshots).unifiedGraph?.dynamics)
                    let meters = try XCTUnwrap(rig.engine.diagnosticsSnapshot(for: .meters).unifiedGraph?.dynamics)
                    XCTAssertGreaterThan(other.compressorGainReductionDB, 3, what)
                    XCTAssertGreaterThanOrEqual(meters.compressorGainReductionDB, other.compressorGainReductionDB, what)
                    XCTAssertGreaterThanOrEqual(meters.limiterGainReductionDB, other.limiterGainReductionDB, what)
                }
            }
        }
    }

    /// Stages that act below a threshold or on one band report in every session too.
    func testExpanderDeEsserAndMultibandReportInEverySession() throws {
        for kind in Kind.allCases {
            let rig = try rig(kind, rate: 48_000)
            try edit(rig) {
                $0.expander.enabled = true
                $0.expander.thresholdDB = -20
                $0.multibandCompressor.enabled = true
                $0.multibandCompressor.lowThresholdDB = -50
                $0.multibandCompressor.midThresholdDB = -50
                $0.multibandCompressor.highThresholdDB = -50
            }
            try play(rig.host, rate: 48_000, seconds: 0.5, amplitude: 0.02)
            let read = try readout(rig)
            XCTAssertGreaterThan(read.expanderAttenuationDB, 1, "expander, \(kind.rawValue)")
            XCTAssertGreaterThan(
                max(read.multibandLowGainReductionDB, read.multibandMidGainReductionDB, read.multibandHighGainReductionDB), 1,
                "multiband, \(kind.rawValue)")
        }
    }

    func testNoSessionHasNoReadout() {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        XCTAssertNil(engine.diagnosticsSnapshot().dynamicsReadout)
    }

    // MARK: Letting go (G180)

    /// Switched off from the page while it holds something: a second later it still holds most of it, the ceiling is kept, and
    /// nothing gets louder in a step. Fast lets go by 1/e in 3 s, slow in 30 s.
    func testSwitchingTheRiderOffLetsGoAtItsOwnSpeedInEverySession() throws {
        for kind in Kind.allCases {
            for rate in kind == .stereo ? Self.rates : [48_000, 352_800] {
                let rig = try rig(kind, rate: rate), what = "\(kind.rawValue) at \(rate)"
                try edit(rig) {
                    $0.limiter.enabled = true
                    $0.limiter.ceilingDB = -12
                    $0.gainRider = GainRiderConfiguration(enabled: true, targetGainReductionDB: 0.5, maxReductionDB: 6, speed: .fast)
                }
                try play(rig.host, rate: rate, seconds: 1.5, amplitude: 0.9)
                _ = try readout(rig)
                try play(rig.host, rate: rate, seconds: 0.05, amplitude: 0.05)
                let held = Double(try readout(rig).gainRiderAttenuationDB)
                XCTAssertGreaterThan(held, 1, what)
                try edit(rig) { $0.gainRider.enabled = false }
                XCTAssertEqual(try rider(rig)[0], 0, "off in the graph, \(what)")
                XCTAssertEqual(try rider(rig)[3], 0, "at the speed it had, \(what)")
                try play(rig.host, rate: rate, seconds: 0.95, amplitude: 0.05)
                _ = try readout(rig)
                let level = try play(rig.host, rate: rate, seconds: 0.05, amplitude: 0.05)
                let now = Double(try readout(rig).gainRiderAttenuationDB)
                XCTAssertEqual(now, held * exp(-1.0 / 3.0), accuracy: 0.05, what)
                if kind != .crossovers {
                    XCTAssertEqual(20 * log10(level / 0.05), -now, accuracy: 0.15, "the output is still turned down, \(what)")
                }
                // On and off quickly over loud music: the limiter keeps its ceiling (true peak off, so to the sample).
                var peak = 0.0
                for step in 0..<6 {
                    try edit(rig) { $0.gainRider.enabled = step % 2 == 0 }
                    peak = max(peak, try play(rig.host, rate: rate, seconds: 0.07, amplitude: 0.9))
                }
                if kind != .crossovers { XCTAssertLessThanOrEqual(20 * log10(peak), -12 + 0.1, "over the ceiling, \(what)") }
            }
        }
    }

    /// The rider's parameters in the published graph: on, target, maximum, speed.
    private func rider(_ rig: Rig) throws -> [Float] {
        let stage = try XCTUnwrap(rig.host.spec.stages.first {
            $0.kind == N60_STAGE_PROTECTION.rawValue && $0.params.count >= 18
        }, "a limiter with a rider block")
        return Array(stage.params[14...17])
    }

    // MARK: Every reader of the hard limit (G182)

    /// The list, the diagnostics and the armed room-treatment check each see the same event once, whoever looks first.
    func testEveryReaderOfTheHardLimitSeesTheEventOnceAtEveryRate() throws {
        for rate in Self.rates {
            for first in [DynamicsReadingShares.Reader.outputs, .probe] {
                var configuration = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
                configuration.outputProtection = UnifiedGraphOutputProtection()
                let spec = try configuration.makeSpec()
                let host = try UnifiedGraphHost(spec: spec)
                defer { host.release() }
                try play(host, rate: rate, seconds: 0.1, amplitude: 2)
                let taken = host.outputProtectionReadings(lanes: 2, for: first)
                XCTAssertEqual(taken.count, 2)
                XCTAssertGreaterThan(taken[0].hardLimitGainReductionDB, 5, "\(first) at \(rate)")
                try play(host, rate: rate, seconds: 0.1, amplitude: 0.05)
                _ = host.outputProtectionReadings(lanes: 2, for: first)
                // A rebuild in between must not lose it for the others.
                XCTAssertEqual(try host.apply(spec.insertingExternalRackStage(latencyFrames: 0)), .published)
                for other in DynamicsReadingShares.Reader.allCases where other != first {
                    let seen = host.outputProtectionReadings(lanes: 2, for: other)
                    XCTAssertEqual(seen.map(\.hardLimitGainReductionDB), taken.map(\.hardLimitGainReductionDB), "\(other) after \(first) at \(rate)")
                    XCTAssertEqual(seen.map(\.outputTruePeakLinear), taken.map(\.outputTruePeakLinear), "\(other) after \(first) at \(rate)")
                    XCTAssertLessThan(
                        try XCTUnwrap(host.outputProtectionReadings(lanes: 2, for: other).first).hardLimitGainReductionDB, 0.1,
                        "\(other) sees it once")
                }
                XCTAssertLessThan(
                    try XCTUnwrap(host.outputProtectionReadings(lanes: 2, for: first).first).hardLimitGainReductionDB, 0.1,
                    "\(first) does not see it again")
            }
        }
    }

    func testSharesKeepMaximaPerReaderAndOnlyHardLimitsAcrossAPublish() {
        let hard = UnifiedGraphOutputProtection.hardLimitStageBase, other = UnifiedGraphConfiguration.compressorStageId
        func reading(_ reduction: Float, now: Float = 0, clamps: UInt32 = 0) -> n60_dynamics_readback {
            var r = n60_dynamics_readback()
            r.grMaxDb = reduction
            r.boostMaxDb = reduction
            r.riderMaxDb = reduction
            r.grNowDb = now
            r.reserved = clamps
            return r
        }
        var shares = DynamicsReadingShares()
        _ = shares.take(reading(6, now: 6, clamps: 1), stageId: hard, lane: 0, for: .outputs)
        _ = shares.take(reading(4, now: 4, clamps: 2), stageId: other, lane: 0, for: .meters)
        let probe = shares.take(reading(1, now: 1, clamps: 1), stageId: hard, lane: 0, for: .probe)
        XCTAssertEqual([probe.grMaxDb, probe.boostMaxDb, probe.riderMaxDb, probe.grNowDb], [6, 6, 6, 1], "maxima add up, the present value does not")
        XCTAssertEqual(probe.reserved, 2)
        XCTAssertEqual(shares.take(reading(0), stageId: hard, lane: 1, for: .meters).grMaxDb, 0, "another lane is another stage")
        shares.graphPublished()
        XCTAssertEqual(shares.take(reading(0), stageId: hard, lane: 0, for: .record).grMaxDb, 6)
        XCTAssertEqual(shares.take(reading(0), stageId: other, lane: 0, for: .snapshots).grMaxDb, 0, "a new graph's compressor starts afresh")
        XCTAssertEqual(shares.take(reading(0), stageId: hard, lane: 0, for: .outputs).grMaxDb, 1, "only what came after its own look")
    }
}
