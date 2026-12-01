import AudioToolbox
import XCTest
@testable import NotchSixty

/// E8 S16 part 5 (G18, G19, G21, G25; `e8.active-commissioning`): the commissioning aids and an accepted alignment through
/// the real engine, with a hardware-free routed session behind the engine's test seam. The held first start, the live
/// republish on mute, the confirmation that releases the hold, the controller's refusal message and an accepted alignment
/// reaching the running graph are checked on the rendered output lanes.
@MainActor
final class ActiveCommissioningEngineTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()

    override func setUp() {
        super.setUp()
        flags.setEnabled(true, for: .activeCommissioning)
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "fixture", channelIndex: i) }
    private func spec(_ hz: Double) -> CrossoverCore.FilterSpec { .init(family: .linkwitzRiley, order: 4, cornerHz: hz) }

    /// A stereo two-way: the left program lane drives a woofer and a tweeter on a 2,500 Hz crossover.
    private func twoWay() -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(speakers: [RoutedSpeaker(name: "L", source: .program(0), ways: [
            RoutedWay(name: "Woofer", endpoint: ep(0), lowPass: spec(2_500), limiter: RoutingLimiter(), role: .woofer),
            RoutedWay(name: "Tweeter", endpoint: ep(1), highPass: spec(2_500), limiter: RoutingLimiter(), role: .tweeter),
        ])])
    }

    private func device(rate: Double, channels: Int = 2) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: UInt32(channels))
    }

    private func isolatedStore() throws -> SpeakerCommissioningConfirmationStore {
        let suite = try XCTUnwrap(UserDefaults(suiteName: "E8S16P5-\(UUID().uuidString)"))
        return SpeakerCommissioningConfirmationStore(defaults: suite, key: "k")
    }

    /// An engine that knows the fixture device and has `routing` stored, idle, with an empty confirmation store.
    private func idleEngine(rate: Double, routing: SpeakerRoutingConfiguration) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "fixture")
        engine.transport.commissioningConfirmationStore = try isolatedStore()
        try engine.replaceSpeakerRoutingConfiguration(routing)
        return engine
    }

    /// Builds the routed graph exactly as `buildRoutedTransport` does after `prepareCommissioningForStart` (the one piece
    /// it adds is opening the Core Audio device) and installs it behind the test seam.
    private func startRouted(
        _ engine: AudioIOEngine, routing: SpeakerRoutingConfiguration, rate: Double, channels: Int = 2
    ) throws -> UnifiedGraphHost {
        engine.prepareCommissioningForStart(routing: routing, deviceUID: "fixture")
        let output = device(rate: rate, channels: channels)
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: [output], sampleRate: rate, selectedOutputUID: "fixture",
            bassManagementEnabled: false)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: engine.bassManagementConfiguration)
        let labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right]
        let descriptions = labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: plan, sampleRate: rate, inputs: engine.currentLiveGraphInputs)
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: output, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap, sampleRate: rate,
            unifiedGraphConfiguration: configuration)
        try engine.installTestingNChannelSession(session)
        return try XCTUnwrap(session.unifiedGraphReadback)
    }

    /// A fresh readback after a republish (the host the session renders with).
    private func host(_ engine: AudioIOEngine) throws -> UnifiedGraphHost {
        try XCTUnwrap(engine.nChannelTransportSession?.unifiedGraphReadback)
    }

    /// Renders `seconds` of a 440 Hz (woofer band) plus 8 kHz (tweeter band) program on lane 0; returns the two output lanes.
    private func render(_ host: UnifiedGraphHost, rate: Double, seconds: Double = 0.4) throws -> (woofer: [Float], tweeter: [Float]) {
        let frames = Int(rate * seconds)
        let block = 512
        var woofer: [Float] = [], tweeter: [Float] = []
        var start = 0
        while start < frames {
            let n = min(block, frames - start)
            var planar = [[Float]](repeating: [Float](repeating: 0, count: n), count: Int(host.spec.inputChannels))
            planar[0] = (0..<n).map { i in
                let t = Double(start + i) / rate
                return Float(0.15 * sin(2 * Double.pi * 440 * t) + 0.15 * sin(2 * Double.pi * 8_000 * t))
            }
            let out = try host.processOffline(input: planar, frames: n)
            let first = Int(host.spec.outputChannels) - 2
            woofer += out[first]; tweeter += out[first + 1]
            start += n
        }
        return (woofer, tweeter)
    }

    private func peak(_ x: ArraySlice<Float>) -> Float { x.reduce(0) { max($0, abs($1)) } }

    // MARK: G19: the held first start

    func testHeldFirstStartIsSilentUntilEveryWayIsConfirmedThenReleasesInTheRamp() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        for rate in [48_000.0, 384_000.0] {
            let routing = twoWay()
            let engine = try idleEngine(rate: rate, routing: routing)
            XCTAssertFalse(engine.commissioningState.holdProgramme)
            let host = try startRouted(engine, routing: routing, rate: rate)
            defer { engine.removeTestingNChannelSession() }
            // Two new ways on this device: the start prepared the hold, and the graph built from it is silent.
            XCTAssertTrue(engine.commissioningState.holdProgramme, "rate \(rate)")
            XCTAssertEqual(engine.unconfirmedCommissioningWays(deviceUID: "fixture").count, 2)
            let held = try render(host, rate: rate)
            XCTAssertEqual(peak(held.woofer[...]), 0, "held woofer at \(rate)")
            XCTAssertEqual(peak(held.tweeter[...]), 0, "held tweeter at \(rate)")

            // Confirming one way keeps the hold; confirming the last releases it through a live republish.
            let ids = routing.allWays.map(\.id)
            try engine.confirmCommissioningWays([ids[0]])
            XCTAssertTrue(engine.commissioningState.holdProgramme)
            XCTAssertEqual(peak(try render(try self.host(engine), rate: rate, seconds: 0.1).woofer[...]), 0)
            try engine.confirmCommissioningWays([ids[1]])
            XCTAssertFalse(engine.commissioningState.holdProgramme, "rate \(rate)")
            let released = try render(try self.host(engine), rate: rate, seconds: 0.4)
            let tail = Int(rate * 0.2)
            XCTAssertGreaterThan(peak(released.woofer[tail...]), 0.05, "woofer returns at \(rate)")
            XCTAssertGreaterThan(peak(released.tweeter[tail...]), 0.05, "tweeter returns at \(rate)")
            // G18: programme returns through the core's 5 ms ROUTE ramp, not a longer fade; the first sample block is
            // well under the settled level and the lane is at full level after 50 ms.
            let settled = peak(released.woofer[tail...])
            XCTAssertLessThan(peak(released.woofer[..<Int(rate * 0.0005)]), 0.5 * settled, "ramp starts low at \(rate)")
            XCTAssertGreaterThan(peak(released.woofer[Int(rate * 0.05)..<Int(rate * 0.06)]), 0.8 * settled, "ramp done by 50 ms at \(rate)")
        }
    }

    func testConfirmationsSurviveAStopAndAChangedOutputIsAskedAgain() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        _ = try startRouted(engine, routing: routing, rate: rate)
        try engine.confirmCommissioningWays(routing.allWays.map(\.id))
        engine.removeTestingNChannelSession()
        engine.prepareCommissioningForStart(routing: routing, deviceUID: "fixture")
        XCTAssertFalse(engine.commissioningState.holdProgramme)
        var moved = routing
        moved.speakers[0].ways[1].endpoint = ep(5)
        engine.prepareCommissioningForStart(routing: moved, deviceUID: "fixture")
        XCTAssertTrue(engine.commissioningState.holdProgramme)
    }

    func testFlagOffNeverHolds() throws {
        flags.setEnabled(false, for: .activeCommissioning)
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        let host = try startRouted(engine, routing: routing, rate: rate)
        defer { engine.removeTestingNChannelSession() }
        XCTAssertFalse(engine.commissioningState.holdProgramme)
        XCTAssertTrue(engine.unconfirmedCommissioningWays(deviceUID: "fixture").isEmpty)
        let out = try render(host, rate: rate)
        XCTAssertGreaterThan(peak(out.woofer[Int(rate * 0.2)...]), 0.05)
        XCTAssertGreaterThan(peak(out.tweeter[Int(rate * 0.2)...]), 0.05)
    }

    // MARK: G19: the live republish on mute

    func testMuteRepublishesTheRunningGraphAndUnmuteRestoresIt() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        for rate in Self.rates {
            let routing = twoWay()
            let engine = try idleEngine(rate: rate, routing: routing)
            _ = try startRouted(engine, routing: routing, rate: rate)
            defer { engine.removeTestingNChannelSession() }
            try engine.confirmCommissioningWays(routing.allWays.map(\.id))
            let before = try render(try host(engine), rate: rate, seconds: 0.3)
            let level = peak(before.tweeter[Int(rate * 0.15)...])
            XCTAssertGreaterThan(level, 0.05)

            var state = engine.commissioningState
            state.muted = [routing.allWays[0].id]
            try engine.setCommissioningState(state)
            let muted = try render(try host(engine), rate: rate, seconds: 0.3)
            XCTAssertEqual(peak(muted.woofer[Int(rate * 0.1)...]), 0, "woofer silent at \(rate)")
            XCTAssertEqual(peak(muted.tweeter[Int(rate * 0.1)...]), level, accuracy: level * 0.02, "tweeter untouched at \(rate)")

            state.muted = []
            try engine.setCommissioningState(state)
            let back = try render(try host(engine), rate: rate, seconds: 0.3)
            XCTAssertGreaterThan(peak(back.woofer[Int(rate * 0.1)...]), 0.05, "woofer back at \(rate)")
        }
    }

    func testStopClearsSoloAndKeepsMuteForTheNextStart() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        _ = try startRouted(engine, routing: routing, rate: rate)
        try engine.confirmCommissioningWays(routing.allWays.map(\.id))
        var state = engine.commissioningState
        state.muted = [routing.allWays[0].id]
        state.soloed = [routing.allWays[1].id]
        try engine.setCommissioningState(state)
        engine.removeTestingNChannelSession()
        engine.prepareCommissioningForStart(routing: routing, deviceUID: "fixture")
        XCTAssertEqual(engine.commissioningState.muted, [routing.allWays[0].id])
        XCTAssertTrue(engine.commissioningState.soloed.isEmpty)
    }

    // MARK: G21: the refusal message path

    func testIdentifyWithNothingRunningNamesTheReasonAndKeepsTheHold() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        engine.prepareCommissioningForStart(routing: routing, deviceUID: "fixture")   // held, idle
        XCTAssertTrue(engine.commissioningState.holdProgramme)
        let controller = SpeakerCommissioningController(host: engine)
        controller.beginCheck()
        XCTAssertEqual(controller.unconfirmed.count, 2)
        controller.identify(routing.allWays[0].id)
        XCTAssertEqual(controller.message, SpeakerIdentifyError.notRunning.localizedDescription)
        XCTAssertTrue(engine.commissioningState.holdProgramme, "programme stays held while the check cannot run")
        XCTAssertNil(engine.commissioningState.identifying)
    }

    func testIdentifyOnARunningRoutedGraphReachesTheGeneratorAndTheHoldReleases() throws {
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        _ = try startRouted(engine, routing: routing, rate: rate)
        defer { engine.removeTestingNChannelSession() }
        let controller = SpeakerCommissioningController(host: engine)
        controller.identify(routing.allWays[1].id)
        XCTAssertNil(controller.message, "a running routed graph accepts Identify")
        XCTAssertEqual(engine.commissioningState.identifying, routing.allWays[1].id)
        controller.endIdentify()
        XCTAssertNil(engine.commissioningState.identifying)
        try engine.confirmCommissioningWays(routing.allWays.map(\.id))
        controller.refresh()
        XCTAssertTrue(controller.unconfirmed.isEmpty)
        XCTAssertFalse(engine.commissioningState.holdProgramme)
    }

    // MARK: G25: an accepted alignment reaches the running graph

    func testAcceptedAlignmentReachesTheRunningGraphAndRevertRestoresIt() throws {
        let rate = 48_000.0
        var routing = twoWay()
        routing.speakers[0].ways[0].limiter = nil
        routing.speakers[0].ways[1].limiter = nil
        let engine = try idleEngine(rate: rate, routing: routing)
        _ = try startRouted(engine, routing: routing, rate: rate)
        defer { engine.removeTestingNChannelSession() }
        try engine.confirmCommissioningWays(routing.allWays.map(\.id))

        // The editor model commits to the engine exactly as the production view wires it.
        let model = SpeakerRoutingEditorModel(
            configuration: engine.speakerRoutingConfiguration ?? routing,
            context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
        var committed = 0
        model.onCommit = { configuration in
            committed += 1
            try? engine.replaceSpeakerRoutingConfiguration(configuration)
        }
        let speaker = model.configuration.speakers[0]
        let ordered = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
        let plan = SpeakerRoutingAlignmentPlan(
            speakerID: speaker.id, sampleRate: rate,
            changes: [
                .init(wayID: ordered[0].id, name: "Woofer", before: .init(ordered[0]),
                      after: .init(delayMilliseconds: 0.5, trimDB: 0, polarityInverted: false)),
                .init(wayID: ordered[1].id, name: "Tweeter", before: .init(ordered[1]),
                      after: .init(delayMilliseconds: 0, trimDB: -6, polarityInverted: true)),
            ],
            crossovers: [], warnings: [])
        let before = try render(try host(engine), rate: rate, seconds: 0.3)
        let level = peak(before.tweeter[Int(rate * 0.15)...])

        XCTAssertEqual(model.acceptAlignment(plan), .applied)
        XCTAssertGreaterThan(committed, 0, "the accept committed to the engine")
        let stored = try XCTUnwrap(engine.speakerRoutingConfiguration)
        XCTAssertEqual(stored.allWays.first { $0.id == ordered[0].id }?.delayMilliseconds ?? -1, 0.5, accuracy: 1e-9)
        let after = try render(try host(engine), rate: rate, seconds: 0.3)
        XCTAssertEqual(peak(after.tweeter[Int(rate * 0.15)...]), level * Float(pow(10, -6.0 / 20)), accuracy: level * 0.05,
                       "the running graph plays the accepted trim")
        // The tweeter's polarity is inverted: same band, opposite sign (after a fixed delay, so compare a steady 8 kHz tone).
        let tail = Int(rate * 0.25)
        var dot = 0.0
        for i in tail..<min(before.tweeter.count, after.tweeter.count) { dot += Double(before.tweeter[i]) * Double(after.tweeter[i]) }
        XCTAssertLessThan(dot, 0, "polarity inversion reached the graph")

        XCTAssertEqual(model.revertAlignment(), .applied)
        let reverted = try render(try host(engine), rate: rate, seconds: 0.3)
        XCTAssertEqual(peak(reverted.tweeter[Int(rate * 0.15)...]), level, accuracy: level * 0.05, "revert restored the graph")
    }

    // MARK: G21: a renderer that refuses live edits

    /// A host whose renderer cannot take live edits (the engine throws `configurationChangeRequiresRestart` for the same
    /// case): audio is running, the state and the hold are the engine's, and every edit is refused.
    private final class RefusingRendererHost: SpeakerCommissioningHost {
        let engine: AudioIOEngine
        var refusals = 0
        init(engine: AudioIOEngine) { self.engine = engine }
        var commissioningState: SpeakerCommissioningState { engine.commissioningState }
        var speakerRoutingConfiguration: SpeakerRoutingConfiguration? { engine.speakerRoutingConfiguration }
        var commissioningRunning: Bool { true }
        func setCommissioningState(_ state: SpeakerCommissioningState) throws {
            guard state != engine.commissioningState else { return }
            refusals += 1
            throw LiveNChannelTransportError.configurationChangeRequiresRestart
        }
        func playIdentify(way wayID: UUID) throws { refusals += 1; throw LiveNChannelTransportError.configurationChangeRequiresRestart }
        func stopIdentify() throws {}
        func unconfirmedCommissioningWays(deviceUID: String?) -> [UUID] { engine.unconfirmedCommissioningWays(deviceUID: deviceUID) }
        func confirmCommissioningWays(_ ids: [UUID]) throws { try engine.confirmCommissioningWays(ids) }
    }

    func testRefusingRendererKeepsTheHoldAndNamesTheReasonForIdentifyMuteAndSolo() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        let routing = twoWay()
        let engine = try idleEngine(rate: 48_000, routing: routing)
        engine.prepareCommissioningForStart(routing: routing, deviceUID: "fixture")
        let host = RefusingRendererHost(engine: engine)
        let controller = SpeakerCommissioningController(host: host)
        let reason = LiveNChannelTransportError.configurationChangeRequiresRestart.localizedDescription
        XCTAssertFalse(reason.isEmpty)
        let id = routing.allWays[0].id

        controller.identify(id)
        XCTAssertEqual(controller.message, reason, "the refusal reaches the user by name")
        XCTAssertNil(controller.state.identifying, "a refused Identify leaves nothing playing or marked")
        XCTAssertTrue(engine.commissioningState.holdProgramme, "programme stays held")

        controller.toggleMute(id)
        XCTAssertEqual(controller.message, reason)
        XCTAssertFalse(controller.isMuted(id), "a refused mute is not recorded")
        controller.toggleSolo(id)
        XCTAssertFalse(controller.isSoloed(id))
        XCTAssertGreaterThanOrEqual(host.refusals, 3)
        XCTAssertEqual(controller.unconfirmed.count, 2, "the check cannot be completed, so nothing is confirmed")
        XCTAssertTrue(engine.commissioningState.holdProgramme)
    }

    // MARK: Graduation: the flag defaults on, and the path runs through production wiring

    func testFlagIsGraduatedAvailableAndSwitchableOffInRelease() {
        XCTAssertTrue(FeatureFlag.all.contains(.activeCommissioning))
        XCTAssertTrue(FeatureFlag.activeCommissioning.graduated)
        let suite = UserDefaults(suiteName: "E8S16P6-\(UUID().uuidString)")!
        func release(_ arguments: [String]) -> FeatureFlags {
            FeatureFlags(known: FeatureFlag.all, defaults: suite, policy: .launchArgumentOnly, arguments: arguments, environment: [:])
        }
        XCTAssertTrue(release([]).isEnabled(.activeCommissioning), "on by default in release")
        XCTAssertFalse(release(["-NotchSixtyFeatures", "-e8.active-commissioning"]).isEnabled(.activeCommissioning), "escape hatch")
    }

    /// New three-way routing (template), roles, held first start, Identify and confirmation, accepted alignment, limiter
    /// holding, all through the editor model, the controller and the engine as production wires them, with the flag at its
    /// graduated default (no override set).
    func testThreeWayEndToEndWithTheGraduatedDefault() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        flags.resetOverrides()
        XCTAssertTrue(flags.isEnabled(.activeCommissioning), "graduated default, no override")
        for rate in [48_000.0, 384_000.0] {
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate, channels: 3)]))
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: "fixture")
            engine.transport.commissioningConfirmationStore = try isolatedStore()

            // 1. New three-way routing from the template, committed to the engine as the editor does.
            let model = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
            model.onCommit = { configuration in try? engine.replaceSpeakerRoutingConfiguration(configuration) }
            XCTAssertTrue(model.applyTemplate(
                .threeWay, mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1), ep(2)])], crossoverHz: [400, 3_000]))
            // The compiler applies the role-default limiters to a stored profile (G13), as it does at every start.
            var routing = model.configuration.applyingProtectionDefaults()
            routing.enabled = true
            try engine.replaceSpeakerRoutingConfiguration(routing)
            routing = try XCTUnwrap(engine.speakerRoutingConfiguration)

            // 2. Protection: every way has a limiter, so each can be identified and measured.
            let ways = SpeakerRoutingAlignmentPlanner.orderedWays(routing.speakers[0])
            XCTAssertEqual(ways.count, 3)
            XCTAssertTrue(ways.allSatisfy { $0.limiter != nil && $0.isProtectedMeasurementCandidate }, "rate \(rate)")

            // 3. Safe first start: programme is held and silent until every way is confirmed.
            let host = try startRouted(engine, routing: routing, rate: rate, channels: 3)
            defer { engine.removeTestingNChannelSession() }
            XCTAssertTrue(engine.commissioningState.holdProgramme, "held at start, rate \(rate)")
            func lanes(_ host: UnifiedGraphHost, amplitude: Double = 0.2) throws -> [[Float]] {
                let frames = Int(rate * 0.2)
                let block = 512
                var result = [[Float]](repeating: [], count: 3)
                var start = 0
                while start < frames {
                    let n = min(block, frames - start)
                    var planar = [[Float]](repeating: [Float](repeating: 0, count: n), count: Int(host.spec.inputChannels))
                    planar[0] = (0..<n).map { Float(amplitude * sin(2 * Double.pi * 1_000 * Double(start + $0) / rate)) }
                    let out = try host.processOffline(input: planar, frames: n).suffix(3)
                    for (i, lane) in out.enumerated() { result[i] += lane }
                    start += n
                }
                return result
            }
            let held = try lanes(host)
            XCTAssertTrue(held.allSatisfy { $0.allSatisfy { abs($0) < 1e-6 } }, "silent while held, rate \(rate)")

            // 4. Identify through the controller on the running graph, then confirm every way.
            let controller = SpeakerCommissioningController(host: engine)
            controller.identify(ways[1].id)
            XCTAssertNil(controller.message, "\(String(describing: controller.message))")
            XCTAssertEqual(engine.commissioningState.identifying, ways[1].id)
            controller.endIdentify()
            try engine.confirmCommissioningWays(ways.map(\.id))
            controller.refresh()
            XCTAssertFalse(engine.commissioningState.holdProgramme, "released after confirmation, rate \(rate)")
            let released = try lanes(try self.host(engine))
            XCTAssertGreaterThan(released[1].map(abs).max() ?? 0, 0.01, "the mid way plays after release, rate \(rate)")

            // 5. Measured alignment accepted: reaches the running graph.
            var committed = 0
            let aligner = SpeakerRoutingEditorModel(
                configuration: routing, context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
            aligner.onCommit = { configuration in committed += 1; try? engine.replaceSpeakerRoutingConfiguration(configuration) }
            let speaker = aligner.configuration.speakers[0]
            let ordered = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
            let plan = SpeakerRoutingAlignmentPlan(
                speakerID: speaker.id, sampleRate: rate,
                changes: ordered.enumerated().map { index, way in
                    .init(wayID: way.id, name: way.name, before: .init(way),
                          after: .init(delayMilliseconds: Double(index) * 0.2, trimDB: -Double(index), polarityInverted: false))
                },
                crossovers: [], warnings: [])
            XCTAssertEqual(aligner.acceptAlignment(plan), .applied)
            XCTAssertGreaterThan(committed, 0)
            let stored = try XCTUnwrap(engine.speakerRoutingConfiguration)
            XCTAssertEqual(stored.allWays.first { $0.id == ordered[2].id }?.delayMilliseconds ?? -1, 0.4, accuracy: 1e-9)

            // 6. Limiter holding: a hot programme never exceeds full scale on any way.
            let out = try lanes(try self.host(engine), amplitude: 2.0)
            XCTAssertTrue(out.allSatisfy { ($0.map(abs).max() ?? 0) <= 1.0 + 1e-6 }, "limiters hold, rate \(rate)")
        }
    }
}
