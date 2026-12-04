import CoreAudio
import XCTest
@testable import NotchSixty

/// E23 S6b (G96): the production publish, `UnifiedGraphHost.applyOffCaller`, at the eight standard rates. A heavy
/// topology change is validated synchronously (a refusal throws with the graph and any build in flight untouched), returns
/// `.building`, keeps the old spec until its build swaps in, then renders bit-identically to `apply` of the same spec. A
/// later edit supersedes it (`.superseded`). Light edits apply synchronously. Through the engine, a live generator edit on
/// a running N-channel session commits at once and reaches the graph when the build lands.
final class UnifiedGraphOffCallerPublishTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let block = 256

    private final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Result<UnifiedGraphApplyResult, Error>] = []
        func add(_ value: Result<UnifiedGraphApplyResult, Error>) { lock.lock(); values.append(value); lock.unlock() }
        var all: [Result<UnifiedGraphApplyResult, Error>] { lock.lock(); defer { lock.unlock() }; return values }
        var results: [UnifiedGraphApplyResult?] { all.map { try? $0.get() } }
    }

    private func spec(_ rate: Double, gain: Float = 0.8, firTaps: Int = 0, firSeed: Float = 1) -> UnifiedGraphSpec {
        var stages = [
            UnifiedGraphStageSpec(kind: N60_STAGE_SANITISE.rawValue, stageId: 1, laneA: N60_LANE_ALL),
            UnifiedGraphStageSpec(kind: N60_STAGE_GAIN.rawValue, stageId: 3, laneA: N60_LANE_ALL, params: [gain]),
        ]
        if firTaps > 0 {
            var taps = [Float](repeating: 0, count: firTaps)
            taps[0] = 0.5
            for n in 1..<firTaps { taps[n] = 0.02 * firSeed * sinf(Float(n) * 0.37) * expf(-6 * Float(n) / Float(firTaps)) }
            stages.append(UnifiedGraphStageSpec(kind: N60_STAGE_FIR.rawValue, stageId: 9, laneA: N60_LANE_ALL, params: taps))
        }
        stages.append(UnifiedGraphStageSpec(kind: N60_STAGE_FINAL_METER.rawValue, stageId: 30, laneA: N60_LANE_ALL))
        return UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: UInt32(Self.block), inputChannels: 2, outputChannels: 2,
                                stages: stages, denoiserPark: nil, firScheme: UnifiedGraphFIRScheme.nonUniform)
    }

    private func input(_ index: Int) -> [[Float]] {
        (0..<2).map { lane in
            (0..<Self.block).map { n in sinf(Float(index * Self.block + n) * (0.011 + 0.005 * Float(lane))) * 0.25 }
        }
    }

    /// Renders both hosts with the same input until neither is rebuilding, plus `after` blocks; asserts every block matches.
    private func renderTogether(_ a: UnifiedGraphHost, _ b: UnifiedGraphHost, from: inout Int, after: Int, rate: Double,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        var quiet = 0
        var guardBlocks = 0
        while quiet < after, guardBlocks < 20_000 {
            let x = input(from)
            let outA = try a.processOffline(input: x, frames: Self.block)
            let outB = try b.processOffline(input: x, frames: Self.block)
            XCTAssertEqual(outA, outB, "block \(from) at \(rate) Hz", file: file, line: line)
            if outA != outB { return }
            _ = a.collect()
            _ = b.collect()
            from += 1
            guardBlocks += 1
            if a.rebuildState == 0, b.rebuildState == 0 { quiet += 1 }
        }
        XCTAssertLessThan(guardBlocks, 20_000, "rebuild never finished at \(rate) Hz", file: file, line: line)
    }

    func testHeavyEditBuildsOffTheCallerAndRendersAsApplyAtStandardRates() throws {
        for rate in Self.rates {
            let twin = try UnifiedGraphHost(spec: spec(rate))
            let host = try UnifiedGraphHost(spec: spec(rate))
            host.offCallerBuildFloats = 4096
            var index = 0
            try renderTogether(twin, host, from: &index, after: 2, rate: rate)

            // A small topology change and a gain post stay synchronous.
            let light = spec(rate, firTaps: 64)
            XCTAssertEqual(try twin.apply(light), .published)
            XCTAssertEqual(try host.applyOffCaller(light), .published, "a light build is synchronous at \(rate) Hz")
            XCTAssertEqual(host.spec, twin.spec)
            try renderTogether(twin, host, from: &index, after: 2, rate: rate)
            let gain = spec(rate, gain: 0.6, firTaps: 64)
            XCTAssertEqual(try twin.apply(gain), .posted(count: 1))
            XCTAssertEqual(try host.applyOffCaller(gain), .posted(count: 1))

            // A heavy one returns `.building`; the old spec holds until the swap.
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            let outcomes = Outcomes()
            let heavy = spec(rate, gain: 0.6, firTaps: 8192)
            XCTAssertEqual(try host.applyOffCaller(heavy, completion: { outcomes.add($0) }), .building, "at \(rate) Hz")
            XCTAssertEqual(host.spec, gain, "the old spec holds while it builds at \(rate) Hz")
            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(outcomes.results, [.published], "at \(rate) Hz")
            XCTAssertEqual(try twin.apply(heavy), .published)
            XCTAssertEqual(host.spec, twin.spec)
            XCTAssertEqual(host.latencyFrames, twin.latencyFrames)
            try renderTogether(twin, host, from: &index, after: 6, rate: rate)
            host.deferredSwapGateForTesting = nil
            twin.release()
            host.release()
        }
    }

    func testRefusedEditThrowsAtOnceAndLeavesTheBuildInFlightAtStandardRates() throws {
        for rate in Self.rates {
            let host = try UnifiedGraphHost(spec: spec(rate))
            host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            let outcomes = Outcomes()
            let wanted = spec(rate, firTaps: 1024)
            XCTAssertEqual(try host.applyOffCaller(wanted, completion: { outcomes.add($0) }), .building)

            // A duplicate stage id is refused synchronously, before anything is committed.
            var bad = spec(rate, firTaps: 512)
            bad.stages.append(UnifiedGraphStageSpec(kind: N60_STAGE_GAIN.rawValue, stageId: 3, laneA: N60_LANE_ALL, params: [0.5]))
            XCTAssertThrowsError(try host.applyOffCaller(bad)) { error in
                guard case UnifiedGraphError.coreStatus = error else { return XCTFail("unexpected \(error) at \(rate) Hz") }
            }
            XCTAssertEqual(host.spec, spec(rate), "a refusal changes nothing at \(rate) Hz")

            // The refused edit did not supersede the accepted one: it still swaps in.
            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(outcomes.results, [.published], "at \(rate) Hz")
            XCTAssertEqual(host.spec, wanted)
            host.deferredSwapGateForTesting = nil
            host.release()
        }
    }

    func testLaterEditSupersedesABuildInFlightAtStandardRates() throws {
        for rate in Self.rates {
            let host = try UnifiedGraphHost(spec: spec(rate))
            host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            let outcomes = Outcomes()
            XCTAssertEqual(try host.applyOffCaller(spec(rate, firTaps: 2048), completion: { outcomes.add($0) }), .building)
            // A later synchronous edit (the full state, as every session sends) wins.
            let later = spec(rate, gain: 0.4, firTaps: 256, firSeed: 2)
            XCTAssertEqual(try host.apply(later), .published)
            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(outcomes.results, [.superseded], "a superseded build reports it at \(rate) Hz")
            XCTAssertEqual(host.spec, later)

            // A release while it builds is a supersede too, not an error.
            let released = Outcomes()
            XCTAssertEqual(try host.applyOffCaller(spec(rate, firTaps: 512), completion: { released.add($0) }), .building)
            host.release()
            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(released.results, [.superseded], "at \(rate) Hz")
        }
    }

    func testFullRetireQueueIsCollectedAndTheSwapRetried() throws {
        let rate = 96_000.0
        let host = try UnifiedGraphHost(spec: spec(rate))
        host.offCallerBuildFloats = 0
        // Rendered rebuilds that nobody collects fill the retire queue until the core refuses a publish with QUEUE_FULL.
        var full = false
        var index = 0
        for k in 0..<256 where !full {
            do {
                try host.apply(spec(rate, firTaps: 128 + k))
            } catch UnifiedGraphError.coreStatus(N60_STATUS_QUEUE_FULL.rawValue) {
                full = true
                break
            }
            repeat {
                _ = try host.processOffline(input: input(index), frames: Self.block)
                index += 1
            } while host.rebuildState != 0
        }
        XCTAssertTrue(full, "the retire queue never filled")
        // The build's swap meets the full queue, collects and retries.
        let outcomes = Outcomes()
        let wanted = spec(rate, firTaps: 1024, firSeed: 3)
        XCTAssertEqual(try host.applyOffCaller(wanted, completion: { outcomes.add($0) }), .building)
        XCTAssertTrue(host.waitForDeferredBuilds())
        XCTAssertEqual(outcomes.results, [.published])
        XCTAssertEqual(host.spec, wanted)
        host.release()
    }

    /// E23 S9 part 2 (G101): the build, the swap and the synchronous fallback run on the host's own GCD build queue, never
    /// on Swift's cooperative pool. A host state change while the build is in flight (dither) makes the swap fall back to
    /// `applyLocked`; the completion of both a plain swap and a fallback runs on the build queue.
    func testDeferredBuildAndFallbackRunOnTheBuildQueueAtStandardRates() throws {
        for rate in Self.rates {
            let host = try UnifiedGraphHost(spec: spec(rate))
            host.offCallerBuildFloats = 0
            final class Places: @unchecked Sendable {
                private let lock = NSLock()
                private var values: [Bool] = []
                func add(_ value: Bool) { lock.lock(); values.append(value); lock.unlock() }
                var all: [Bool] { lock.lock(); defer { lock.unlock() }; return values }
            }
            let places = Places()
            let outcomes = Outcomes()
            XCTAssertFalse(UnifiedGraphHost.isOnDeferredBuildQueue)
            let first = spec(rate, firTaps: 1024)
            XCTAssertEqual(try host.applyOffCaller(first, completion: {
                places.add(UnifiedGraphHost.isOnDeferredBuildQueue); outcomes.add($0)
            }), .building)
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(host.spec, first, "at \(rate) Hz")

            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            let second = spec(rate, firTaps: 2048, firSeed: 2)
            XCTAssertEqual(try host.applyOffCaller(second, completion: {
                places.add(UnifiedGraphHost.isOnDeferredBuildQueue); outcomes.add($0)
            }), .building)
            try host.setDither([OutputDitherGroup(bits: 16, laneMask: 0b11)])  // host-adjusted spec changes: fallback
            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds())
            host.deferredSwapGateForTesting = nil
            XCTAssertEqual(outcomes.results, [.published, .published], "at \(rate) Hz")
            XCTAssertEqual(places.all, [true, true], "completions ran on the build queue at \(rate) Hz")
            host.release()
        }
    }
}

/// E23 S6b (G96): through the engine. A live generator edit on a running 5.1 N-channel session is a topology change (a new
/// GENERATOR stage); with the off-caller weight at 0 it builds off the main actor. The engine commits the edit at once and
/// the graph carries the stage once the build lands, at the eight standard rates.
@MainActor
final class LiveGraphOffCallerEngineTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    private func makeEngine(rate: Double) throws -> (AudioIOEngine, CoreAudioNChannelTransportSession) {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: 6, programPhysicalChannels: [5, 4, 3, 2, 1, 0],
            subwooferPhysicalChannels: [], subwooferCount: 0, bassManagementEnabled: false,
            speakerCalibrations: [:], subwooferCalibrations: [])
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration())
        let descriptions = Self.labels.map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration()))
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        let engine = AudioIOEngine()
        try engine.installTestingNChannelSession(session)
        return (engine, session)
    }

    func testLiveGeneratorEditBuildsOffTheMainActorAtStandardRates() throws {
        for rate in Self.rates {
            let (engine, session) = try makeEngine(rate: rate)
            let host = try XCTUnwrap(session.unifiedGraphReadback, "rate \(rate)")
            host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            let generatorId = UnifiedGraphConfiguration.generatorStageId
            XCTAssertFalse(host.spec.stages.contains { $0.stageId == generatorId })

            try engine.setLiveGenerator(SignalGeneratorSettings())
            XCTAssertNotNil(engine.liveGenerator, "the edit commits at once at \(rate) Hz")
            XCTAssertFalse(host.spec.stages.contains { $0.stageId == generatorId }, "still building at \(rate) Hz")

            gate.signal()
            XCTAssertTrue(host.waitForDeferredBuilds(), "rate \(rate)")
            XCTAssertTrue(host.spec.stages.contains { $0.stageId == generatorId }, "the build landed at \(rate) Hz")
            XCTAssertNil(engine.lastErrorDescription, "rate \(rate)")
            host.deferredSwapGateForTesting = nil
        }
    }
}
