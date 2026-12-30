import CoreAudio
import XCTest
@testable import NotchSixty

/// E14 S4 (`e14.upmixer`): the upmixer end to end through production wiring. A 7.1.4 class A system profile, the upmix
/// switched on through the Upmixer page's controller, the program DSP built by `AudioIOEngine.makeUnifiedProgramDSP` and
/// the session graph by `UnifiedGraphTranslator.nChannelEligibility` (as `AudioIOEngine+Transport` does), rendered by the
/// live N-channel bridge from a fake tap: a stereo source reaches the centre, surrounds and heights; a 5.1 source passes
/// through unchanged (the upmix-off render, delayed by the stage latency). Also G12: `UnifiedGraphHost.upmixReading()` on
/// a real graph and the engine's strength validation.
@MainActor
final class UpmixShipEndToEndTests: XCTestCase {
    private let flags = FeatureFlags()
    private var root: URL!
    private var hosts: [UnifiedGraphHost] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("upmix-ship-\(UUID().uuidString)")
        flags.setEnabled(true, for: .upmixer)
    }

    /// The flags-off matrix forces `e14.upmixer` off and off wins over a test override, so the cases that need the stage skip.
    private func skipUnderFlagsOffMatrix() throws {
        try requireGraduated(.upmixer)
    }

    override func tearDown() async throws {
        hosts = []
        flags.resetOverrides()
        try? FileManager.default.removeItem(at: root)
    }

    /// The layout the routed cases render; the upmix cases stay on 7.1.4.
    private var layout = OutputProgramLayout.sevenOneFour
    private var channels: Int { layout.roles.count }
    private static let block = 1_024
    private static let lfeInBandGain = Float(pow(10.0, 0.5))

    // MARK: Fixture

    /// The engine with a 7.1.4 class A profile, the upmix on at full strength through the page controller.
    private func engineWithUpmixOn() throws -> AudioIOEngine {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("p.json"))
        try profiles.replaceSelectedSystemArrangement(SystemSetupArrangementPlanner.arrangement(
            deviceUID: "upmix-dac", detectedChannelCount: 16, channelsInUse: channels,
            choices: .init(layout: layout, bass: .fullRange, subwooferCount: 0, receiverBass: .undeclared)))
        let controller = UpmixController(engine: engine, profiles: profiles)
        controller.setEnabled(true)
        controller.setStrength(1)
        XCTAssertNil(controller.lastError)
        XCTAssertTrue(engine.playbackControlConfiguration.upmixEnabled)
        return engine
    }

    private func routePlan() -> LiveNChannelOutputRoutePlan {
        LiveNChannelOutputRoutePlan(
            programLayout: layout,
            orderedDeviceUIDs: ["upmix-dac"],
            referenceDeviceUID: "upmix-dac",
            physicalChannelCount: UInt32(channels),
            programPhysicalChannels: (0..<UInt32(channels)).map { $0 },
            subwooferPhysicalChannels: [],
            subwooferCount: 0,
            bassManagementEnabled: false,
            speakerCalibrations: [:],
            subwooferCalibrations: []
        )
    }

    /// A live N-channel bridge rendering the session graph production builds for `engine` (upmix included when the engine's
    /// program DSP has it), or the plain session graph when `engine` is nil. The fake tap delivers the 7.1.4 driver order.
    private func makeBridge(rate: Double, engine: AudioIOEngine?) throws
        -> (UnsafeMutablePointer<N60LiveNChannelBridge>, UnifiedGraphHost) {
        let plan = routePlan()
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: layout.roles))
        let program = try engine?.makeUnifiedProgramDSP(
            sampleRate: rate, shape: shape, virtualSpeakers: false, subwooferCount: 0)
        if engine != nil { XCTAssertNotNil(program?.upmix, "the engine's program DSP carries the upmix at \(rate) Hz") }
        let legacy = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false))
        var inputMap = N60ProgramInputMap()
        let descriptions = layout.driverLayout.channelDescriptions
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), legacy.programLayout, &inputMap)
        })
        let bridge = try XCTUnwrap(N60LiveNChannelBridgeCreate(16_384, inputMap, legacy, 512, 1))
        var configuration: UnifiedGraphConfiguration
        switch UnifiedGraphTranslator.nChannelEligibility(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false), programDSP: program) {
        case .success(let c): configuration = c
        case .failure(let reason):
            N60LiveNChannelBridgeDestroy(bridge)
            throw XCTSkip("unexpected: the session graph was rejected (\(reason))")
        }
        configuration.maxBlockFrames = 4_096
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        XCTAssertTrue(N60LiveNChannelBridgeAttachGraph(
            bridge, try XCTUnwrap(host.rawGraph), UInt32(configuration.channelCount), configuration.maxBlockFrames))
        hosts.append(host)
        return (bridge, host)
    }

    /// Deterministic noise in -1...1 per (frame, stream channel).
    private func noise(_ frame: Int, _ channel: Int) -> Float {
        var x = UInt64(frame) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(channel + 1) &* 0xBF58_476D_1CE4_E5B9
        x ^= x >> 31
        x = x &* 0x94D0_49BB_1331_11EB
        x ^= x >> 29
        return Float(Double(x >> 40) / Double(1 << 24)) * 2 - 1
    }

    /// Feeds `seconds` of the source through capture and render; returns the physical output, one array per channel.
    /// `fed` is the number of tap channels that carry signal (2 = a stereo app, 6 = a 5.1 film), in driver order.
    private func run(_ bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, rate: Double, seconds: Double, fed: Int,
                     levels: [Float]? = nil) -> [[Float]] {
        let blocks = Int(seconds * rate) / Self.block
        var out = [[Float]](repeating: [], count: channels)
        var frame = 0
        var input = [Float](repeating: 0, count: Self.block * channels)
        var output = [Float](repeating: 0, count: Self.block * channels)
        func capture() {
            for i in 0..<Self.block {
                for c in 0..<channels {
                    // Stereo: a common (centred) part plus independent ambience, so the mask has both to steer.
                    let common: Float = fed == 2 ? 0.7 * noise(frame + i, 99) : 0
                    let own: Float = fed == 2 ? 0.5 : 1
                    input[i * channels + c] = levels.map { $0[c] * noise(frame + i, c) }
                        ?? (c < fed ? 0.05 * (common + own * noise(frame + i, c)) : 0)
                }
            }
            frame += Self.block
            var timestamp = AudioTimeStamp()
            input.withUnsafeMutableBufferPointer { buffer in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(buffer.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)))
                var unused = AudioBufferList()
                _ = N60LiveNChannelCaptureIOProc(0, &timestamp, &list, &timestamp, &unused, &timestamp, UnsafeMutableRawPointer(bridge))
            }
        }
        capture()
        for _ in 0..<blocks {
            var timestamp = AudioTimeStamp()
            output.withUnsafeMutableBufferPointer { buffer in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(buffer.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)))
                var unused = AudioBufferList()
                _ = N60LiveNChannelOutputIOProc(0, &timestamp, &unused, &timestamp, &list, &timestamp, UnsafeMutableRawPointer(bridge))
            }
            for c in 0..<channels {
                out[c].append(contentsOf: stride(from: c, to: output.count, by: channels).map { output[$0] })
            }
            capture()
        }
        return out
    }

    private func rms(_ x: ArraySlice<Float>) -> Double {
        sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count)))
    }

    // MARK: End to end

    func testStereoSourceUpmixesAndFiveOneSourcePassesThroughTheLiveBridge() throws {
        try requireGraduated(.upmixer)
        try skipUnderFlagsOffMatrix()
        let engine = try engineWithUpmixOn()
        let roles = layout.roles
        for rate in [48_000.0, 384_000.0] {
            // A stereo app on the 7.1.4 device: only the front pair carries signal before the upmixer.
            let (bridge, host) = try makeBridge(rate: rate, engine: engine)
            defer { N60LiveNChannelBridgeDestroy(bridge) }
            let stereo = run(bridge, rate: rate, seconds: 1.0, fed: 2)
            let tail = stereo.map { $0.suffix($0.count / 3) }
            let front = rms(tail[0])
            XCTAssertGreaterThan(front, 1e-3, "\(rate) Hz: the front pair plays")
            for (lane, role) in roles.enumerated() where role != .frontLeft && role != .frontRight && role != .lowFrequencyEffects {
                XCTAssertGreaterThan(rms(tail[lane]), front * 0.02, "\(rate) Hz: \(role) carries the upmix")
            }
            for lane in 0..<channels { XCTAssertTrue(stereo[lane].allSatisfy(\.isFinite), "\(rate) Hz lane \(lane)") }
            let reading = try XCTUnwrap(host.upmixReading(), "\(rate) Hz")
            XCTAssertEqual(reading.state, .upmixing, "\(rate) Hz")
            XCTAssertEqual(reading.laneCount, UInt32(channels), "\(rate) Hz")
            XCTAssertEqual(reading.passEngagements, 0, "\(rate) Hz")
            let snapshot = N60LiveNChannelBridgeGetSnapshot(bridge)
            XCTAssertEqual(snapshot.renderFailures, 0, "\(rate) Hz")
            XCTAssertEqual(snapshot.transport.underrunFrames, 0, "\(rate) Hz")

            // A 5.1 film on the same system: pass-through, so the output is the upmix-off render delayed by the latency.
            let (passBridge, passHost) = try makeBridge(rate: rate, engine: engine)
            defer { N60LiveNChannelBridgeDestroy(passBridge) }
            let (plainBridge, plainHost) = try makeBridge(rate: rate, engine: nil)
            defer { N60LiveNChannelBridgeDestroy(plainBridge) }
            XCTAssertNil(plainHost.upmixReading(), "no UPMIX stage, no reading")
            let passed = run(passBridge, rate: rate, seconds: 0.6, fed: 6)
            let plain = run(plainBridge, rate: rate, seconds: 0.6, fed: 6)
            let passReading = try XCTUnwrap(passHost.upmixReading(), "\(rate) Hz")
            XCTAssertEqual(passReading.state, .passingThrough, "\(rate) Hz")
            XCTAssertEqual(passReading.passEngagements, 1, "\(rate) Hz")
            let latency = Int(passReading.latencyFrames)
            XCTAssertEqual(latency, 1_024 << Int((log2(rate / 48_000)).rounded()), "\(rate) Hz: one STFT frame")
            // Exact from one latency after the first multichannel sample (G9): compare the last third.
            let from = passed[0].count * 2 / 3
            var worst: Float = 0
            var carried = 0
            for lane in 0..<channels {
                for t in from..<passed[lane].count {
                    worst = max(worst, abs(passed[lane][t] - plain[lane][t - latency]))
                }
                if rms(plain[lane][from...]) > 1e-3 { carried += 1 }
            }
            XCTAssertLessThan(worst, 1e-6, "\(rate) Hz: a 5.1 source passes through unchanged")
            XCTAssertEqual(carried, 6, "\(rate) Hz: the six 5.1 channels play, the other six stay silent")
        }
    }

    // MARK: E36 S15, the driver's other layouts

    /// Every channel of each driver layout reaches its own speaker through the live N-channel bridge at every rate: the
    /// input map is compiled from the driver's ring labels, and each channel carries its own level. 7.1 and 5.1.2, eight
    /// channels each, run one after the other in both directions.
    func testEveryDriverLayoutPlacesEachChannelAtEveryRate() throws {
        let order: [OutputProgramLayout] = [.threeOne, .sevenOne, .fiveOneTwo, .sevenOne, .nineOneSix,
                                            .stereo, .fiveOne, .fiveOneFour, .sevenOneFour]
        XCTAssertEqual(Set(order), Set(OutputProgramLayout.allCases))
        for next in order where next != .stereo {
            layout = next
            for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
                let (bridge, _) = try makeBridge(rate: rate, engine: nil)
                defer { N60LiveNChannelBridgeDestroy(bridge); hosts = [] }
                let levels = (0..<channels).map { Float($0 + 1) / 512 }
                let out = run(bridge, rate: rate, seconds: 16_384 / rate, fed: channels, levels: levels)
                for (lane, role) in layout.roles.enumerated() {
                    // Uniform noise in -1...1 has an RMS of 1/sqrt(3); LFE plays 10 dB up.
                    let lfe = role == .lowFrequencyEffects ? Double(Self.lfeInBandGain) : 1
                    let expected = Double(levels[lane]) * lfe / 3.0.squareRoot()
                    XCTAssertEqual(rms(out[lane].suffix(out[lane].count / 2)), expected, accuracy: expected * 0.03,
                                   "\(layout) \(role) at \(rate) Hz")
                }
                XCTAssertEqual(N60LiveNChannelBridgeGetSnapshot(bridge).renderFailures, 0, "\(layout) at \(rate) Hz")
            }
        }
    }

    // MARK: G12

    /// `upmixReading()` on a real graph: nil without the stage; the state values are the `N60_UPMIX_STATE_*` values.
    func testUpmixReadingOnARealGraph() throws {
        try requireGraduated(.upmixer)
        try skipUnderFlagsOffMatrix()
        XCTAssertEqual(UnifiedGraphUpmixReading.State.upmixing.rawValue, N60_UPMIX_STATE_UPMIXING)
        XCTAssertEqual(UnifiedGraphUpmixReading.State.toPassThrough.rawValue, N60_UPMIX_STATE_TO_PASS)
        XCTAssertEqual(UnifiedGraphUpmixReading.State.passingThrough.rawValue, N60_UPMIX_STATE_PASSING)
        XCTAssertEqual(UnifiedGraphUpmixReading.State.toUpmix.rawValue, N60_UPMIX_STATE_TO_UPMIX)
        XCTAssertNil(UnifiedGraphUpmixReading.State(rawValue: N60_UPMIX_STATE_TO_UPMIX + 1))
        let rate = 48_000.0
        let engine = try engineWithUpmixOn()
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: layout.roles))
        let program = try XCTUnwrap(try engine.makeUnifiedProgramDSP(sampleRate: rate, shape: shape, virtualSpeakers: false))
        func host(_ dsp: UnifiedGraphProgramDSP?) throws -> UnifiedGraphHost {
            var configuration = UnifiedGraphTranslator.multichannelConfiguration(
                sampleRate: rate, programChannels: channels, subwoofers: [])
            configuration.programDSP = dsp
            return try UnifiedGraphHost(spec: try configuration.makeSpec())
        }
        XCTAssertNil(try host(nil).upmixReading(), "no UPMIX stage")
        let live = try host(program)
        var reading = try XCTUnwrap(live.upmixReading())
        XCTAssertEqual(reading.state, .upmixing)
        XCTAssertEqual(reading.passMix, 0)
        // Every lane loud: crossfading to, then passing through. The fade lasts one latency (1,024 frames at 48 kHz), so
        // 128-frame blocks see it in progress.
        let small = 128
        var states: [UnifiedGraphUpmixReading.State] = []
        for b in 0..<(Int(rate) / small) {
            let input = (0..<channels).map { c in (0..<small).map { 0.05 * noise(b * small + $0, c) } }
            _ = try live.processOffline(input: input, frames: small)
            reading = try XCTUnwrap(live.upmixReading())
            if states.last != reading.state { states.append(reading.state) }
        }
        XCTAssertEqual(states, [.toPassThrough, .passingThrough])
        XCTAssertEqual(reading.passMix, 1)
        XCTAssertEqual(reading.passEngagements, 1)
    }

    /// `applyPlaybackControlConfiguration` refuses a strength that is not a number or is out of range, and keeps the
    /// configuration it had.
    func testApplyRefusesInvalidStrengthAndKeepsTheConfiguration() throws {
        let engine = try engineWithUpmixOn()
        let before = engine.playbackControlConfiguration
        for bad in [Double.nan, 1.5, -0.1, .infinity] {
            var updated = before
            updated.upmixStrength = bad
            XCTAssertThrowsError(try engine.applyPlaybackControlConfiguration(updated), "\(bad)") { error in
                guard case .invalidUpmixStrength(let value)? = error as? PlaybackControlConfigurationError else {
                    return XCTFail("\(bad): \(error)")
                }
                XCTAssertTrue(value.isNaN ? bad.isNaN : value == bad, "\(bad)")
            }
            XCTAssertEqual(engine.playbackControlConfiguration, before, "\(bad): unchanged")
        }
    }
}
