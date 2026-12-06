import CoreAudio
import XCTest
@testable import NotchSixty

/// E31 S7 part 2b (G28): a configuration snapshot restore and a Playback System switch move a running graph once, as one
/// crossfade, and no state between their first and last setter is ever heard.
@MainActor
final class FadedRestoreTests: XCTestCase {
    private typealias F = SignalPathFixtures

    // MARK: Host: the batch holds, then crossfades once

    /// A stereo unity graph whose master gain is `gain` (same topology for every gain, so outside a batch a change is a
    /// parameter post).
    private func stereoSpec(rate: Double, gain: Float) throws -> UnifiedGraphSpec {
        var snapshot = N60DSPGraphSnapshotMakeUnity(rate)
        snapshot.masterGainLinear = gain
        return try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate)).makeSpec()
    }

    /// Renders `blocks` blocks of `blockFrames` of a sine (both lanes) continuing from `phase`; returns lane 0.
    private func renderSine(
        _ host: UnifiedGraphHost, rate: Double, hz: Double, amplitude: Float, blocks: Int, blockFrames: Int,
        phase: inout Int
    ) throws -> [Float] {
        var out: [Float] = []
        for _ in 0..<blocks {
            let block = (0..<blockFrames).map { amplitude * Float(sin(2 * Double.pi * hz * Double(phase + $0) / rate)) }
            phase += blockFrames
            out += try host.processOffline(input: [block, block], frames: blockFrames)[0]
        }
        return out
    }

    private func maxStep(_ samples: ArraySlice<Float>) -> Float {
        zip(samples.dropFirst(), samples).map { abs($0 - $1) }.max() ?? 0
    }

    /// While a batch is open, the graph keeps rendering the old spec even though a loud intermediate spec was applied in
    /// between (the audio thread runs between setters); the close is one publish that fades to the final spec with no step:
    /// the largest sample-to-sample difference stays within the sine's own slope at the larger of the two levels.
    func testBatchHoldsEveryIntermediateSpecAndCrossfadesOnceWithoutAStepAtEveryRate() throws {
        let hz = 1_000.0, amplitude: Float = 0.25, blockFrames = 256
        for rate in F.rates {
            let host = try UnifiedGraphHost(spec: try stereoSpec(rate: rate, gain: 1))
            var phase = 0
            _ = try renderSine(host, rate: rate, hz: hz, amplitude: amplitude, blocks: 8, blockFrames: blockFrames, phase: &phase)
            let before = host.graphChangeCount

            XCTAssertTrue(host.beginPublishBatch(), "rate \(rate)")
            XCTAssertEqual(try host.apply(try stereoSpec(rate: rate, gain: 4)), .batched, "the loud step is held at \(rate)")
            let during = try renderSine(host, rate: rate, hz: hz, amplitude: amplitude, blocks: 4, blockFrames: blockFrames, phase: &phase)
            XCTAssertEqual(try host.applyOffCaller(try stereoSpec(rate: rate, gain: 0.5)), .batched, "rate \(rate)")
            let during2 = try renderSine(host, rate: rate, hz: hz, amplitude: amplitude, blocks: 4, blockFrames: blockFrames, phase: &phase)
            XCTAssertEqual(host.graphChangeCount, before, "nothing reached the graph while the batch was open at \(rate)")
            let heldPeak = (during + during2).map(abs).max() ?? 0
            XCTAssertLessThanOrEqual(heldPeak, amplitude * 1.001, "the intermediate +12 dB was never heard at \(rate)")
            XCTAssertGreaterThan(heldPeak, amplitude * 0.95, "the old graph kept rendering at \(rate)")

            XCTAssertEqual(try host.endPublishBatch(), .published, "rate \(rate)")
            XCTAssertEqual(host.graphChangeCount, before + 1, "one publish for the whole batch at \(rate)")
            let fadeFrames = Int((rate * 0.1).rounded())
            let blocks = fadeFrames / blockFrames + 1
            let after = try renderSine(host, rate: rate, hz: hz, amplitude: amplitude, blocks: blocks, blockFrames: blockFrames, phase: &phase)
            let all = during2 + after
            let slope = Float(2 * Double.pi * hz / rate) * amplitude
            XCTAssertLessThanOrEqual(maxStep(all[...]), slope * 1.05 + 1e-5, "no step across the change at \(rate)")
            let tailPeak = after.suffix(blockFrames * 2).map(abs).max() ?? 0
            XCTAssertEqual(tailPeak, amplitude * 0.5, accuracy: amplitude * 0.01, "the final spec renders after the fade at \(rate)")
            XCTAssertLessThanOrEqual(after.map(abs).max() ?? 0, amplitude * 1.001, "the fade never swells at \(rate)")
            host.release()
        }
    }

    func testBatchRulesRefusalNestingAndAnUnchangedEnd() throws {
        let rate = 48_000.0
        let host = try UnifiedGraphHost(spec: try stereoSpec(rate: rate, gain: 1))
        defer { host.release() }
        // Nothing held: the close publishes nothing.
        XCTAssertTrue(host.beginPublishBatch())
        XCTAssertEqual(try host.endPublishBatch(), .unchanged)
        // Nested: only the outermost close publishes; a spec equal to the running one at the end publishes nothing.
        let before = host.graphChangeCount
        XCTAssertTrue(host.beginPublishBatch())
        XCTAssertTrue(host.beginPublishBatch())
        _ = try host.apply(try stereoSpec(rate: rate, gain: 0.5))
        XCTAssertEqual(try host.endPublishBatch(), .batched)
        XCTAssertTrue(host.publishBatchOpen)
        _ = try host.apply(try stereoSpec(rate: rate, gain: 1))
        XCTAssertEqual(try host.endPublishBatch(), .unchanged, "back to the running spec: nothing to publish")
        XCTAssertFalse(host.publishBatchOpen)
        XCTAssertEqual(host.graphChangeCount, before)
        // A spec the core refuses throws inside a batch too, and the spec held before it is the one published.
        XCTAssertTrue(host.beginPublishBatch())
        _ = try host.apply(try stereoSpec(rate: rate, gain: 0.5))
        var bad = try stereoSpec(rate: rate, gain: 0.5)
        bad.sampleRate = 1
        XCTAssertThrowsError(try host.apply(bad))
        XCTAssertEqual(try host.endPublishBatch(), .published)
        XCTAssertEqual(host.spec, try stereoSpec(rate: rate, gain: 0.5))
        // A host that carries an EXTERNAL resource (the hosted Quiet Zone feed) publishes in step.
        host.retainedResource = NSObject()
        XCTAssertFalse(host.beginPublishBatch())
        XCTAssertFalse(host.publishBatchOpen)
    }

    /// A heavy final spec builds off the caller and still swaps in once; an in-step publish (MIMO or hosted Quiet Zone)
    /// goes out at once inside a batch and drops what the batch held; a post-only edit is refused under a batch; a dither
    /// change under a batch joins the batch's one publish; a spec that cannot replace the graph is refused by the setter.
    func testBatchEdgesHeavyBuildInStepPublishPostOnlyAndDither() throws {
        let rate = 96_000.0
        let host = try UnifiedGraphHost(spec: try stereoSpec(rate: rate, gain: 1))
        defer { host.release() }
        host.offCallerBuildFloats = 0
        var before = host.graphChangeCount
        XCTAssertTrue(host.beginPublishBatch())
        XCTAssertEqual(try host.applyOffCaller(try stereoSpec(rate: rate, gain: 2)), .batched)
        XCTAssertEqual(try host.apply(try stereoSpec(rate: rate, gain: 0.5)), .batched)
        XCTAssertEqual(try host.endPublishBatch(), .building, "a heavy spec builds off the caller")
        XCTAssertTrue(host.waitForDeferredBuilds())
        XCTAssertEqual(host.graphChangeCount, before + 1)
        XCTAssertEqual(host.spec, try stereoSpec(rate: rate, gain: 0.5))
        host.offCallerBuildFloats = UnifiedGraphHost.defaultOffCallerBuildFloats

        before = host.graphChangeCount
        XCTAssertTrue(host.beginPublishBatch())
        _ = try host.apply(try stereoSpec(rate: rate, gain: 2))
        XCTAssertNotEqual(try host.apply(try stereoSpec(rate: rate, gain: 0.25), bypassingBatch: true), .batched)
        XCTAssertEqual(host.graphChangeCount, before + 1, "the in-step publish went out inside the batch")
        XCTAssertThrowsError(try host.applyPostOnly(try stereoSpec(rate: rate, gain: 0.3))) {
            XCTAssertEqual($0 as? UnifiedGraphError, .requiresRebuild)
        }
        var wrongRate = try stereoSpec(rate: rate, gain: 0.5)
        wrongRate.sampleRate = 48_000
        XCTAssertThrowsError(try host.apply(wrongRate), "a spec for another rate is refused by the setter that sent it")
        try host.setDither([OutputDitherGroup(bits: 24, laneMask: 0b11)])
        XCTAssertEqual(host.graphChangeCount, before + 1, "dither joins the batch")
        XCTAssertEqual(try host.endPublishBatch(), .published)
        XCTAssertEqual(host.graphChangeCount, before + 2)
        XCTAssertEqual(host.currentSpec, try stereoSpec(rate: rate, gain: 0.25), "the held spec was dropped by the in-step publish")
        XCTAssertTrue(host.appliedSpec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue }, "the batch publish carries the dither")
    }

    // MARK: Engine: a restore and a Playback System switch on a running session

    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    private var bassOn: BassManagementConfiguration {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        return bass
    }

    private func makeEngine(rate: Double) throws -> (AudioIOEngine, CoreAudioNChannelTransportSession) {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: 7, programPhysicalChannels: [5, 4, 3, N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED, 1, 0],
            subwooferPhysicalChannels: [6], subwooferCount: 1, bassManagementEnabled: true,
            speakerCalibrations: [:], subwooferCalibrations: [nil])
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bassOn)
        let descriptions = Self.labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bassOn))
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        let engine = AudioIOEngine()
        try engine.replaceBassManagementConfiguration(bassOn)
        try engine.installTestingNChannelSession(session)
        return (engine, session)
    }

    private struct Rig {
        let engine: AudioIOEngine
        let session: CoreAudioNChannelTransportSession
        let host: UnifiedGraphHost
        let profiles: ProductProfileController
        let snapshots: ConfigurationSnapshotService
        let root: URL
    }

    private func rig(rate: Double) throws -> Rig {
        let (engine, session) = try makeEngine(rate: rate)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E31S7b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        let store = ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json"))
        let snapshots = ConfigurationSnapshotService(engine: engine, profiles: profiles, store: store)
        let host = try XCTUnwrap(session.unifiedGraphReadback, "rate \(rate)")
        return Rig(engine: engine, session: session, host: host, profiles: profiles, snapshots: snapshots, root: root)
    }

    private func tearDown(_ rig: Rig) {
        rig.engine.removeTestingNChannelSession()
        try? FileManager.default.removeItem(at: rig.root)
    }

    /// Edits two system domains (two publishes outside a batch): the crossover and the output gain.
    /// `throughEngine`: set the crossover on the engine only, so a saved (and selected) Playback System keeps its own value.
    private func edit(_ rig: Rig, crossover: Double, outputDB: Double, throughEngine: Bool = false) throws {
        var bass = rig.engine.bassManagementConfiguration
        bass.frequencyHz = crossover
        if throughEngine {
            try rig.engine.replaceBassManagementConfiguration(bass)
        } else {
            try rig.profiles.replaceSelectedSystemBassManagement(bass)
        }
        var gain = rig.engine.gainConfiguration
        gain.outputGainDB = outputDB
        try rig.engine.replaceGainConfiguration(gain)
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
    }

    private func changes(_ rig: Rig, during action: () throws -> Void) rethrows -> UInt64 {
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
        let before = rig.host.graphChangeCount
        try action()
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
        return rig.host.graphChangeCount - before
    }

    func testSnapshotRestoreIsOnePublishOnARunningSessionAtEveryRate() throws {
        for rate in F.rates {
            let rig = try rig(rate: rate)
            defer { tearDown(rig) }
            try edit(rig, crossover: 90, outputDB: -3)
            let saved = rig.snapshots.save(named: "A")
            let specAtSave = rig.host.spec
            let editChanges = try changes(rig) { try edit(rig, crossover: 120, outputDB: -8) }
            XCTAssertEqual(editChanges, 2, "two setters outside a batch are two publishes at \(rate)")

            let restoreChanges = try changes(rig) { try rig.snapshots.restore(saved.id) }
            XCTAssertEqual(restoreChanges, 1, "the restore is one publish at \(rate)")
            XCTAssertEqual(rig.host.spec, specAtSave, "the restored graph is the saved one at \(rate)")
            XCTAssertFalse(rig.host.publishBatchOpen, "rate \(rate)")
            XCTAssertTrue(rig.engine.nChannelTransportSession === rig.session, "rate \(rate)")
            XCTAssertEqual(rig.engine.lifecycleState, .running, "rate \(rate)")
        }
    }

    func testPlaybackSystemSwitchIsOnePublishOnARunningSessionAtEveryRate() throws {
        for rate in F.rates {
            let rig = try rig(rate: rate)
            defer { tearDown(rig) }
            try edit(rig, crossover: 90, outputDB: -3)
            let first = rig.profiles.saveCurrentSystemProfile(named: "Ninety")
            let specFirst = rig.host.spec
            try edit(rig, crossover: 120, outputDB: -8, throughEngine: true)
            let second = rig.profiles.saveCurrentSystemProfile(named: "One twenty")
            let specSecond = rig.host.spec

            let toFirst = changes(rig) { rig.profiles.selectSystemProfile(first) }
            XCTAssertNil(rig.profiles.lastErrorDescription, "rate \(rate)")
            XCTAssertEqual(toFirst, 1, "the switch is one publish at \(rate)")
            XCTAssertEqual(rig.host.spec, specFirst, "rate \(rate)")
            let toSecond = changes(rig) { rig.profiles.selectSystemProfile(second) }
            XCTAssertEqual(toSecond, 1, "the switch back is one publish at \(rate)")
            XCTAssertEqual(rig.host.spec, specSecond, "rate \(rate)")
            let again = changes(rig) { rig.profiles.selectSystemProfile(second) }
            XCTAssertEqual(again, 0, "switching to the running system publishes nothing at \(rate)")
            XCTAssertFalse(rig.host.publishBatchOpen, "rate \(rate)")
        }
    }

    /// The restore renders without a step: a 200 Hz tone through every program lane, with the restore landing between two
    /// render blocks, keeps each output lane's largest sample-to-sample difference within what the lane shows in its steady
    /// state before and after (a hard switch of the -8 to -3 dB output gain at a peak would step by about a third of it).
    func testRestoreHasNoStepAcrossTheChangeAtEveryRate() throws {
        let hz = 200.0, amplitude: Float = 0.2, blockFrames = 256
        for rate in F.rates {
            let rig = try rig(rate: rate)
            defer { tearDown(rig) }
            try edit(rig, crossover: 90, outputDB: -3)
            let saved = rig.snapshots.save(named: "A")
            try edit(rig, crossover: 120, outputDB: -8)
            let inputs = Int(rig.host.inputChannels)
            var phase = 0
            func render(_ seconds: Double) throws -> [[Float]] {
                let blocks = Int((rate * seconds / Double(blockFrames)).rounded(.up))
                var lanes = [[Float]](repeating: [], count: Int(rig.host.outputChannels))
                for _ in 0..<blocks {
                    let block = (0..<blockFrames).map { amplitude * Float(sin(2 * Double.pi * hz * Double(phase + $0) / rate)) }
                    phase += blockFrames
                    let out = try rig.host.processOffline(input: Array(repeating: block, count: inputs), frames: blockFrames)
                    for lane in lanes.indices { lanes[lane] += out[lane] }
                }
                return lanes
            }
            let steadyBefore = try render(0.3)
            try rig.snapshots.restore(saved.id)
            let across = try render(0.1)
            let steadyAfter = try render(0.05)
            for lane in steadyBefore.indices {
                let tail = steadyBefore[lane].suffix(Int(rate * 0.02))
                let bound = max(maxStep(tail), maxStep(steadyAfter[lane][...])) * 1.1 + 1e-5
                let transition = Array(tail.suffix(1)) + across[lane]
                XCTAssertLessThanOrEqual(maxStep(transition[...]), bound, "lane \(lane) has no step at \(rate)")
            }
        }
    }
}
