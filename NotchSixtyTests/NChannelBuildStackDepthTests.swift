import XCTest
@testable import NotchSixty

/// E23 G115: the N-channel transport build holds the 73 KB `N60LiveNChannelRenderGraph` in heap storage, not as a value
/// in each frame. In Debug a by-value graph put 74-260 KB in `LiveNChannelRenderGraphCompiler.makeGraph`, the session
/// init and `N60LiveNChannelBridgeCreate`, safe on the 8 MB main thread and not on a 512 KB worker. This test runs the
/// worker-reachable steps (the compile, the input map and the bridge create) on a 512 KB thread at 384 kHz with a 5.1
/// program and eight subwoofers (the most the graph carries) and checks each uses under half of the stack.
final class NChannelBuildStackDepthTests: XCTestCase {
    private static let workerStack = 512 * 1_024

    private func plan(rate: Double) throws -> LiveNChannelOutputRoutePlan {
        func ep(_ index: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "fixture", channelIndex: index) }
        let mains: [SpeakerRoutingTemplate.Main] = [0, 1, 2, 4, 5].enumerated().map { n, lane in
            .init(lane: lane, name: "M\(lane)", endpoints: [ep(UInt32(n))])
        }
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.mainsPlusSub.build(
            mains: mains, subs: (0..<8).map { ep(UInt32(5 + $0)) }))
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 13)
        return try routing.makeLivePlan(
            programLayout: .fiveOne, availableDevices: [device], sampleRate: rate,
            selectedOutputUID: "fixture", bassManagementEnabled: true)
    }

    private func buildAndCreateBridge(rate: Double) throws {
        let storage = try LiveNChannelRenderGraphCompiler.makeGraphStorage(
            routePlan: try plan(rate: rate), sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: true))
        let labels: [AudioChannelLabel] = [
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
        ]
        let descriptions = labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        let mapped = descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), storage.value.programLayout, &inputMap)
        }
        XCTAssertTrue(mapped)
        let bridge = try XCTUnwrap(N60LiveNChannelBridgeCreateFromGraph(16_384, inputMap, storage.pointer, 0, 1))
        XCTAssertEqual(bridge.pointee.graph.sampleRate, rate)
        N60LiveNChannelBridgeDestroy(bridge)
    }

    private func assertFits(rate: Double) {
        var failure: String?
        let measured = SmallStackThread.run(stackBytes: Self.workerStack) {
            do { try self.buildAndCreateBridge(rate: rate) } catch { failure = "\(error)" }
        }
        XCTAssertNil(failure, "at \(rate)")
        print("NChannelBuildStackDepthTests: peak stack at \(rate) Hz: \(measured.peakBytes) bytes")
        XCTAssertLessThan(measured.peakBytes, Self.workerStack / 2, "graph compile and bridge create at \(rate) Hz")
    }

    func testGraphCompileAndBridgeCreateFitA512KBStackAt384kHzWithEightSubwoofers() { assertFits(rate: 384_000) }

    func testGraphCompileAndBridgeCreateFitA512KBStackAt44100HzWithEightSubwoofers() { assertFits(rate: 44_100) }

    /// The by-value create (kept for harnesses) and the pointer create build the same bridge graph.
    func testByValueAndPointerCreateAgree() throws {
        let storage = try LiveNChannelRenderGraphCompiler.makeGraphStorage(
            routePlan: try plan(rate: 48_000), sampleRate: 48_000, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: true))
        let labels: [AudioChannelLabel] = [
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
        ]
        let descriptions = labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), storage.value.programLayout, &inputMap)
        })
        let viaPointer = try XCTUnwrap(N60LiveNChannelBridgeCreateFromGraph(16_384, inputMap, storage.pointer, 0, 1))
        let viaValue = try XCTUnwrap(N60LiveNChannelBridgeCreate(16_384, inputMap, storage.value, 0, 1))
        defer { N60LiveNChannelBridgeDestroy(viaPointer); N60LiveNChannelBridgeDestroy(viaValue) }
        XCTAssertEqual(memcmp(&viaPointer.pointee.graph, &viaValue.pointee.graph, MemoryLayout<N60LiveNChannelRenderGraph>.size), 0)
    }
}
