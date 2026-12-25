import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 S47 through production wiring, on hardware-free sessions of the four kinds: stereo, multichannel, crossovers and Virtual
/// Speakers. The Dynamics page's live values come from the graph that renders (G181), switching Dynamic Gain Rider off lets go
/// at its own speed (G180), and every reader of the always-on hard limit sees each event (G182). E38 S48: the Denoiser and the Pause Gate too (G185),
/// the level meters and the multiband per reader (G186), an event nobody read before a rebuild (G187), mains hum detection in every
/// session (G188) and letting go with the Limiter off (G189). Eight standard rates.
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

    /// Plays a tone (997 Hz) on the first two channels, going on from where the last one stopped. Returns the largest sample of any output.
    @discardableResult
    private func play(_ host: UnifiedGraphHost, rate: Double, seconds: Double, amplitude: Double, tone hz: Double = 997) throws -> Double {
        var peak: Float = 0
        let id = ObjectIdentifier(host), start = framesPlayed[id] ?? 0
        let blocks = Int((rate * seconds / Double(block)).rounded(.up))
        framesPlayed[id] = start + blocks * block
        for index in 0..<blocks {
            let tone = (0..<block).map { Float(amplitude * sin(2 * .pi * hz * Double(start + index * block + $0) / rate)) }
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

    /// E38 S48 (G189): the Limiter switched off with nothing else on, alone or together with the rider, lets go at the rider's own
    /// speed too, and nothing gets louder in a step. With both off the stage stays only until it is done, then the next rebuild drops it.
    func testSwitchingTheLimiterOffLetsTheRiderGoAtItsOwnSpeedInEverySession() throws {
        for kind in Kind.allCases {
            for rate in kind == .stereo ? Self.rates : [48_000, 352_800] {
                // The Limiter alone, with the rider, and with True Peak Guard as well, which leaves nothing on.
                for off in 1...3 {
                    let rig = try rig(kind, rate: rate), what = "\(kind.rawValue) at \(rate), \(off) switched off"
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
                    try edit(rig) {
                        $0.limiter.enabled = false
                        if off > 1 { $0.gainRider.enabled = false }
                        if off > 2 { $0.limiter.truePeakGuardEnabled = false }
                    }
                    XCTAssertEqual(try limiterStage(rig)?[0], 0, "the limiter is off, \(what)")
                    // Straight after the crossfade, and a second later.
                    try play(rig.host, rate: rate, seconds: 0.25, amplitude: 0.05)
                    let early = try play(rig.host, rate: rate, seconds: 0.05, amplitude: 0.05)
                    try play(rig.host, rate: rate, seconds: 0.65, amplitude: 0.05)
                    _ = try readout(rig)
                    let late = try play(rig.host, rate: rate, seconds: 0.05, amplitude: 0.05)
                    let now = Double(try readout(rig).gainRiderAttenuationDB)
                    XCTAssertEqual(now, held * exp(-1.0 / 3.0), accuracy: 0.06, what)
                    if kind != .crossovers {
                        XCTAssertEqual(20 * log10(early / 0.05), -held * exp(-0.3 / 3.0), accuracy: 0.2, "no jump in level, \(what)")
                        XCTAssertEqual(20 * log10(late / 0.05), -now, accuracy: 0.15, what)
                    }
                    // Another rebuild while it lets go does not cut it short.
                    if off > 1, kind == .stereo {
                        try edit(rig) { $0.compressor.enabled = true; $0.compressor.thresholdDB = 0 }
                        try play(rig.host, rate: rate, seconds: 0.2, amplitude: 0.05)
                        XCTAssertGreaterThan(try readout(rig).gainRiderAttenuationDB, 0.5, "a rebuild meanwhile keeps it, \(what)")
                    }
                }
            }
        }
    }

    /// The limiter keeps its ceiling whenever it is on, however quickly it and the rider are switched over loud music.
    func testTheCeilingHoldsThroughQuickLimiterSwitchingAtEveryRate() throws {
        for rate in Self.rates {
            let rig = try rig(.stereo, rate: rate)
            for step in 0..<4 {
                try edit(rig) {
                    $0.limiter.enabled = true
                    $0.limiter.ceilingDB = -12
                    $0.gainRider = GainRiderConfiguration(enabled: true, targetGainReductionDB: 0.5, maxReductionDB: 6, speed: .fast)
                }
                try play(rig.host, rate: rate, seconds: 0.3, amplitude: 0.9)
                let peak = try play(rig.host, rate: rate, seconds: 0.2, amplitude: 0.9)
                XCTAssertLessThanOrEqual(20 * log10(peak), -12 + 0.1, "step \(step) at \(rate)")
                try edit(rig) {
                    $0.limiter.enabled = false
                    $0.limiter.truePeakGuardEnabled = false
                    $0.gainRider.enabled = step % 2 == 0
                }
                let off = try play(rig.host, rate: rate, seconds: 0.05, amplitude: 0.9)
                XCTAssertLessThanOrEqual(off, 1, "step \(step) at \(rate)")
            }
            // No change may be refused for time: that would leave the limiter off. The load reads 0 only without a CPU budget.
            let status = try rebuildStatus(rig.host)
            XCTAssertGreaterThanOrEqual(status.completed, 7, "at \(rate)")
            XCTAssertEqual(status.refused + status.cancelled, 0, "at \(rate)")
            XCTAssertEqual(status.lastWarmupCpuPercent, 0, "at \(rate)")
        }
    }

    /// With nothing held the stage goes at once, as it always did, and the delay is that of a graph without it.
    func testNoLimiterStageStaysWithoutAHeldGain() throws {
        for rate in Self.rates {
            let rig = try rig(.stereo, rate: rate)
            func allOff() throws {
                try edit(rig) {
                    $0.limiter.enabled = false
                    $0.limiter.truePeakGuardEnabled = false
                    $0.gainRider.enabled = false
                }
            }
            try allOff()
            XCTAssertNil(try limiterStage(rig), "\(rate)")
            let before = try UnifiedGraphLatency.describe(rig.host.currentSpec).maxFrames
            try edit(rig) {
                $0.limiter.enabled = true
                $0.gainRider = GainRiderConfiguration(enabled: true, targetGainReductionDB: 0.5, maxReductionDB: 6, speed: .fast)
            }
            try play(rig.host, rate: rate, seconds: 0.2, amplitude: 0.05)
            try allOff()
            XCTAssertNil(try limiterStage(rig), "\(rate)")
            try edit(rig) {
                $0.limiter.enabled = true
                $0.limiter.ceilingDB = -12
                $0.gainRider.enabled = true
            }
            try play(rig.host, rate: rate, seconds: 1, amplitude: 0.9)
            try allOff()
            XCTAssertNotNil(try limiterStage(rig), "still letting go at \(rate)")
            XCTAssertEqual(try UnifiedGraphLatency.describe(rig.host.currentSpec).maxFrames, before, "it adds no delay at \(rate)")
        }
    }

    /// E38 S49 (G194): once the rider holds nothing the stage is gone from what the app lists, without a rebuild and without a
    /// change in the sound.
    func testTheKeptLimiterStageLeavesTheListsOnceTheRiderHasLetGo() throws {
        for rate in Self.rates {
            let rig = try rig(.stereo, rate: rate)
            func listed(_ spec: UnifiedGraphSpec) -> Bool {
                spec.stages.contains { $0.kind == N60_STAGE_PROTECTION.rawValue && $0.params.count >= 18 }
            }
            try edit(rig) {
                $0.limiter.enabled = true
                $0.limiter.ceilingDB = -3
                $0.gainRider = GainRiderConfiguration(enabled: true, targetGainReductionDB: 0.5, maxReductionDB: 3, speed: .fast)
            }
            try play(rig.host, rate: rate, seconds: 1, amplitude: 0.9)
            try edit(rig) {
                $0.limiter.enabled = false
                $0.limiter.truePeakGuardEnabled = false
                $0.gainRider.enabled = false
            }
            try play(rig.host, rate: rate, seconds: 0.1, amplitude: 0.05)
            XCTAssertTrue(listed(rig.host.currentSpec) && listed(rig.host.appliedSpec), "it still acts at \(rate)")
            // The rider reads 0 below its resolution: at most a minute of sound.
            var seconds = 0
            while seconds < 60, try readout(rig).gainRiderAttenuationDB != 0 {
                try play(rig.host, rate: rate, seconds: 1, amplitude: 0.05)
                seconds += 1
            }
            XCTAssertLessThan(seconds, 60, "\(rate)")
            // The lists wait a second of real time after a publish, in case nothing has played yet.
            let deadline = Date().addingTimeInterval(5)
            while listed(rig.host.currentSpec), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            let graphs = rig.host.graphChangeCount
            XCTAssertFalse(listed(rig.host.currentSpec), "\(rate)")
            XCTAssertFalse(listed(rig.host.appliedSpec), "\(rate)")
            XCTAssertNotNil(try limiterStage(rig), "still in the graph at \(rate)")
            try play(rig.host, rate: rate, seconds: 0.2, amplitude: 0.05)
            XCTAssertEqual(try play(rig.host, rate: rate, seconds: 0.1, amplitude: 0.05), 0.05, accuracy: 0.0002, "nothing held back at \(rate)")
            XCTAssertEqual(rig.host.graphChangeCount, graphs, "looking does not rebuild at \(rate)")
            // Applying the listed graph again is no rebuild either.
            XCTAssertNotEqual(try rig.host.apply(rig.host.currentSpec), .published, "\(rate)")
            // Nor does a rebuild bring it back into the lists, not even for the second a new graph needs to play.
            let before = try rebuilds(rig.host)
            try edit(rig) { $0.compressor.enabled = true }
            XCTAssertFalse(listed(rig.host.currentSpec) || listed(rig.host.appliedSpec), "after a rebuild at \(rate)")
            try play(rig.host, rate: rate, seconds: 0.2, amplitude: 0.05)
            XCTAssertGreaterThan(try rebuilds(rig.host), before, "\(rate)")
        }
    }

    private func limiterStage(_ rig: Rig) throws -> [Float]? {
        rig.host.spec.stages.first { $0.kind == N60_STAGE_PROTECTION.rawValue && $0.params.count >= 18 }?.params
    }

    // MARK: Denoiser and Pause Gate (E38 S48, G185)

    func testDenoiserAndPauseGateReportWhatPlaysInEverySessionAtEveryRate() throws {
        for kind in Kind.allCases {
            for rate in kind == .stereo ? Self.rates : [44_100, 96_000, 384_000] {
                let rig = try rig(kind, rate: rate), what = "\(kind.rawValue) at \(rate)"
                let idle = try readout(rig)
                XCTAssertEqual(idle.pauseGateGain, 1, "no gate, nothing held back, \(what)")
                XCTAssertEqual(idle.denoiserMeanSuppressionDB, 0, what)
                try edit(rig) {
                    $0.pauseGate.enabled = true
                    $0.pauseGate.thresholdDBFS = -40
                    $0.pauseGate.holdMs = 100
                    $0.pauseGate.releaseMs = 50
                    $0.spectralDenoiser.enabled = true
                    $0.spectralDenoiser.thresholdDBFS = -30
                    $0.spectralDenoiser.reductionAmount = 1
                }
                try play(rig.host, rate: rate, seconds: 0.5, amplitude: 0.5)
                let open = try readout(rig)
                XCTAssertTrue(open.pauseGateOpen, what)
                XCTAssertEqual(open.pauseGateGain, 1, accuracy: 0.01, what)
                XCTAssertGreaterThan(open.denoiserFFTSize, 0, what)
                XCTAssertGreaterThan(open.denoiserLatencyFrames, 0, what)
                XCTAssertGreaterThan(open.denoiserSpectralFramesProcessed, 0, what)
                // "Capture Noise Profile" from the page, on a quiet tone that then counts as the noise.
                try rig.engine.captureSpectralNoiseProfile()
                XCTAssertTrue(rig.host.waitForDeferredBuilds())
                try play(rig.host, rate: rate, seconds: 0.4, amplitude: 0.005)
                XCTAssertTrue(try readout(rig).denoiserCaptureActive, what)
                try play(rig.host, rate: rate, seconds: 2.6, amplitude: 0.005)
                let shut = try readout(rig)
                XCTAssertFalse(shut.pauseGateOpen, what)
                XCTAssertLessThan(shut.pauseGateGain, 0.1, what)
                XCTAssertTrue(shut.denoiserCapturedProfile, what)
                XCTAssertGreaterThan(shut.denoiserMaxSuppressionDB, 1, what)
                XCTAssertGreaterThan(shut.denoiserSpectralFramesProcessed, open.denoiserSpectralFramesProcessed, what)
                XCTAssertEqual(try readout(rig, for: .snapshots).pauseGateGain, shut.pauseGateGain, "every reader, \(what)")
            }
        }
    }

    // MARK: Mains hum (E38 S48, G188)

    /// "Detect" and continuous tracking find a hum of 60.75 Hz and retune the notch, in every kind of session: the hum drops.
    func testMainsHumIsDetectedAndTrackedInEverySession() throws {
        for kind in Kind.allCases {
            let rig = try rig(kind, rate: 48_000), what = kind.rawValue
            try edit(rig) {
                $0.mainsNotch.enabled = true
                $0.mainsNotch.region = .hz60
                $0.mainsNotch.continuousTracking = true
            }
            XCTAssertFalse(try rig.engine.applyDetectedMainsHum(), "nothing played, \(what)")
            try play(rig.host, rate: 48_000, seconds: 2.2, amplitude: 0.08, tone: 60.75)
            let before = try play(rig.host, rate: 48_000, seconds: 0.2, amplitude: 0.08, tone: 60.75)
            XCTAssertTrue(try rig.engine.applyDetectedMainsHum(), what)
            XCTAssertTrue(rig.host.waitForDeferredBuilds())
            XCTAssertEqual(rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 60.75, accuracy: 0.35, what)
            try play(rig.host, rate: 48_000, seconds: 1.5, amplitude: 0.08, tone: 60.75)
            let after = try play(rig.host, rate: 48_000, seconds: 0.2, amplitude: 0.08, tone: 60.75)
            XCTAssertLessThan(after, before * 0.5, "the retuned notch takes the hum out, \(what)")
            // The mains drifts: tracking follows, without a rebuild (E38 S49, G191).
            try run(rig.engine)
            let graphs = try rebuilds(rig.host)
            let left = try playAndPoll(rig, seconds: 9, tone: 60.35)
            XCTAssertEqual(rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 60.35, accuracy: 0.05, "tracked, \(what)")
            XCTAssertLessThan(left, after * 1.1, "as far down as right after Detect, \(what)")
            XCTAssertEqual(try rebuilds(rig.host), graphs, "a retune posts one parameter, \(what)")
            // Switched off, the notch stays where it is.
            try edit(rig) { $0.mainsNotch.continuousTracking = false }
            let held = rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz
            try playAndPoll(rig, seconds: 8, tone: 60.6)
            XCTAssertEqual(rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz, held, "switched off, \(what)")
        }
    }

    // MARK: Continuous Tracking (E38 S49, G191)

    private func run(_ engine: AudioIOEngine) throws {
        for state in [AudioLifecycleState.creatingTap, .creatingAggregate, .openingOutput, .starting, .running]
        where engine.lifecycle.state != .running { try engine.setLifecycle(state) }
        XCTAssertEqual(engine.lifecycle.state, .running)
    }

    private func rebuildStatus(_ host: UnifiedGraphHost) throws -> n60_rebuild_status {
        var status = n60_rebuild_status()
        status.structSize = UInt32(MemoryLayout<n60_rebuild_status>.size)
        XCTAssertEqual(n60_graph_get_rebuild_status(OpaquePointer(try XCTUnwrap(host.rawGraph)), &status), N60_STATUS_OK)
        return status
    }

    private func rebuilds(_ host: UnifiedGraphHost) throws -> UInt64 { UInt64(try rebuildStatus(host).completed) }

    /// Plays a tone and polls once a second of sound, as the timer does. Returns the level of the last second.
    @discardableResult
    private func playAndPoll(_ rig: Rig, seconds: Int, tone: Double) throws -> Double {
        var last = 0.0
        for _ in 0..<seconds {
            last = try play(rig.host, rate: rig.rate, seconds: 1.02, amplitude: 0.08, tone: tone)
            rig.engine.pollMainsHumTracking()
        }
        return last
    }

    private func trackingRig(_ rate: Double, _ region: MainsRegion) throws -> Rig {
        let rig = try rig(.stereo, rate: rate)
        try edit(rig) {
            $0.mainsNotch.enabled = true
            $0.mainsNotch.region = region
            $0.mainsNotch.continuousTracking = true
        }
        try run(rig.engine)
        return rig
    }

    /// Bass notes beside the mains frequency, long and loud, leave the notch where it is; the hum moving does not.
    func testTrackingFollowsTheHumAndNotTheBassAtEveryRate() throws {
        for (index, rate) in Self.rates.enumerated() {
            let fifty = index % 2 == 0
            let rig = try trackingRig(rate, fifty ? .hz50 : .hz60), mains = fifty ? 50.0 : 60.0
            func notch() -> Double { rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz }
            // G1 and A1 beside 50 Hz; B flat 1 and B1 beside 60 Hz.
            for note in fifty ? [48.9994, 51.9131, 55.0] : [58.2705, 61.7354, 65.4064] {
                try playAndPoll(rig, seconds: 4, tone: note)
                XCTAssertEqual(notch(), mains, "a note of \(note) Hz at \(rate)")
            }
            try playAndPoll(rig, seconds: 9, tone: mains + 0.3)
            XCTAssertEqual(notch(), mains + 0.3, accuracy: 0.05, "the hum at \(rate)")
        }
    }

    /// The engine's own timer does it, with no page open; it runs only while the switch is on and the engine runs.
    func testTheEnginesTimerTracksOnlyWhileSwitchedOnAndRunning() async throws {
        let rig = try rig(.stereo, rate: 48_000), engine = rig.engine
        try edit(rig) { $0.mainsNotch.enabled = true; $0.mainsNotch.region = .hz50 }
        try run(engine)
        XCTAssertFalse(engine.mainsHumTracker.isPolling, "the switch is off")
        try edit(rig) { $0.mainsNotch.continuousTracking = true }
        XCTAssertTrue(engine.mainsHumTracker.isPolling)
        try engine.setLifecycle(.reconfiguring)
        XCTAssertFalse(engine.mainsHumTracker.isPolling, "not while the output is reopened")
        try engine.setLifecycle(.running)
        XCTAssertTrue(engine.mainsHumTracker.isPolling)

        let deadline = Date().addingTimeInterval(60)
        while abs(engine.dynamicsConfiguration.mainsNotch.fundamentalHz - 50.3) > 0.05, Date() < deadline {
            try play(rig.host, rate: 48_000, seconds: 1.02, amplitude: 0.08, tone: 50.3)
            try await Task.sleep(for: .milliseconds(300))
        }
        XCTAssertEqual(engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 50.3, accuracy: 0.05)

        try edit(rig) { $0.mainsNotch.continuousTracking = false }
        XCTAssertFalse(engine.mainsHumTracker.isPolling)
        try edit(rig) { $0.mainsNotch.continuousTracking = true }
        XCTAssertTrue(engine.mainsHumTracker.isPolling)
        try engine.setLifecycle(.stopping)
        XCTAssertFalse(engine.mainsHumTracker.isPolling, "stopped with the engine")
    }

    /// The notch does not move between the untreated and the treated part of a room-treatment check, and follows again after it.
    func testTrackingWaitsForARoomTreatmentCheck() throws {
        let rig = try trackingRig(48_000, .hz50), treatment = rig.engine.mimoGraphTreatment
        treatment.probeSession = MIMOTreatmentProbeSession(
            ticket: MIMOTreatmentProbeTicket(fingerprint: "test", seatIDs: [UUID()], issuedAt: Date()))
        try playAndPoll(rig, seconds: 9, tone: 50.3)
        XCTAssertEqual(rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 50)
        treatment.probeSession?.end = .completed
        try playAndPoll(rig, seconds: 9, tone: 50.3)
        XCTAssertEqual(rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 50.3, accuracy: 0.05)
    }

    /// The same while a Quiet Zone runs and while a room treatment is armed: fakes, nothing plays either (E38 S50, G197).
    func testTrackingWaitsForAQuietZoneAndForAnArmedRoomTreatment() throws {
        func quietZone(_ rig: Rig, _ on: Bool) {
            let engine = rig.engine
            let tone = ActiveQuietZoneRuntimeTone(
                frequencyHz: 60, leftOutput: ActiveQuietZoneComplex(real: 0.001, imaginary: 0), rightOutput: .zero)
            engine.commitActiveQuietZoneRuntimeTarget(
                ActiveQuietZoneRuntimeTarget(
                    tones: on ? [tone] : [], transitionMilliseconds: 100, armGeneration: engine.liveTreatmentGeneration),
                after: engine.publishingNothing(because: "test fixture"))
            XCTAssertEqual(engine.activeQuietZoneRuntimeTarget.active, on)
        }
        func roomTreatment(_ rig: Rig, _ on: Bool) throws {
            let arm = rig.engine.mimoGraphTreatment.arm
            if on {
                try arm.arm(environment: LiveTreatmentEnvironment(
                    outputDeviceUID: "fixture", sampleRate: rig.rate, engineRunning: true, inputAvailable: true))
            } else {
                arm.disarm(.user)
            }
            XCTAssertEqual(rig.engine.mimoGraphTreatment.isArmed, on)
        }
        for wait in [quietZone, roomTreatment] as [(Rig, Bool) throws -> Void] {
            let rig = try trackingRig(48_000, .hz50)
            func notch() -> Double { rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz }
            try playAndPoll(rig, seconds: 3, tone: 50.3)
            try wait(rig, true)
            try playAndPoll(rig, seconds: 9, tone: 50.3)
            XCTAssertEqual(notch(), 50)
            XCTAssertTrue(rig.engine.mainsHumTracker.isPolling)
            // What was heard before and during the wait does not count: a new run of agreeing readings is needed.
            try wait(rig, false)
            try playAndPoll(rig, seconds: 2, tone: 50.3)
            XCTAssertEqual(notch(), 50)
            try playAndPoll(rig, seconds: 7, tone: 50.3)
            XCTAssertEqual(notch(), 50.3, accuracy: 0.05)
        }
    }

    /// "Detect" has the detector to itself, and tracking goes on afterwards.
    func testDetectHoldsTracking() async throws {
        let rig = try trackingRig(48_000, .hz60), engine = rig.engine
        let detecting = Task { try await engine.detectMainsHumOnce() }
        while !engine.mainsHumTracker.held { await Task.yield() }
        XCTAssertFalse(engine.mainsHumTracker.isPolling)
        // Further away than tracking goes by itself.
        try play(rig.host, rate: 48_000, seconds: 2.2, amplitude: 0.08, tone: 61.5)
        let found = try await detecting.value
        XCTAssertTrue(found)
        XCTAssertEqual(engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 61.5, accuracy: 0.35)
        XCTAssertTrue(engine.mainsHumTracker.isPolling)
        XCTAssertFalse(engine.mainsHumTracker.held)
    }

    /// A refused retune (or one while a message is on screen) neither shows nor removes a message.
    func testARetuneLeavesTheMessageOnScreen() throws {
        let rig = try trackingRig(48_000, .hz50)
        rig.engine.setLastError("The output was unplugged.")
        try playAndPoll(rig, seconds: 9, tone: 50.3)
        XCTAssertEqual(rig.engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 50.3, accuracy: 0.05)
        XCTAssertEqual(rig.engine.lastErrorDescription, "The output was unplugged.")
    }

    /// What the notch did by itself is no edit: undo still works after it and does not take the notch back.
    func testARetuneKeepsTheDynamicsPagesUndo() throws {
        let rig = try trackingRig(48_000, .hz50), engine = rig.engine
        let undo = UndoManager()
        undo.groupsByEvent = false
        let history = ProductionDynamicsView.makeHistory()
        history.configure(
            undoManager: undo, live: { engine.dynamicsConfiguration }, apply: { try engine.replaceDynamicsConfiguration($0) })
        let before = engine.dynamicsConfiguration
        try edit(rig) { $0.compressor.ratio = 6 }
        history.record(before: before, after: engine.dynamicsConfiguration, name: "Ratio", coalesceKey: nil)
        try playAndPoll(rig, seconds: 9, tone: 50.3)
        history.observeLiveChange()
        let tracked = engine.dynamicsConfiguration.mainsNotch.fundamentalHz
        XCTAssertEqual(tracked, 50.3, accuracy: 0.05)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(engine.dynamicsConfiguration.compressor.ratio, before.compressor.ratio)
        XCTAssertEqual(engine.dynamicsConfiguration.mainsNotch.fundamentalHz, tracked, "the notch stays on the hum")
    }

    /// What Detect found is an edit, with tracking on or off: one undo step, which a later retune neither adds to nor ends. The
    /// switch that Detect turns on for its own reading is in none of them (E38 S50, G197).
    func testDetectIsOneUndoStepWithTrackingOnAndOff() async throws {
        for tracking in [true, false] {
            let rig = try trackingRig(48_000, .hz60), engine = rig.engine
            if !tracking { try edit(rig) { $0.mainsNotch.continuousTracking = false } }
            let undo = UndoManager()
            undo.groupsByEvent = false
            let history = ProductionDynamicsView.makeHistory()
            history.configure(
                undoManager: undo, live: { engine.dynamicsConfigurationAsEdited }, apply: { try engine.replaceDynamicsConfiguration($0) })
            func notch() -> Double { engine.dynamicsConfiguration.mainsNotch.fundamentalHz }
            let before = engine.dynamicsConfiguration
            try edit(rig) { $0.compressor.ratio = 6 }
            history.record(before: before, after: engine.dynamicsConfiguration, name: "Ratio", coalesceKey: nil)

            let detecting = Task { try await ProductionDynamicsView.detectMainsHum(engine: engine, history: history) }
            while !engine.mainsHumTracker.held { await Task.yield() }
            history.observeLiveChange()  // the page sees the switch that Detect borrows
            XCTAssertTrue(undo.canUndo, "tracking \(tracking)")
            try play(rig.host, rate: 48_000, seconds: 2.2, amplitude: 0.08, tone: 61.5)
            let applied = try await detecting.value
            XCTAssertTrue(applied)
            history.observeLiveChange()
            XCTAssertEqual(undo.undoActionName, "Detect Mains Hum")
            let detected = notch()
            XCTAssertEqual(detected, 61.5, accuracy: 0.35)
            if tracking {
                try playAndPoll(rig, seconds: 9, tone: detected + 0.3)
                history.observeLiveChange()
                XCTAssertEqual(notch(), detected + 0.3, accuracy: 0.05)
                XCTAssertEqual(undo.undoActionName, "Detect Mains Hum", "a retune is no step")
            }
            undo.undo()
            XCTAssertEqual(notch(), 60, "tracking \(tracking)")
            XCTAssertEqual(engine.dynamicsConfiguration.compressor.ratio, 6)
            XCTAssertEqual(engine.dynamicsConfiguration.mainsNotch.continuousTracking, tracking)
            undo.redo()
            XCTAssertEqual(notch(), detected, "tracking \(tracking)")
            undo.undo()
            undo.undo()
            XCTAssertEqual(engine.dynamicsConfiguration.compressor.ratio, before.compressor.ratio)
        }
    }

    /// The page went away while Detect was listening: the frequency is applied, and no undo step turns up on another page.
    func testDetectRecordsNothingOnceThePageHasGone() async throws {
        let rig = try trackingRig(48_000, .hz60), engine = rig.engine
        let undo = UndoManager()
        undo.groupsByEvent = false
        let history = ProductionDynamicsView.makeHistory()
        history.configure(
            undoManager: undo, live: { engine.dynamicsConfigurationAsEdited }, apply: { try engine.replaceDynamicsConfiguration($0) })
        let detecting = Task { try await ProductionDynamicsView.detectMainsHum(engine: engine, history: history) }
        while !engine.mainsHumTracker.held { await Task.yield() }
        try play(rig.host, rate: 48_000, seconds: 2.2, amplitude: 0.08, tone: 61.5)
        history.detach()
        let applied = try await detecting.value
        XCTAssertTrue(applied)
        XCTAssertEqual(engine.dynamicsConfiguration.mainsNotch.fundamentalHz, 61.5, accuracy: 0.35)
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(history.undoCount, 0)
    }

    // MARK: Level meters and multiband per reader (E38 S48, G186)

    /// A burst over full scale: whoever asks first takes neither its peak nor its over-range count from the others, a rebuild does
    /// not lose either, and each reader gets them once.
    func testEveryReaderOfTheMetersSeesAPeakAndItsOversOnceAtEveryRate() throws {
        for rate in Self.rates {
            var configuration = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
            configuration.outputProtection = UnifiedGraphOutputProtection()
            let spec = try configuration.makeSpec()
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            let stage = N60_LSTAGE_METER_OUT
            try play(host, rate: rate, seconds: 0.1, amplitude: 1.5)
            let first = try XCTUnwrap(host.meter(stageId: stage, lane: 0, for: .meters)).peak
            let overs = host.overRangeSamples(stageId: stage, lane: 0, for: .meters)
            XCTAssertEqual(Double(first), 1.5, accuracy: 0.01, "\(rate)")
            XCTAssertGreaterThan(overs, 0, "\(rate)")
            try play(host, rate: rate, seconds: 0.1, amplitude: 0.05)
            // Not read by anyone after this: only the publish can still get at it.
            try play(host, rate: rate, seconds: 0.05, amplitude: 1.2)
            XCTAssertEqual(try host.apply(spec.insertingExternalRackStage(latencyFrames: 0)), .published)
            XCTAssertEqual(Double(try XCTUnwrap(host.meter(stageId: stage, lane: 0, for: .meters)).peak), 1.2, accuracy: 0.02, "\(rate)")
            let later = host.overRangeSamples(stageId: stage, lane: 0, for: .meters)
            XCTAssertGreaterThan(later, 0, "\(rate)")
            XCTAssertEqual(try XCTUnwrap(host.meter(stageId: stage, lane: 0, for: .snapshots)).peak, first, "\(rate)")
            XCTAssertEqual(host.overRangeSamples(stageId: stage, lane: 0, for: .snapshots), overs + later, "\(rate)")
            for reader in [DynamicsReadingShares.Reader.meters, .snapshots] {
                XCTAssertEqual(host.meter(stageId: stage, lane: 0, for: reader)?.peak, 0, "once at \(rate)")
                XCTAssertEqual(host.overRangeSamples(stageId: stage, lane: 0, for: reader), 0, "once at \(rate)")
            }
        }
    }

    /// E38 S49 (G192): a burst the outgoing graph plays after the publish read it, up to the end of the crossfade, reaches every
    /// reader once: the output meter's peak and overs, and the hard limit's event.
    func testWhatTheOldGraphPlaysAfterAPublishReachesEveryReaderOnceAtEveryRate() throws {
        for rate in Self.rates {
            var loud = UnifiedGraphLane(), quiet = UnifiedGraphLane()
            loud.preGain = 1
            quiet.preGain = 0.001
            var configuration = UnifiedGraphConfiguration(sampleRate: rate, lanes: [loud, loud])
            configuration.outputProtection = UnifiedGraphOutputProtection()
            let old = try configuration.makeSpec()
            configuration.lanes = [quiet, quiet]
            // Another topology, so this is a rebuild and not a posted gain.
            let next = try configuration.makeSpec().insertingExternalRackStage(latencyFrames: 0)
            let host = try UnifiedGraphHost(spec: old)
            defer { host.release() }
            let stage = N60_LSTAGE_METER_OUT
            try play(host, rate: rate, seconds: 0.1, amplitude: 0.05)
            for reader in [DynamicsReadingShares.Reader.meters, .snapshots] { _ = host.meter(stageId: stage, lane: 0, for: reader) }
            XCTAssertEqual(try host.apply(next), .published)
            // Only the old graph is heard at the start of the fade, and it is 60 dB louder.
            try play(host, rate: rate, seconds: 0.25, amplitude: 1.4)
            for reader in [DynamicsReadingShares.Reader.meters, .snapshots] {
                XCTAssertGreaterThan(try XCTUnwrap(host.meter(stageId: stage, lane: 0, for: reader)).peak, 1, "\(reader) at \(rate)")
                XCTAssertGreaterThan(host.overRangeSamples(stageId: stage, lane: 0, for: reader), 0, "\(reader) at \(rate)")
            }
            try play(host, rate: rate, seconds: 0.05, amplitude: 1.4)
            for reader in [DynamicsReadingShares.Reader.meters, .snapshots] {
                XCTAssertLessThan(try XCTUnwrap(host.meter(stageId: stage, lane: 0, for: reader)).peak, 0.01, "once, \(reader) at \(rate)")
                XCTAssertEqual(host.overRangeSamples(stageId: stage, lane: 0, for: reader), 0, "once, \(reader) at \(rate)")
            }
        }
    }

    /// The same through the engine's snapshots, and for the multiband's bands.
    func testBothSnapshotReadersSeePeaksAndMultibandInEverySession() throws {
        for kind in Kind.allCases {
            let rig = try rig(kind, rate: 48_000), what = kind.rawValue
            try edit(rig) {
                $0.multibandCompressor.enabled = true
                $0.multibandCompressor.lowThresholdDB = -50
                $0.multibandCompressor.midThresholdDB = -50
                $0.multibandCompressor.highThresholdDB = -50
            }
            try play(rig.host, rate: 48_000, seconds: 0.5, amplitude: 0.5)
            let first = rig.engine.diagnosticsSnapshot(for: .meters), second = rig.engine.diagnosticsSnapshot(for: .snapshots)
            func bands(_ snapshot: AudioDiagnosticsSnapshot) throws -> [Float] {
                let read = try XCTUnwrap(snapshot.dynamicsReadout)
                return [read.multibandLowGainReductionDB, read.multibandMidGainReductionDB, read.multibandHighGainReductionDB]
            }
            XCTAssertGreaterThan(try XCTUnwrap(bands(first).max()), 1, what)
            XCTAssertEqual(try bands(first), try bands(second), what)
            XCTAssertEqual(try bands(rig.engine.diagnosticsSnapshot(for: .snapshots)), [0, 0, 0], "once, \(what)")
            if kind == .stereo {
                let peaks = [first, second].map { $0.renderKernelDiagnostics?.inputMeter.peakLeft ?? 0 }
                XCTAssertEqual(peaks[0], 0.5, accuracy: 0.01)
                XCTAssertEqual(peaks[1], peaks[0])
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

    /// E38 S48 (G187): an event nobody read before the graph is rebuilt still reaches every reader, once.
    func testAHardLimitEventNobodyReadBeforeARebuildReachesEveryReaderAtEveryRate() throws {
        for rate in Self.rates {
            var configuration = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
            configuration.outputProtection = UnifiedGraphOutputProtection()
            let spec = try configuration.makeSpec()
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            try play(host, rate: rate, seconds: 0.1, amplitude: 2)
            XCTAssertEqual(try host.apply(spec.insertingExternalRackStage(latencyFrames: 0)), .published)
            try play(host, rate: rate, seconds: 0.5, amplitude: 0.05)
            for reader in DynamicsReadingShares.Reader.allCases {
                XCTAssertGreaterThan(try XCTUnwrap(host.outputProtectionReadings(lanes: 2, for: reader).first).hardLimitGainReductionDB, 5, "\(reader) at \(rate)")
                XCTAssertLessThan(try XCTUnwrap(host.outputProtectionReadings(lanes: 2, for: reader).first).hardLimitGainReductionDB, 0.1, "\(reader) sees it once at \(rate)")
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

        // E38 S48: collected at a publish for everyone; meter peaks are maxima, over-range counts add up, both outlive a publish.
        _ = shares.take(reading(8), stageId: hard, lane: 2, for: nil)
        XCTAssertEqual(DynamicsReadingShares.Reader.allCases.map { shares.take(reading(0), stageId: hard, lane: 2, for: $0).grMaxDb },
                       DynamicsReadingShares.Reader.allCases.map { _ in 8 })
        _ = shares.take(peak: 0.9, stageId: 1, lane: 0, for: .meters)
        _ = shares.take(peak: 0.4, stageId: 1, lane: 0, for: nil)
        _ = shares.take(overRange: 3, stageId: 1, lane: 0, for: .meters)
        _ = shares.take(overRange: 4, stageId: 1, lane: 0, for: nil)
        var bands = n60_multiband_readback()
        bands.grMaxDb.1 = 5
        _ = shares.take(bands, stageId: other, for: .meters)
        bands.grMaxDb.1 = 2
        XCTAssertEqual(shares.take(bands, stageId: other, for: .record).grMaxDb.1, 5)
        shares.graphPublished()
        XCTAssertEqual(shares.take(peak: 0.1, stageId: 1, lane: 0, for: .snapshots), 0.9)
        XCTAssertEqual(shares.take(peak: 0.1, stageId: 1, lane: 0, for: .meters), 0.4)
        XCTAssertEqual(shares.take(overRange: 1, stageId: 1, lane: 0, for: .snapshots), 8)
        XCTAssertEqual(shares.take(overRange: 0, stageId: 1, lane: 0, for: .meters), 5)
        XCTAssertEqual(shares.take(n60_multiband_readback(), stageId: other, for: .snapshots).grMaxDb.1, 0, "a new graph's bands start afresh")
    }
}
