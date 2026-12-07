import CoreAudio
import XCTest
@testable import NotchSixty

/// E23 S7b: the step-down through the production `UnifiedGraphHost` at the eight standard rates (every-stage stereo, 5.1 and
/// binaural). The late-block count is injected through a wrapper of the real host (the core's render-cost hook is compiled
/// out of app builds); everything else is the production path: the coordinator, the host's shed set, the core's shed switch.
@MainActor
final class OverloadStepDownWiringTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let block = 512

    // MARK: Fakes

    /// The real host with an injected late-block counter.
    private final class LateInjectingTarget: OverloadShedTarget {
        let host: UnifiedGraphHost
        var lateBlocks: UInt64 = 0
        var lateBlocksInRebuild: UInt64 = 0
        init(host: UnifiedGraphHost) { self.host = host }
        var instanceID: GraphHostInstanceID { host.instanceID }
        func renderLoad() -> UnifiedGraphRenderLoad? {
            let real = host.renderLoad()
            return UnifiedGraphRenderLoad(
                windowBlocks: real?.windowBlocks ?? 0, meanLoad: real?.meanLoad ?? 0, peakLoad: real?.peakLoad ?? 0,
                lateBlocks: lateBlocks, lateBlocksInRebuild: lateBlocksInRebuild)
        }
        func setShedKinds(_ kinds: Set<UInt32>) throws { try host.setShedKinds(kinds) }
        func repairShed(confirming previous: Set<UInt32>) -> Set<UInt32> { host.repairShed(confirming: previous) }
        var currentShedKinds: Set<UInt32> { host.currentShedKinds }
        var stageKinds: Set<UInt32> { host.stageKinds }
    }

    private final class FakeEnvironment: OverloadStepDownEnvironment {
        var overloadTarget: OverloadShedTarget?
        var overloadContext: OverloadContextKey?
        var measurementActive = false
        var overloadOutputDevice: AudioObjectID?
    }

    /// Disarms a real `LiveTreatmentArm` and records when, relative to the shed calls.
    private final class ArmDisarmer: OverloadTreatmentDisarming {
        let arm = LiveTreatmentArm(feature: .quietZone)
        var anyTreatmentArmed: Bool { arm.isArmed }
        func disarmAllForOverload() -> [String] {
            guard arm.isArmed else { return [] }
            arm.disarm(.processingOverload)
            return ["Quiet Zone"]
        }
    }

    // MARK: Specs

    private func engine(rate: Double) throws -> AudioIOEngine {
        let output = AudioOutputDevice(
            deviceID: 9_517, uid: "overload-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "overload-out")
        var dynamics = DynamicsConfiguration()
        dynamics.spectralDenoiser.enabled = true
        dynamics.multibandCompressor.enabled = true
        dynamics.deEsser.enabled = true
        dynamics.stereoMode = .wideMono
        try engine.replaceDynamicsConfiguration(dynamics)
        return engine
    }

    private func stereoConfiguration(rate: Double) throws -> UnifiedGraphConfiguration {
        var snapshot = try engine(rate: rate).stereoTransportStartGraph(sampleRate: rate)
        return try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
    }

    private func stereoSpec(rate: Double) throws -> UnifiedGraphSpec {
        try stereoConfiguration(rate: rate).makeSpec()
    }

    private func fiveOneSpec(rate: Double) throws -> UnifiedGraphSpec {
        let layout = OutputProgramLayout.fiveOne
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: layout.roles))
        var configuration = UnifiedGraphTranslator.multichannelConfiguration(
            sampleRate: rate, programChannels: layout.roles.count, subwoofers: [])
        configuration.orderPolicy = .canonical
        configuration.programDSP = UnifiedGraphProgramDSP(stereo: try stereoConfiguration(rate: rate), shape: shape, eqMode: .linked)
        return try configuration.makeSpec()
    }

    /// The binaural session's spec with a speaker crossfeed after the binaural stage (step 3 is the only step with work).
    private func binauralSpec(rate: Double) throws -> UnifiedGraphSpec {
        var profile = HeadphoneDeviceProfileConfiguration()
        profile.programLayout = .fiveOne
        var spec = try UnifiedGraphTranslator.binauralSpec(
            asset: BinauralProfileAsset.validationStereo(sampleRate: rate), layout: .fiveOne, profile: profile,
            outputChannels: 2, sampleRate: rate, headTracking: false).get()
        let at = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_BINAURAL.rawValue }) + 1
        spec.stages.insert(UnifiedGraphStageSpec(
            kind: N60_STAGE_CROSSFEED.rawValue, stageId: UnifiedGraphConfiguration.crossfeedStageId, laneA: 0, laneB: 1,
            params: [0.5]), at: at)
        return spec
    }

    /// The stereo chain with a crosstalk-cancellation stage ahead of the output gains (G83: CROSSTALK in a step-3 chain).
    private func crosstalkSpec(rate: Double) throws -> UnifiedGraphSpec {
        var spec = try stereoSpec(rate: rate)
        let at = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_OUTPUT_GAIN.rawValue })
        spec.stages.insert(UnifiedGraphStageSpec(
            kind: N60_STAGE_CROSSTALK.rawValue, stageId: UnifiedGraphConfiguration.crosstalkStageId, laneA: 0, laneB: 1,
            params: try CrosstalkCancellerDesign.model(
                sampleRate: rate, halfAngleDegrees: 30, distanceMeters: 2, strength: 1).parameters), at: at)
        return spec
    }

    // MARK: Rendering

    private func tone(lanes: Int, from start: Int, frames: Int, rate: Double) -> [[Float]] {
        (0..<lanes).map { lane in
            (0..<frames).map { Float(0.05 * sin(2 * Double.pi * (700 + 110 * Double(lane)) * Double(start + $0) / rate)) }
        }
    }

    /// Renders `blocks` blocks of the tone through `host`, continuing from `position`; returns the output appended to `out`.
    private func render(_ host: UnifiedGraphHost, lanes: Int, rate: Double, position: inout Int, blocks: Int, into out: inout [[Float]]) throws {
        for _ in 0..<blocks {
            let result = try host.processOffline(input: tone(lanes: lanes, from: position, frames: Self.block, rate: rate), frames: Self.block)
            if out.isEmpty { out = [[Float]](repeating: [], count: result.count) }
            for lane in result.indices { out[lane] += result[lane] }
            position += Self.block
        }
    }

    private func shedStates(_ host: UnifiedGraphHost, kinds: Set<UInt32>) -> [UInt32] {
        host.stages(ofKinds: kinds).compactMap { host.shedState(stageId: $0.stageId) }
    }

    // MARK: End to end

    /// An injected overload sheds steps 1, 2 and 3 in order (read back with `n60_graph_read_shed`), the latency never moves,
    /// the output matches the same chain built without the shed stages delayed by their latency, a republish keeps them
    /// shed, and Restore all brings them back.
    private func runEndToEnd(_ makeSpec: (Double) throws -> UnifiedGraphSpec, name: String) throws {
        for rate in Self.rates {
            let spec = try makeSpec(rate)
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            let lanes = Int(spec.inputChannels)
            let latency = host.latencyFrames
            let target = LateInjectingTarget(host: host)
            let environment = FakeEnvironment()
            environment.overloadTarget = target
            environment.overloadContext = OverloadContextKey(outputDeviceUID: "overload-out", sampleRate: rate, layout: name)
            let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: nil)
            var position = 0
            var out: [[Float]] = []
            coordinator.poll()  // baseline
            try render(host, lanes: lanes, rate: rate, position: &position, blocks: 8, into: &out)

            let active = OverloadStepDownPolicy.activeSteps(in: host.stageKinds)
            XCTAssertFalse(active.isEmpty, "\(name) at \(rate) has something to shed")
            var expected: [OverloadStep] = []
            for step in OverloadStep.allCases where active.contains(step) {
                expected.append(step)
                // Late blocks in 2 of 3 polls (after the settle of the previous step) take exactly this step.
                for _ in 0..<(expected.count == 1 ? 2 : 3) {
                    target.lateBlocks += 3
                    coordinator.poll()
                    try render(host, lanes: lanes, rate: rate, position: &position, blocks: 2, into: &out)
                }
                XCTAssertEqual(coordinator.controller.takenSteps, expected, "\(name) at \(rate)")
                XCTAssertEqual(host.currentShedKinds, OverloadStepDownPolicy.shedKinds(level: step.rawValue), "\(name) at \(rate)")
                try render(host, lanes: lanes, rate: rate, position: &position, blocks: 4, into: &out)
                // Steps not reached yet still run.
                let later = OverloadStep.allCases.filter { $0 > step }.reduce(into: Set<UInt32>()) {
                    $0.formUnion(OverloadStepDownPolicy.kinds(for: $1))
                }
                XCTAssertTrue(shedStates(host, kinds: later).allSatisfy { $0 == N60_SHED_RUNNING }, "\(name) at \(rate): later steps run")
                XCTAssertEqual(host.latencyFrames, latency, "\(name) at \(rate): latency unchanged")
            }
            let shed = host.currentShedKinds
            let shedIds = host.stages(ofKinds: shed).map(\.stageId)
            XCTAssertFalse(shedIds.isEmpty)
            XCTAssertFalse(coordinator.status.pausedNames.isEmpty)
            XCTAssertNotNil(coordinator.status.notice)

            // Settle well past the fades and the longest latency, then compare with the chain built without the shed stages.
            let settleBlocks = Int(latency) / Self.block + Int(rate * 0.3) / Self.block + 4
            try render(host, lanes: lanes, rate: rate, position: &position, blocks: settleBlocks, into: &out)
            XCTAssertTrue(shedStates(host, kinds: shed).allSatisfy { $0 == N60_SHED_SHED }, "\(name) at \(rate): shed")
            var reference = spec
            reference.stages.removeAll { shed.contains($0.kind) }
            let referenceHost = try UnifiedGraphHost(spec: reference)
            defer { referenceHost.release() }
            XCTAssertLessThanOrEqual(referenceHost.latencyFrames, latency)
            var refPosition = 0
            var refOut: [[Float]] = []
            try render(referenceHost, lanes: lanes, rate: rate, position: &refPosition, blocks: position / Self.block, into: &refOut)
            // Each lane is the reference delayed by that lane's latency difference (alignment delays differ per lane in 5.1):
            // find it on a short probe, then check the last 100 ms at that delay.
            let window = Int(rate * 0.1)
            let maxDelay = Int(latency) + Self.block
            for lane in 0..<min(2, out.count) {
                let probe = 256
                var best = (delay: 0, error: Float.infinity)
                for d in 0...maxDelay {
                    var e: Float = 0
                    for n in (position - probe)..<position {
                        e = max(e, abs(out[lane][n] - refOut[lane][n - d]))
                        if e >= best.error { break }
                    }
                    if e < best.error { best = (d, e) }
                }
                var worst: Float = 0
                for n in (position - window)..<position { worst = max(worst, abs(out[lane][n] - refOut[lane][n - best.delay])) }
                XCTAssertLessThan(worst, 1e-4, "\(name) at \(rate) lane \(lane): shed output matches the chain without the stages, delayed by \(best.delay)")
            }

            // A republish (a topology change) keeps them shed with no fade-in and no latency change.
            try host.setDither([OutputDitherGroup(bits: 24, laneMask: 0b11)])
            try render(host, lanes: lanes, rate: rate, position: &position, blocks: 8, into: &out)
            XCTAssertTrue(host.spec.stages.filter { shed.contains($0.kind) }.allSatisfy { $0.flags & UInt32(N60_STAGE_FLAG_SHED) != 0 })
            XCTAssertTrue(shedStates(host, kinds: shed).allSatisfy { $0 == N60_SHED_SHED }, "\(name) at \(rate): kept shed")
            XCTAssertEqual(host.latencyFrames, latency, "\(name) at \(rate): latency unchanged after republish")
            XCTAssertEqual(host.currentSpec.stages.filter { $0.flags != 0 }.count, 0, "copies of the spec build unshed")

            // Restore all brings every stage back.
            coordinator.restoreAll()
            XCTAssertEqual(host.currentShedKinds, [])
            try render(host, lanes: lanes, rate: rate, position: &position, blocks: settleBlocks, into: &out)
            XCTAssertTrue(shedStates(host, kinds: shed).allSatisfy { $0 == N60_SHED_RUNNING }, "\(name) at \(rate): restored")
            XCTAssertEqual(host.latencyFrames, latency)
            XCTAssertNil(coordinator.status.notice)
            XCTAssertTrue(out.allSatisfy { $0.allSatisfy(\.isFinite) })
        }
    }

    func testStereoEveryStageShedsInOrderAndRestoresAtEveryRate() throws {
        try runEndToEnd(stereoSpec(rate:), name: "stereo")
    }

    func testFiveOneShedsInOrderAndRestoresAtEveryRate() throws {
        try runEndToEnd(fiveOneSpec(rate:), name: "5.1")
    }

    func testCrosstalkIsShedInStepThreeAndRestoresAtEveryRate() throws {
        try runEndToEnd({ [self] in try crosstalkSpec(rate: $0) }, name: "stereo with crosstalk")
        let host = try UnifiedGraphHost(spec: try crosstalkSpec(rate: 48_000))
        defer { host.release() }
        XCTAssertTrue(host.stageKinds.contains(N60_STAGE_CROSSTALK.rawValue))
        XCTAssertTrue(OverloadStepDownPolicy.kinds(for: .otherEnhancements).contains(N60_STAGE_CROSSTALK.rawValue))
    }

    /// G83: a shed record posted straight before a republish (the rebuild is pending, no block has rendered since) is adopted
    /// by the new graph: every stage ends shed, none is left running.
    func testAShedPostedWhileARebuildIsPendingIsAdoptedByTheNewGraph() throws {
        let rate = 48_000.0
        let host = try UnifiedGraphHost(spec: try stereoSpec(rate: rate))
        defer { host.release() }
        let kinds = OverloadStepDownPolicy.shedKinds(level: 3)
        let ids = host.stages(ofKinds: kinds).map(\.stageId)
        XCTAssertFalse(ids.isEmpty)
        try host.setShedKinds(kinds)
        try host.setDither([OutputDitherGroup(bits: 24, laneMask: 0b11)])
        var position = 0
        var out: [[Float]] = []
        try render(host, lanes: 2, rate: rate, position: &position, blocks: 120, into: &out)
        for id in ids { XCTAssertEqual(host.shedState(stageId: id), N60_SHED_SHED, "stage \(id) adopted the shed") }
        XCTAssertEqual(host.currentShedKinds, kinds.filter { n60_graph_stage_sheddable($0) != 0 })
    }

    func testBinauralShedsCrossfeedAndRestoresAtEveryRate() throws {
        try runEndToEnd(binauralSpec(rate:), name: "binaural")
    }

    // MARK: Coordinator behaviour on a real host

    func testArmedTreatmentDisarmsBeforeAnyStageIsShed() throws {
        let host = try UnifiedGraphHost(spec: try stereoSpec(rate: 48_000))
        defer { host.release() }
        let target = LateInjectingTarget(host: host)
        let environment = FakeEnvironment()
        environment.overloadTarget = target
        environment.overloadContext = OverloadContextKey(outputDeviceUID: "o", sampleRate: 48_000, layout: "stereo")
        let disarmer = ArmDisarmer()
        try disarmer.arm.arm(environment: LiveTreatmentEnvironment(
            outputDeviceUID: "o", sampleRate: 48_000, engineRunning: true, inputAvailable: true))
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: disarmer)
        coordinator.poll()
        target.lateBlocks = 1
        coordinator.poll()
        XCTAssertFalse(disarmer.arm.isArmed)
        XCTAssertEqual(disarmer.arm.lastDisarmReason, .processingOverload)
        XCTAssertEqual(host.currentShedKinds, [], "the disarm comes first; no stage is shed yet")
        XCTAssertEqual(coordinator.status.disarmedTreatments, ["Quiet Zone"])
        target.lateBlocks = 2
        coordinator.poll()
        XCTAssertEqual(host.currentShedKinds, OverloadStepDownPolicy.shedKinds(level: 1))
        coordinator.restoreAll()
        XCTAssertFalse(disarmer.arm.isArmed, "Restore all never re-arms")
    }

    /// A shed record the core dropped (refused or cancelled snapshot) is reposted once the read-back has disagreed for two
    /// polls; a record still in flight is not doubled.
    func testALostShedRecordIsRepairedAtTheSecondDisagreeingPoll() throws {
        let rate = 48_000.0
        let spec = try stereoSpec(rate: rate)
        let host = try UnifiedGraphHost(spec: spec)
        defer { host.release() }
        let target = LateInjectingTarget(host: host)
        let environment = FakeEnvironment()
        environment.overloadTarget = target
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: nil)
        var position = 0
        var out: [[Float]] = []
        coordinator.poll()
        target.lateBlocks = 1; coordinator.poll()
        target.lateBlocks = 2; coordinator.poll()
        try render(host, lanes: 2, rate: rate, position: &position, blocks: 40, into: &out)
        let stage = try XCTUnwrap(host.stages(ofKinds: OverloadStepDownPolicy.shedKinds(level: 1)).first)
        XCTAssertEqual(host.shedState(stageId: stage.stageId), N60_SHED_SHED)
        host.postShedSwitchForTesting(stageId: stage.stageId, shed: false)  // the shed set still says shed
        try render(host, lanes: 2, rate: rate, position: &position, blocks: 40, into: &out)
        XCTAssertEqual(host.shedState(stageId: stage.stageId), N60_SHED_RUNNING)
        coordinator.poll()  // first disagreement: noted, not reposted
        try render(host, lanes: 2, rate: rate, position: &position, blocks: 2, into: &out)
        XCTAssertEqual(host.shedState(stageId: stage.stageId), N60_SHED_RUNNING)
        coordinator.poll()  // second: reposted
        try render(host, lanes: 2, rate: rate, position: &position, blocks: 40, into: &out)
        XCTAssertEqual(host.shedState(stageId: stage.stageId), N60_SHED_SHED)
        XCTAssertEqual(host.repairShed(confirming: []), [])
    }

    func testMeasurementOrGeneratorHoldsTheStepDown() throws {
        let host = try UnifiedGraphHost(spec: try stereoSpec(rate: 48_000))
        defer { host.release() }
        let target = LateInjectingTarget(host: host)
        let environment = FakeEnvironment()
        environment.overloadTarget = target
        environment.measurementActive = true
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: nil)
        coordinator.poll()
        for _ in 0..<5 { target.lateBlocks += 1; coordinator.poll() }
        XCTAssertEqual(host.currentShedKinds, [])
        XCTAssertTrue(coordinator.status.held)
        XCTAssertEqual(coordinator.status.lateBlocks, 5)
    }

    func testFlagOffNeverShedsOrDisarms() throws {
        let host = try UnifiedGraphHost(spec: try stereoSpec(rate: 48_000))
        defer { host.release() }
        let target = LateInjectingTarget(host: host)
        let environment = FakeEnvironment()
        environment.overloadTarget = target
        let disarmer = ArmDisarmer()
        try disarmer.arm.arm(environment: LiveTreatmentEnvironment(
            outputDeviceUID: "o", sampleRate: 48_000, engineRunning: true, inputAvailable: true))
        let coordinator = OverloadStepDownCoordinator(enabled: false, environment: environment, treatments: disarmer)
        coordinator.poll()
        for _ in 0..<10 { target.lateBlocks += 4; coordinator.poll() }
        XCTAssertEqual(host.currentShedKinds, [])
        XCTAssertTrue(disarmer.arm.isArmed)
        XCTAssertNil(coordinator.status.notice)
        XCTAssertEqual(coordinator.status.lateBlocks, 40, "flag off still counts late blocks for diagnostics")
        XCTAssertTrue(coordinator.diagnosticsLines().first?.contains("off") == true)
    }

    func testANewHostOfTheSameContextGetsTheShedSetAndADeviceChangeClearsIt() throws {
        let spec = try stereoSpec(rate: 48_000)
        let first = try UnifiedGraphHost(spec: spec)
        defer { first.release() }
        let environment = FakeEnvironment()
        let key = OverloadContextKey(outputDeviceUID: "o", sampleRate: 48_000, layout: "stereo")
        environment.overloadContext = key
        let firstTarget = LateInjectingTarget(host: first)
        environment.overloadTarget = firstTarget
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: nil)
        coordinator.poll()
        firstTarget.lateBlocks = 1; coordinator.poll()
        firstTarget.lateBlocks = 2; coordinator.poll()
        XCTAssertEqual(first.currentShedKinds, OverloadStepDownPolicy.shedKinds(level: 1))
        // Stop, then Start on a new host (same device, rate and layout).
        environment.overloadTarget = nil
        environment.overloadContext = nil
        coordinator.poll()
        let second = try UnifiedGraphHost(spec: spec)
        defer { second.release() }
        environment.overloadTarget = LateInjectingTarget(host: second)
        environment.overloadContext = key
        coordinator.poll()
        XCTAssertEqual(second.currentShedKinds, OverloadStepDownPolicy.shedKinds(level: 1), "kept across Stop/Start")
        // A device change clears it.
        environment.overloadContext = OverloadContextKey(outputDeviceUID: "other", sampleRate: 48_000, layout: "stereo")
        coordinator.poll()
        XCTAssertEqual(second.currentShedKinds, [])
        XCTAssertNil(coordinator.status.notice)
    }

    func testProductionDisarmerDisarmsQuietZoneWithTheOverloadReason() throws {
        let engine = try engine(rate: 48_000)
        let product = ProductController(audioEngine: engine)
        XCTAssertNotNil(product.overloadStepDown, "production wiring builds the step-down")
        XCTAssertEqual(product.overloadStepDown?.enabled, FeatureFlags().isEnabled(.overloadStepDown))
        try product.activeQuietZone.arm.arm(environment: LiveTreatmentEnvironment(
            outputDeviceUID: "overload-out", sampleRate: 48_000, engineRunning: true, inputAvailable: true))
        let disarmer = ProductOverloadTreatmentDisarmer(
            quietZone: product.activeQuietZone, feedForward: nil, mimo: product.mimoTreatment)
        XCTAssertTrue(disarmer.anyTreatmentArmed)
        XCTAssertEqual(disarmer.disarmAllForOverload(), ["Quiet Zone"])
        XCTAssertEqual(product.activeQuietZone.arm.lastDisarmReason, .processingOverload)
        XCTAssertFalse(disarmer.anyTreatmentArmed)
        XCTAssertEqual(disarmer.disarmAllForOverload(), [], "disarm only: nothing armed, nothing done")
    }

    /// G82: every host gets a new instance ID, even one built right after the last was freed (where `ObjectIdentifier`
    /// could repeat the address), so the coordinator and the listener always see a restarted session as new.
    func testAHostBuiltAfterAFreedOneHasANewInstanceID() throws {
        let spec = try stereoSpec(rate: 48_000)
        var seen: [GraphHostInstanceID] = []
        for _ in 0..<8 {
            try autoreleasepool {
                let host = try UnifiedGraphHost(spec: spec)
                seen.append(host.instanceID)
                host.release()
            }
        }
        XCTAssertEqual(Set(seen).count, seen.count, "no instance ID is reused")
        XCTAssertEqual(seen, seen.sorted { $0.raw < $1.raw }, "IDs only grow")

        var added: [AudioObjectID] = []
        let listener = ProcessorOverloadListener(registration: .init(
            add: { d, _, _ in added.append(d); return true }, remove: { _, _, _ in }))
        let environment = FakeEnvironment()
        environment.overloadOutputDevice = 41
        environment.overloadContext = OverloadContextKey(outputDeviceUID: "o", sampleRate: 48_000, layout: "stereo")
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: nil, listener: listener)
        for _ in 0..<3 {
            try autoreleasepool {
                let host = try UnifiedGraphHost(spec: spec)
                environment.overloadTarget = host
                coordinator.poll()
                environment.overloadTarget = nil
                host.release()
            }
        }
        XCTAssertEqual(added, [41, 41, 41], "each new host re-registers the listener, whatever its address")
    }

    func testFlagIsRegisteredAndOffByDefault() {
        XCTAssertTrue(FeatureFlag.all.contains(.overloadStepDown))
        XCTAssertFalse(FeatureFlag.overloadStepDown.resolvedDefault)
        XCTAssertFalse(FeatureFlag.overloadStepDown.graduated)
    }
}
