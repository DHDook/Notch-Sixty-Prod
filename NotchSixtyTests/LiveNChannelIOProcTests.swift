import CoreAudio
import XCTest
@testable import NotchSixty

/// Drives the live N-channel capture and output IOProcs with synthetic buffer
/// lists: semantic input reorder -> lanes -> physical map, at matched rates and
/// through the adaptive SRC. Since E23 T1b (G21) the bridge renders through the unified graph, the way a live session
/// hosts it (`UnifiedGraphTranslator.nChannelConfiguration`, `N60LiveNChannelBridgeAttachGraph`), not through the legacy
/// N-channel render core.
final class LiveNChannelIOProcTests: XCTestCase {
    /// Graph hosts the bridges render through; the bridge never owns the graph, so each test's bridge is destroyed
    /// (its `defer`) before `tearDown` releases the host.
    private var hosts: [UnifiedGraphHost] = []

    override func tearDown() {
        hosts = []
        super.tearDown()
    }

    private static let standardSampleRates: [Double] = [
        44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000
    ]
    private static let capacityFrames: UInt32 = 16_384
    private static let block = 256

    // The tap delivers channels in a different order from the canonical 5.1
    // layout, so the input map has to reorder them by label.
    private static let streamLabels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right,
        kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
        kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
    ]
    // Canonical 5.1 role order: FL FR C LFE SL SR.
    private static let streamToCanonical = [0, 1, 4, 5, 2, 3]
    // Program role k is wired to physical channel 5 - k.
    private static let programPhysicalChannels: [UInt32] = [5, 4, 3, 2, 1, 0]
    private static let lfeInBandGain = Float(pow(10.0, 0.5))

    private func programValue(_ role: Int) -> Float { Float(role + 1) * 0.02 }

    private func expectedPhysical() -> [Float] {
        var expected = [Float](repeating: 0, count: 6)
        for role in 0..<6 {
            let gain: Float = role == 3 ? Self.lfeInBandGain : 1
            expected[Int(Self.programPhysicalChannels[role])] = programValue(role) * gain
        }
        return expected
    }

    func testMatchedRateRoutesEverySemanticChannelToItsPhysicalOutput() throws {
        for sampleRate in Self.standardSampleRates {
            let bridge = try makeBridge(sampleRate: sampleRate, gateFrames: 512)
            defer { N60LiveNChannelBridgeDestroy(bridge) }

            capture(bridge, frames: 512)
            var output: [[Float]] = []
            for _ in 0..<40 {
                output = render(bridge, frames: Self.block)
                capture(bridge, frames: Self.block)
            }
            assertFrame(output[Self.block - 1], matches: expectedPhysical(), "\(sampleRate) Hz")

            let snapshot = N60LiveNChannelBridgeGetSnapshot(bridge)
            XCTAssertTrue(snapshot.outputGateOpen, "\(sampleRate) Hz")
            XCTAssertEqual(snapshot.renderFailures, 0, "\(sampleRate) Hz")
            XCTAssertEqual(snapshot.outputWriteFailures, 0, "\(sampleRate) Hz")
            XCTAssertEqual(snapshot.transport.underrunFrames, 0, "\(sampleRate) Hz")
            XCTAssertEqual(snapshot.transport.unsupportedBufferLayouts, 0, "\(sampleRate) Hz")
            XCTAssertEqual(snapshot.safetyLimiterEngagedSamples, 0, "\(sampleRate) Hz")
            XCTAssertEqual(snapshot.renderedFrames, UInt64(40 * Self.block), "\(sampleRate) Hz")
        }
    }

    func testAdaptiveRateLocksAndPreservesRoutingAcrossRatePairs() throws {
        let pairs: [(input: Double, output: Double)] = [
            (48_000, 96_000), (44_100, 48_000), (192_000, 48_000), (96_000, 384_000),
        ]
        for pair in pairs {
            let label = "\(pair.input) -> \(pair.output) Hz"
            let target: UInt32 = 2_048
            let gate = target + 1_024 + N60_ADAPTIVE_SRC_DEFAULT_TAPS / 2
            let bridge = try makeBridge(sampleRate: pair.output, gateFrames: gate)
            defer { N60LiveNChannelBridgeDestroy(bridge) }
            XCTAssertTrue(
                N60LiveNChannelBridgeConfigureAdaptiveSampleRate(bridge, pair.input, pair.output, target),
                label
            )

            let ratio = pair.input / pair.output
            capture(bridge, frames: Int(gate) + 512)
            var renderedTotal = 0
            var capturedTotal = 0
            var output: [[Float]] = []
            for _ in 0..<300 {
                output = render(bridge, frames: Self.block)
                renderedTotal += Self.block
                let due = Int((Double(renderedTotal) * ratio).rounded()) - capturedTotal
                if due > 0 {
                    capture(bridge, frames: due)
                    capturedTotal += due
                }
            }
            assertFrame(output[Self.block - 1], matches: expectedPhysical(), label, accuracy: 2.0e-3)

            let snapshot = N60LiveNChannelBridgeGetSnapshot(bridge)
            XCTAssertTrue(snapshot.adaptiveSampleRateEnabled, label)
            XCTAssertTrue(snapshot.outputGateOpen, label)
            XCTAssertEqual(snapshot.renderFailures, 0, label)
            XCTAssertEqual(snapshot.outputWriteFailures, 0, label)
            XCTAssertGreaterThan(snapshot.adaptiveTransportLatencyFrames, 0, label)
        }
    }

    /// E37 S2b: the clock core in program mode behind the N-channel bridge (flag e37.clock-sync). Primed audio plays at
    /// the right level and routing across rate pairs with no host times supplied (the IOProc harness stamps are invalid,
    /// so the fill loop alone steers), the snapshot maps the clock status, and a starved block re-arms the gate without a
    /// relock call.
    func testClockSyncPlaysAcrossRatePairsAndRearmsOnStarvation() throws {
        let pairs: [(input: Double, output: Double)] = [
            (48_000, 96_000), (44_100, 48_000), (192_000, 48_000), (96_000, 384_000),
        ]
        for pair in pairs {
            let label = "\(pair.input) -> \(pair.output) Hz"
            let bridge = try makeBridge(sampleRate: pair.output, gateFrames: 1)
            defer { N60LiveNChannelBridgeDestroy(bridge) }
            XCTAssertTrue(
                N60LiveNChannelBridgeConfigureClockSync(bridge, pair.input, pair.output, UInt32(Self.block), UInt32(Self.block)),
                label
            )
            XCTAssertFalse(
                N60LiveNChannelBridgeConfigureClockSync(bridge, pair.input, pair.output, UInt32(Self.block), UInt32(Self.block)),
                "a second configure is refused: \(label)"
            )
            let ratio = pair.input / pair.output
            capture(bridge, frames: 4_096)
            var renderedTotal = 0
            var capturedTotal = 0
            var output: [[Float]] = []
            for _ in 0..<300 {
                output = render(bridge, frames: Self.block)
                renderedTotal += Self.block
                let due = Int((Double(renderedTotal) * ratio).rounded()) - capturedTotal
                if due > 0 {
                    capture(bridge, frames: due)
                    capturedTotal += due
                }
            }
            assertFrame(output[Self.block - 1], matches: expectedPhysical(), label, accuracy: 2.0e-3)

            var snapshot = N60LiveNChannelBridgeGetSnapshot(bridge)
            XCTAssertTrue(snapshot.adaptiveSampleRateEnabled, label)
            XCTAssertTrue(snapshot.clockSyncEnabled, label)
            XCTAssertTrue(snapshot.outputGateOpen, label)
            XCTAssertEqual(snapshot.renderFailures, 0, label)
            XCTAssertEqual(snapshot.clock.hostTimeInvalidBlocks > 0, true, label)
            XCTAssertEqual(
                snapshot.adaptiveTransportLatencyFrames,
                UInt64(ceil(snapshot.clock.latencyFrames)),
                label
            )
            XCTAssertGreaterThan(snapshot.adaptiveTransportLatencyFrames, 0, label)

            // Starve the input: the gate re-arms and the output is silent, then audio resumes after a re-prime.
            var sawClosed = false
            for _ in 0..<400 {
                _ = render(bridge, frames: Self.block)
                if !N60LiveNChannelBridgeGetSnapshot(bridge).outputGateOpen { sawClosed = true; break }
            }
            XCTAssertTrue(sawClosed, "starvation re-arms the gate: \(label)")
            snapshot = N60LiveNChannelBridgeGetSnapshot(bridge)
            XCTAssertGreaterThan(snapshot.clock.starvedFrames, 0, label)
            capture(bridge, frames: 8_192)
            var reopened = false
            for _ in 0..<64 {
                _ = render(bridge, frames: Self.block)
                if N60LiveNChannelBridgeGetSnapshot(bridge).outputGateOpen { reopened = true; break }
            }
            XCTAssertTrue(reopened, "audio resumes after a re-prime: \(label)")
        }
    }

    // MARK: Fixtures

    /// E14 S1: a stereo app on a wider device-scoped tap. The tap delivers one channel per device channel, so the app's
    /// stereo arrives on the front pair (stream 0 and 1, labelled Left and Right) and the other channels are silent. The
    /// bridge carries those onto the FL and FR graph lanes and nothing onto the other lanes, which is what the upmixer
    /// (E14 S2) relies on to detect a stereo source. That the HAL really delivers a stereo app on the device's front pair is
    /// a bench check (E22).
    func testStereoSourceOnWideTapReachesOnlyTheFrontPairLanes() throws {
        for sampleRate in Self.standardSampleRates {
            let bridge = try makeBridge(sampleRate: sampleRate, gateFrames: 512)
            defer { N60LiveNChannelBridgeDestroy(bridge) }
            let stereo: (Int) -> Float = { stream in stream == 0 ? 0.1 : (stream == 1 ? 0.2 : 0) }
            capture(bridge, frames: 512, streamValue: stereo)
            var output: [[Float]] = []
            for _ in 0..<40 {
                output = render(bridge, frames: Self.block)
                capture(bridge, frames: Self.block, streamValue: stereo)
            }
            // Program role k (FL FR C LFE SL SR) is on physical channel 5 - k.
            var expected = [Float](repeating: 0, count: 6)
            expected[5] = 0.1
            expected[4] = 0.2
            assertFrame(output[Self.block - 1], matches: expected, "\(sampleRate) Hz")
        }
    }

    private func makeBridge(
        sampleRate: Double,
        gateFrames: UInt32
    ) throws -> UnsafeMutablePointer<N60LiveNChannelBridge> {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne,
            orderedDeviceUIDs: ["interface"],
            referenceDeviceUID: "interface",
            physicalChannelCount: 6,
            programPhysicalChannels: Self.programPhysicalChannels,
            subwooferPhysicalChannels: [],
            subwooferCount: 0,
            bassManagementEnabled: false,
            speakerCalibrations: [:],
            subwooferCalibrations: []
        )
        let graph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan,
            sampleRate: sampleRate,
            gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false)
        )
        let descriptions = Self.streamLabels.map {
            AudioChannelDescription(
                mChannelLabel: $0,
                mChannelFlags: [],
                mCoordinates: (0, 0, 0)
            )
        }
        var inputMap = N60ProgramInputMap()
        let mapped = descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), graph.programLayout, &inputMap)
        }
        XCTAssertTrue(mapped)
        let bridge = try XCTUnwrap(
            N60LiveNChannelBridgeCreate(Self.capacityFrames, inputMap, graph, gateFrames, 1)
        )
        var configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: sampleRate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false)
        ), "the 5.1 plan must render on the graph at \(sampleRate) Hz")
        configuration.maxBlockFrames = 4_096
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        XCTAssertTrue(N60LiveNChannelBridgeAttachGraph(
            bridge, try XCTUnwrap(host.rawGraph), UInt32(configuration.channelCount), configuration.maxBlockFrames))
        hosts.append(host)
        return bridge
    }

    private func capture(
        _ bridge: UnsafeMutablePointer<N60LiveNChannelBridge>,
        frames: Int,
        streamValue: ((Int) -> Float)? = nil
    ) {
        var samples = [Float](repeating: 0, count: frames * 6)
        for frame in 0..<frames {
            for stream in 0..<6 {
                samples[frame * 6 + stream] = streamValue?(stream) ?? programValue(Self.streamToCanonical[stream])
            }
        }
        var timestamp = AudioTimeStamp()
        samples.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 6,
                    mDataByteSize: UInt32(buffer.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)
                )
            )
            var unused = AudioBufferList()
            _ = N60LiveNChannelCaptureIOProc(
                0, &timestamp, &list, &timestamp, &unused, &timestamp,
                UnsafeMutableRawPointer(bridge)
            )
        }
    }

    private func render(_ bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, frames: Int) -> [[Float]] {
        var samples = [Float](repeating: -1, count: frames * 6)
        var timestamp = AudioTimeStamp()
        samples.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 6,
                    mDataByteSize: UInt32(buffer.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)
                )
            )
            var unused = AudioBufferList()
            _ = N60LiveNChannelOutputIOProc(
                0, &timestamp, &unused, &timestamp, &list, &timestamp,
                UnsafeMutableRawPointer(bridge)
            )
        }
        return (0..<frames).map { Array(samples[($0 * 6)..<($0 * 6 + 6)]) }
    }

    private func assertFrame(
        _ frame: [Float],
        matches expected: [Float],
        _ label: String,
        accuracy: Float = 1.0e-5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for physical in 0..<expected.count {
            XCTAssertEqual(
                frame[physical], expected[physical], accuracy: accuracy,
                "\(label): physical channel \(physical)", file: file, line: line
            )
        }
    }
}
