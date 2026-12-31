import AudioToolbox
import CoreAudio
import XCTest
@testable import NotchSixty

/// E37 S6: the clock sync path end to end through production wiring at the eight standard rates. A two-way speaker pair
/// is routed across two simulated DACs (woofers on "main", tweeters on "sat"); the engine builds the routed graph and the
/// session builds the satellite path (eligibility, layout, tee, controller) exactly as a routed start does, with a fake
/// Core Audio driver in place of the HAL. The test then plays both devices' IOProcs from simulated device clocks:
/// - the first satellite report re-aligns the running graph to the device latencies (G21, through the engine callback);
/// - the satellite locks, the offset is measured over a simulated loopback and stored, and the graph is re-aligned with it;
/// - the Lab's aggregate clock device is the live route plan's reference (G26), also after a clock master change;
/// - on a shared clock the follower engages its bit-exact bypass.
/// `measureAggregateOffset` (G23) runs through the same engine with an injected aggregate transport.
@MainActor
final class ClockSyncEndToEndTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()

    override func setUp() async throws {
        flags.setEnabled(true, for: .clockSync)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        flags.resetOverrides()
    }

    // MARK: Fixture

    private static func device(id: AudioDeviceID, uid: String, rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: uid, nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)
    }

    /// Left and right two-way speakers: woofers on "main" outputs 1 and 2, tweeters on "sat" outputs 1 and 2. Outputs 3
    /// and 4 of each device are spare (the loopback cables go there). Every way has a limiter, so the Lab may measure it.
    private static func splitRouting() -> SpeakerRoutingConfiguration {
        var routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 0),
                                                             PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: 0)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 1),
                                                              PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: 1)])],
            crossoverHz: [2_000])!
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices {
                routing.speakers[s].ways[w].limiter = RoutingLimiter(ceilingDB: -3, lookAheadMilliseconds: 1)
            }
        }
        return routing
    }

    private static func spareCables() -> DeviceOffsetLoopbackSetup {
        DeviceOffsetLoopbackSetup(
            inputDeviceUID: "loopback", inputChannelA: 0, inputChannelB: 1,
            outputs: [.init(deviceUID: "main", channel: 3, isSpare: true), .init(deviceUID: "sat", channel: 3, isSpare: true)])
    }

    /// The HAL's reported timing of each device, in whole frames at `rate` so the simulated loopback places samples exactly.
    private static func timings(rate: Double) -> [AudioDeviceID: SatelliteOutputTiming] {
        [10: SatelliteOutputTiming(latencySeconds: (0.0011 * rate).rounded() / rate, leadSeconds: 0.006),
         11: SatelliteOutputTiming(latencySeconds: (0.0023 * rate).rounded() / rate, leadSeconds: 0.004)]
    }

    struct Running {
        let engine: AudioIOEngine
        let session: CoreAudioNChannelTransportSession
        let output: SatelliteOutputController
        let driver: FakeSatelliteDriver
    }

    /// An engine with the split routing on "main" and "sat", started through the session's test seam with the satellite
    /// path on a fake driver; the engine's satellite callback is wired as `buildRoutedTransport` wires it.
    static func start(rate: Double, satelliteBuffer: UInt32 = 480) throws -> Running {
        let devices = [Self.device(id: 10, uid: "main", rate: rate), Self.device(id: 11, uid: "sat", rate: rate)]
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: devices))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "main")
        let routing = Self.splitRouting()
        try engine.replaceSpeakerRoutingConfiguration(routing)
        let output = try XCTUnwrap(engine.selectedOutputDevice)
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: engine.outputDevices, sampleRate: rate, selectedOutputUID: output.uid,
            bassManagementEnabled: false)
        XCTAssertTrue(plan.usesMultiplePhysicalDevices)
        XCTAssertEqual(plan.referenceDeviceUID, "main")
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: engine.bassManagementConfiguration)
        let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: plan, sampleRate: rate, inputs: engine.currentLiveGraphInputs)
        let driver = FakeSatelliteDriver()
        driver.devices = devices
        driver.buffer = satelliteBuffer
        driver.timings = Self.timings(rate: rate)
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: output, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap, sampleRate: rate,
            unifiedGraphConfiguration: configuration, satelliteDriver: driver)
        try engine.installTestingNChannelSession(session)
        engine.observeSatelliteChanges(of: session)
        let satellites = try XCTUnwrap(session.satelliteOutput, "the flagged two-device route runs the satellite path")
        XCTAssertEqual(driver.log, ["create 11", "start 11"])
        return Running(engine: engine, session: session, output: satellites, driver: driver)
    }

    /// Lets the main queue run what the controller dispatched (its satellite report).
    private func drainMainQueue() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
    }

    /// The running graph's output delay per device (frames), from the configuration the session last published.
    private func deviceDelays(_ session: CoreAudioNChannelTransportSession) throws -> [String: [Double]] {
        let outputs = try XCTUnwrap(session.publishedGraphConfiguration?.routing?.outputs)
        let endpoints = Self.splitRouting().outputEndpoints
        XCTAssertEqual(outputs.count, endpoints.count)
        var out: [String: [Double]] = [:]
        for (index, lane) in outputs.enumerated() { out[endpoints[index].deviceUID, default: []].append(lane.delayFrames) }
        return out
    }

    /// The master's outputs wait for the later satellite (the compiler delays the earlier device by the difference).
    private func assertAligned(_ run: Running, rate: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let applied = run.output.appliedDeviceLatencySeconds
        let main = try XCTUnwrap(applied["main"], file: file, line: line)
        let sat = try XCTUnwrap(applied["sat"], file: file, line: line)
        XCTAssertGreaterThan(sat, main, "\(rate)", file: file, line: line)
        let delays = try deviceDelays(run.session)
        for d in delays["main"] ?? [] { XCTAssertEqual(d, (sat - main) * rate, accuracy: 1e-3, "\(rate)", file: file, line: line) }
        for d in delays["sat"] ?? [] { XCTAssertEqual(d, 0, accuracy: 1e-9, "\(rate)", file: file, line: line) }
    }

    // MARK: End to end at the eight rates

    func testRoutingLockOffsetCompensationAndBypassThroughProductionWiringAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.clockSync)
        for rate in Self.rates {
            let run = try Self.start(rate: rate)
            defer { run.engine.removeTestingNChannelSession() }

            // G21: the satellite report reaches the engine after start and re-aligns the running graph (estimated: the HAL
            // latencies and the path latency, no measured residual yet).
            XCTAssertTrue(run.output.appliedDeviceLatencySeconds.isEmpty, "\(rate): nothing applied before the report")
            await drainMainQueue()
            XCTAssertEqual(run.output.appliedDeviceLatencySeconds, run.engine.deviceLatencyCompensation(session: run.session),
                           "\(rate)")
            try assertAligned(run, rate: rate)

            // Lock: both devices on one clock, the satellite's buffers on their own grid 0.25 s after the master's.
            let hiddenFrames = (0.0007 * rate).rounded()
            let rig = try XCTUnwrap(SatelliteRig(
                session: run.session, output: run.output, rate: rate, masterBuffer: 512, satelliteBuffer: 480,
                satelliteOffsetFrames: Int((0.25 * rate).rounded()), satellitePpm: 0,
                masterAirFrames: Int((0.0011 * rate).rounded()),
                satelliteAirFrames: Int((0.0023 * rate).rounded() + hiddenFrames)))
            let lockedAt = rig.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED }
            XCTAssertNotNil(lockedAt, "\(rate): the satellite never locked")
            XCTAssertGreaterThanOrEqual(lockedAt ?? 0, 3, "\(rate): locked before the lock window")

            // The master ran 0.25 s alone before the satellite's first block; what it pushed meanwhile overflowed the ring
            // but is start-up fill, not an overrun (G30). From lock on nothing may be lost.
            let atLock = try XCTUnwrap(run.output.reports().first)
            XCTAssertEqual(atLock.overruns, 0, "\(rate): the master's start-up pushes counted as overruns")
            // Q13: a "spare" cable on a speaker channel is refused before anything plays.
            var onSpeaker = Self.spareCables()
            onSpeaker.outputs[1].channel = 0
            do {
                _ = try await run.engine.measureDeviceOffset(satelliteUID: "sat", setup: onSpeaker, recorder: rig)
                XCTFail("\(rate): measured over a speaker channel")
            } catch {
                XCTAssertEqual(error as? DeviceOffsetLoopbackSetup.CableRefusal, .spareChannelInUse(deviceUID: "sat", channel: 0))
            }

            // The offset over the simulated loopback: the stored residual is what the reports miss (the hidden 0.7 ms).
            let record = try await run.engine.measureDeviceOffset(satelliteUID: "sat", setup: Self.spareCables(), recorder: rig)
            XCTAssertEqual(record.masterUID, "main")
            XCTAssertEqual(record.satelliteUID, "sat")
            XCTAssertEqual(record.masterRate, rate)
            XCTAssertEqual(record.residualSeconds * rate, hiddenFrames, accuracy: 1, "\(rate)")
            XCTAssertEqual(run.engine.outputDeviceProfileConfiguration?.deviceOffsets?.records.count, 1, "\(rate)")
            XCTAssertEqual(run.engine.outputDeviceProfileConfiguration?.deviceOffsets?.loopback, Self.spareCables())

            // Compensated: the running graph now includes the measured residual.
            let entries = run.engine.deviceLatencyEntries(session: run.session)
            XCTAssertEqual(entries["sat"]?.measured, true, "\(rate)")
            XCTAssertEqual(run.output.appliedDeviceLatencySeconds, DeviceLatencyCompensation.seconds(entries), "\(rate)")
            try assertAligned(run, rate: rate)

            // G26: the Lab's aggregate clock device (its carrier plan's reference) is the live route plan's reference.
            try assertLabClockDeviceMatchesLiveReference(run.engine, rate: rate, liveReference: run.session.routePlan.referenceDeviceUID)

            // Bypass on the shared clock: no ratio to follow, so the follower hands over to the bit-exact copy.
            let bypassAt = rig.run(until: 70) { $0.followerState == N60_CLOCK_STATE_BYPASS }
            XCTAssertNotNil(bypassAt, "\(rate): no bypass on a shared clock")
            let report = try XCTUnwrap(run.output.reports().first)
            XCTAssertEqual(report.underruns + report.overruns, atLock.underruns + atLock.overruns, "\(rate)")
            XCTAssertEqual(report.lockCount, 1, "\(rate): never lost lock")
            XCTAssertEqual(report.staleGeneration, 0, "\(rate): nothing restarted")
        }
    }

    /// A satellite on its own drifting clock locks through the same wiring, at the ratio its drift implies.
    func testADriftingSatelliteLocksThroughProductionWiringAtEveryRate() async throws {
        try requireGraduated(.clockSync)
        try requireGraduated(.clockSync)
        for rate in Self.rates {
            let run = try Self.start(rate: rate)
            defer { run.engine.removeTestingNChannelSession() }
            let rig = try XCTUnwrap(SatelliteRig(
                session: run.session, output: run.output, rate: rate, masterBuffer: 512, satelliteBuffer: 480,
                satelliteOffsetFrames: 1_000, satellitePpm: 37, masterAirFrames: 0, satelliteAirFrames: 0))
            let lockedAt = rig.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED }
            XCTAssertNotNil(lockedAt, "\(rate)")
            _ = rig.run(until: 8) { _ in false }
            let report = try XCTUnwrap(run.output.reports().first)
            XCTAssertEqual(report.followerState, N60_CLOCK_STATE_LOCKED, "\(rate)")
            XCTAssertEqual(report.ratioPpm, -37 / (1 + 37e-6), accuracy: 0.5, "\(rate)")
            XCTAssertEqual(report.underruns + report.overruns, 0, "\(rate)")
        }
    }

    // MARK: Graduation

    /// With no override at all the flag is on (graduated), and a routed start builds the satellite path; switching the
    /// flag off still gives the aggregate path (`-NotchSixtyFeatures -e37.clock-sync`).
    func testGraduatedFlagDefaultsOnAndTheRoutedStartUsesSatellitesWithoutAnyOverride() throws {
        flags.resetOverrides()
        XCTAssertTrue(FeatureFlag.all.contains(.clockSync))
        XCTAssertTrue(FeatureFlag.clockSync.graduated)
        guard flags.isEnabled(.clockSync) else { throw XCTSkip("graduated flags are switched off in this run") }
        let run = try Self.start(rate: 48_000)
        defer { run.engine.removeTestingNChannelSession() }
        let rig = try XCTUnwrap(SatelliteRig(
            session: run.session, output: run.output, rate: 48_000, masterBuffer: 512, satelliteBuffer: 480,
            satelliteOffsetFrames: 1_000, satellitePpm: 37, masterAirFrames: 0, satelliteAirFrames: 0))
        XCTAssertNotNil(rig.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED })
        XCTAssertEqual(try XCTUnwrap(run.engine.clockSyncTransportSummary).value, "1 of 1 locked")
        flags.setEnabled(false, for: .clockSync)
        XCTAssertFalse(flags.isEnabled(.clockSync), "an explicit off still wins")
    }

    // MARK: G28

    /// A satellite 250 ppm off the master locks (the follower takes it) and the engine raises the implausible-drift alarm
    /// that the Dashboard attention item and the Transport page show; an ordinary 37 ppm satellite raises none.
    func testImplausibleDriftRaisesTheEngineAlarmThroughProductionWiring() throws {
        try requireGraduated(.clockSync)
        try requireGraduated(.clockSync)
        for (ppm, alarmed) in [(250.0, true), (37.0, false)] {
            let run = try Self.start(rate: 48_000)
            defer { run.engine.removeTestingNChannelSession() }
            XCTAssertNil(run.engine.clockDriftAlarm, "nothing locked yet")
            let rig = try XCTUnwrap(SatelliteRig(
                session: run.session, output: run.output, rate: 48_000, masterBuffer: 512, satelliteBuffer: 480,
                satelliteOffsetFrames: 1_000, satellitePpm: ppm, masterAirFrames: 0, satelliteAirFrames: 0))
            XCTAssertNotNil(rig.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED }, "\(ppm) ppm")
            let summary = try XCTUnwrap(run.engine.clockSyncTransportSummary)
            XCTAssertEqual(summary.value, "1 of 1 locked")
            if alarmed {
                let alarm = try XCTUnwrap(run.engine.clockDriftAlarm)
                XCTAssertTrue(alarm.hasPrefix("sat runs -250 ppm from the master"), alarm)
                XCTAssertEqual(summary.detail, alarm)
            } else {
                XCTAssertNil(run.engine.clockDriftAlarm)
                XCTAssertTrue(summary.detail.hasPrefix("Largest correction -37."), summary.detail)
            }
            flags.setEnabled(false, for: .clockSync)
            XCTAssertNil(run.engine.clockDriftAlarm, "flag off: no alarm")
            XCTAssertNil(run.engine.clockSyncTransportSummary)
            flags.setEnabled(true, for: .clockSync)
        }
    }

    // MARK: E38 I6 G35

    /// Processing off (the user's Stop with the hold allowed) on a two-device route: the master and satellite IOProcs
    /// keep running silent, the satellite stays locked and is not restarted, the implausible-drift alarm stays raised
    /// while held, and Start resumes the same session with no relock. The offset probe is off while held (the master
    /// IOProc skips it once the hold is latched): a measurement ends the hold first (`takeDeviceFromProcessingOffHold`).
    func testProcessingOffHoldKeepsTheSatelliteLockAndTheDriftAlarmThroughProductionWiring() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        let run = try Self.start(rate: 48_000)
        defer { run.engine.removeTestingNChannelSession() }
        let rig = try XCTUnwrap(SatelliteRig(
            session: run.session, output: run.output, rate: 48_000, masterBuffer: 512, satelliteBuffer: 480,
            satelliteOffsetFrames: 1_000, satellitePpm: 250, masterAirFrames: 0, satelliteAirFrames: 0))
        XCTAssertNotNil(rig.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED })
        let alarm = try XCTUnwrap(run.engine.clockDriftAlarm)

        run.engine.transport.processingOffHoldAllowed = true
        run.engine.switchProcessingOff()
        XCTAssertTrue(run.engine.isRunningSilentWhileOff, "the session stays up, silent")
        XCTAssertTrue(run.session.outputSilenced)
        rig.run(until: 10) { _ in false }
        let held = try XCTUnwrap(run.output.reports().first)
        XCTAssertEqual(held.followerState, N60_CLOCK_STATE_LOCKED, "still locked while held")
        XCTAssertEqual(run.engine.clockDriftAlarm, alarm, "the alarm stays raised while held")
        XCTAssertEqual(run.driver.log, ["create 11", "start 11"], "no satellite restart")

        XCTAssertTrue(try run.engine.resumeFromProcessingOffHold(), "Start resumes the running session")
        XCTAssertFalse(run.session.outputSilenced)
        XCTAssertNil(rig.run(until: 12) { $0.followerState != N60_CLOCK_STATE_LOCKED }, "no relock after resume")
        XCTAssertEqual(run.driver.log, ["create 11", "start 11"])
        XCTAssertEqual(run.engine.clockDriftAlarm, alarm)
    }

    // MARK: G32

    /// The engine alarm also reads Core Audio's clock for each satellite (`SatelliteDriftWatch`): a 37 ppm satellite
    /// that resamples calmly but whose device clock reads 240 ppm off raises the alarm once the reading has settled,
    /// through the Dashboard and Transport accessors; a reading that agrees raises none.
    func testEngineAlarmUsesTheCoreAudioClockReadingThroughProductionWiring() throws {
        try requireGraduated(.clockSync)
        try requireGraduated(.clockSync)
        final class Clock: DeviceClockSource {
            var satellitePPM = 0.0
            func reading(for device: ClockDriftDevice) -> DeviceClockReading {
                device.uid == "main" ? .rateScalar(1) : .rateScalar(1 / (1 + satellitePPM * 1e-6))
            }
        }
        let clock = Clock()
        SatelliteDriftWatch.shared.source = clock
        defer {
            SatelliteDriftWatch.shared.source = CoreAudioDeviceClockSource()
            SatelliteDriftWatch.shared.reset()
        }
        for (ppm, alarmed) in [(240.0, true), (20.0, false)] {
            SatelliteDriftWatch.shared.reset()
            clock.satellitePPM = ppm
            let run = try Self.start(rate: 48_000)
            defer { run.engine.removeTestingNChannelSession() }
            let rig = try XCTUnwrap(SatelliteRig(
                session: run.session, output: run.output, rate: 48_000, masterBuffer: 512, satelliteBuffer: 480,
                satelliteOffsetFrames: 1_000, satellitePpm: 37, masterAirFrames: 0, satelliteAirFrames: 0))
            XCTAssertNotNil(rig.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED }, "\(ppm) ppm")
            for _ in 1..<SatelliteDriftWatch.settleReadings {
                XCTAssertNil(run.engine.clockDriftAlarm, "\(ppm): the first readings are still settling")
            }
            if alarmed {
                let alarm = try XCTUnwrap(run.engine.clockDriftAlarm)
                XCTAssertTrue(alarm.hasPrefix("sat runs +240 ppm from the master"), alarm)
                XCTAssertEqual(try XCTUnwrap(run.engine.clockSyncTransportSummary).detail, alarm)
            } else {
                XCTAssertNil(run.engine.clockDriftAlarm)
            }
        }
    }

    // MARK: G31

    /// The routed start itself (`buildTransport`, then `buildRoutedTransport`) wires the satellite callback: its session
    /// comes from the debug factory on a fake driver, and the test does not call `observeSatelliteChanges`. Deleting the
    /// call in `buildRoutedTransport` leaves the callback nil and the graph unaligned.
    func testRoutedStartWiresTheSatelliteCallbackAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.clockSync)
        for rate in Self.rates {
            let devices = [Self.device(id: 10, uid: "main", rate: rate), Self.device(id: 11, uid: "sat", rate: rate)]
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: devices))
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: "main")
            try engine.replaceSpeakerRoutingConfiguration(Self.splitRouting())
            let output = try XCTUnwrap(engine.selectedOutputDevice)
            let driver = FakeSatelliteDriver()
            driver.devices = devices
            driver.buffer = 480
            driver.timings = Self.timings(rate: rate)
            var requests: [RoutedSessionRequest] = []
            engine.transport.routedSessionFactoryForTesting = { request in
                requests.append(request)
                let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                    AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
                }
                var inputMap = N60ProgramInputMap()
                _ = descriptions.withUnsafeBufferPointer {
                    N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
                }
                return try CoreAudioNChannelTransportSession(
                    testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                    inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                    unifiedGraphConfiguration: request.configuration, satelliteDriver: driver)
            }
            for state: AudioLifecycleState in [.creatingTap, .creatingAggregate, .openingOutput] { try engine.setLifecycle(state) }
            try engine.buildTransport(output: output)
            for state: AudioLifecycleState in [.starting, .running] { try engine.setLifecycle(state) }
            defer {
                engine.removeTestingNChannelSession()
                engine.transport.routedSessionFactoryForTesting = nil
            }

            XCTAssertEqual(requests.count, 1, "\(rate): the routed start made one session through the factory")
            XCTAssertEqual(requests.first?.output.uid, "main")
            let session = try XCTUnwrap(engine.nChannelTransportSession, "\(rate)")
            XCTAssertTrue(session.routePlan.isRouted)
            XCTAssertNotNil(session.onSatellitesChanged, "\(rate): the routed start did not wire the satellite callback")
            let satellites = try XCTUnwrap(session.satelliteOutput, "\(rate): the flagged two-device route runs the satellite path")
            XCTAssertEqual(driver.log, ["create 11", "start 11"])

            // The first satellite report reaches the engine through the callback the start wired and aligns the graph.
            await drainMainQueue()
            let expected = engine.deviceLatencyCompensation(session: session)
            XCTAssertFalse(expected.isEmpty, "\(rate)")
            XCTAssertEqual(satellites.appliedDeviceLatencySeconds, expected, "\(rate)")
            try assertAligned(Running(engine: engine, session: session, output: satellites, driver: driver), rate: rate)
        }
    }

    // MARK: G26

    private func assertLabClockDeviceMatchesLiveReference(
        _ engine: AudioIOEngine, rate: Double, liveReference: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let routing = try XCTUnwrap(engine.speakerRoutingConfiguration, file: file, line: line)
        let selected = try XCTUnwrap(engine.routeConfiguration.selectedOutputUID, file: file, line: line)
        let environment = SpeakerMeasurementLabRoutedWayEnvironment(
            availableOutputs: engine.outputDevices, sampleRate: rate, selectedOutputUID: selected)
        for way in routing.speakers.flatMap(\.ways) {
            let binding = try SpeakerMeasurementLabRoutedWayRoutePlanner().plan(
                wayID: way.id, routing: routing, environment: environment)
            XCTAssertEqual(binding.carrierRoutePlan.referenceDeviceUID, liveReference, "\(rate) \(way.name)", file: file, line: line)
        }
    }

    /// G26: the clock master choice moves the selected output, and with it both the live reference and the Lab's.
    func testLabClockDeviceFollowsTheClockMasterChoice() throws {
        let devices = [Self.device(id: 10, uid: "main", rate: 48_000), Self.device(id: 11, uid: "sat", rate: 48_000)]
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: devices))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "main")
        try engine.replaceSpeakerRoutingConfiguration(Self.splitRouting())
        for master in ["sat", "main"] {
            try engine.useAsClockMaster(uid: master)
            let live = try Self.splitRouting().makeLivePlan(
                programLayout: .stereo, availableDevices: engine.outputDevices, sampleRate: 48_000,
                selectedOutputUID: try XCTUnwrap(engine.selectedOutputDevice?.uid), bassManagementEnabled: false)
            XCTAssertEqual(live.referenceDeviceUID, master)
            try assertLabClockDeviceMatchesLiveReference(engine, rate: 48_000, liveReference: master)
        }
    }

    // MARK: G23: the aggregate offset through the engine

    func testAggregateOffsetThroughTheEngineRefusesBadCablesStopsPlaybackAndStoresTheRecord() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.clockSync)
        let rate = 48_000.0
        let run = try Self.start(rate: rate)
        defer { run.engine.removeTestingNChannelSession() }
        nonisolated(unsafe) var made = 0  // read only once the measurement has returned
        let factory: AggregateOffsetTransportFactory = { program, a, b, master, satellite in
            made += 1
            return try ReferenceLoopbackTransport(
                program: program, inputChannelA: a, inputChannelB: b, masterChannel: master, satelliteProgram: satellite,
                offsetSeconds: 0.0015, cabling: .straight)
        }

        // Q13: a spare cable on a speaker channel, and a borrowed speaker channel without the amplifier-off confirmation,
        // are refused while playback keeps running and before any transport is made.
        var onSpeaker = Self.spareCables()
        onSpeaker.outputs[0].channel = 1
        var borrowed = Self.spareCables()
        borrowed.outputs[1] = .init(deviceUID: "sat", channel: 0, isSpare: false)
        for (setup, refusal) in [
            (onSpeaker, DeviceOffsetLoopbackSetup.CableRefusal.spareChannelInUse(deviceUID: "main", channel: 1)),
            (borrowed, .borrowedChannelNeedsConfirmation(deviceUID: "sat", channel: 0)),
        ] {
            do {
                _ = try await run.engine.measureAggregateOffset(satelliteUID: "sat", setup: setup, makeTransport: factory)
                XCTFail("measured with \(setup)")
            } catch {
                XCTAssertEqual(error as? DeviceOffsetLoopbackSetup.CableRefusal, refusal)
            }
            XCTAssertEqual(run.engine.lifecycleState, .running)
            XCTAssertNotNil(run.engine.nChannelTransportSession)
        }
        XCTAssertEqual(made, 0)
        XCTAssertNil(run.engine.outputDeviceProfileConfiguration?.deviceOffsets?.aggregateRecords)

        // A good pass: playback stops for it, the record (on the live plan's reference) lands in the profile.
        let channels = (try XCTUnwrap(run.output.probeChannel(deviceUID: "main", channel: 3)),
                        try XCTUnwrap(run.output.probeChannel(deviceUID: "sat", channel: 3)))
        nonisolated(unsafe) var seen: (UInt32, UInt32)?
        let checking: AggregateOffsetTransportFactory = { program, a, b, master, satellite in
            seen = (master, satellite.outputChannelIndex)
            return try factory(program, a, b, master, satellite)
        }
        let record = try await run.engine.measureAggregateOffset(
            satelliteUID: "sat", setup: Self.spareCables(), makeTransport: checking)
        XCTAssertEqual(seen?.0, channels.0, "the master cable's flattened channel")
        XCTAssertEqual(seen?.1, channels.1, "the satellite cable's flattened channel")
        XCTAssertEqual(run.engine.lifecycleState, .idle, "playback stopped for the pass")
        XCTAssertNil(run.engine.nChannelTransportSession)
        XCTAssertEqual(record.referenceUID, "main")
        XCTAssertEqual(record.deviceUID, "sat")
        XCTAssertEqual(record.sampleRate, rate)
        XCTAssertEqual(record.offsetSeconds * rate, 0.0015 * rate, accuracy: 1)
        let table = try XCTUnwrap(run.engine.outputDeviceProfileConfiguration?.deviceOffsets)
        XCTAssertEqual(table.aggregateRecords, [record])
        XCTAssertEqual(table.loopback, Self.spareCables())
        XCTAssertEqual(table.aggregateOffsetSeconds(referenceUID: "main", deviceUID: "sat", sampleRate: rate), record.offsetSeconds)
    }

    // MARK: G25: coherent subwoofer alignment stays on the aggregate's clock device

    func testCoherentLegOnANonReferenceDeviceIsRefused() {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .stereo, orderedDeviceUIDs: ["main", "sat"], referenceDeviceUID: "main", physicalChannelCount: 8,
            programPhysicalChannels: [0, 1], subwooferPhysicalChannels: [4], subwooferCount: 1,
            bassManagementEnabled: true, speakerCalibrations: [:], subwooferCalibrations: [nil])
        func reference(_ uid: String) -> SpeakerMeasurementLabSharedClockReferenceConfiguration {
            SpeakerMeasurementLabSharedClockReferenceConfiguration(
                inputDeviceUID: "mic", inputChannelIndex: 1, outputReferenceDeviceUID: uid)
        }
        typealias Lab = SpeakerMeasurementLabController
        XCTAssertTrue(Lab.coherentLegIsOnReferenceDevice(legDeviceUID: "main", reference: reference("main"), routePlan: plan))
        XCTAssertFalse(Lab.coherentLegIsOnReferenceDevice(legDeviceUID: "sat", reference: reference("main"), routePlan: plan),
                       "a leg on the other device would need the aggregate shift")
        XCTAssertFalse(Lab.coherentLegIsOnReferenceDevice(legDeviceUID: "sat", reference: reference("sat"), routePlan: plan),
                       "the reference path must sit on the aggregate's clock device too")
        XCTAssertFalse(Lab.coherentLegIsOnReferenceDevice(legDeviceUID: "main", reference: nil, routePlan: plan))
        XCTAssertFalse(Lab.coherentLegIsOnReferenceDevice(legDeviceUID: nil, reference: reference("main"), routePlan: plan))
    }
}

/// Plays the session's satellite path from two simulated device clocks (the master's exact, the satellite's at
/// `satellitePpm`), calling the tee's real master IOProc and the slot's real IOProc in host-time order, and doubles as the
/// loopback recorder: during a capture each device's probe channel arrives on its input after its "air" latency. The
/// recorder runs at the master rate on the master's clock; with `satellitePpm` 0 and whole-frame offsets every sample lands
/// on a whole input frame, so no interpolation blurs the arrival.
final class SatelliteRig: ClockOffsetLoopbackRecording {
    let sampleRate: Double
    private let tee: UnsafeMutablePointer<N60SatelliteTee>
    private let slot: UnsafeMutablePointer<N60SatelliteSlot>
    private let output: SatelliteOutputController
    private let masterBuffer: Int, satelliteBuffer: Int
    private let masterChannels: Int, satelliteChannels: Int
    private let masterProbe: Int, satelliteProbe: Int
    private let satelliteOffsetFrames: Int, satellitePpm: Double
    private let masterAir: Int, satelliteAir: Int
    private let masterProc: AudioDeviceIOProc
    private let masterClientData: UnsafeMutableRawPointer
    /// Called before each master callback with its block's first global frame (the driver path fills the ring here).
    var masterPrepare: ((Int) -> Void)?
    private var masterFrames = 0, satelliteFrames = 0
    private var masterOut: [Float], satelliteOut: [Float]
    private var elapsed = 0.0
    private static let origin = 1_000.0

    init?(
        session: CoreAudioNChannelTransportSession, output: SatelliteOutputController, rate: Double, masterBuffer: Int,
        satelliteBuffer: Int, satelliteOffsetFrames: Int, satellitePpm: Double, masterAirFrames: Int, satelliteAirFrames: Int,
        masterProc: AudioDeviceIOProc = N60SatelliteMasterIOProc, masterClientData: UnsafeMutableRawPointer? = nil
    ) {
        guard let tee = session.testingSatelliteTee, let slot = N60SatelliteTeeSlot(tee, 0),
              let masterProbe = output.probeChannel(deviceUID: "main", channel: 3),
              let satelliteProbe = output.probeChannel(deviceUID: "sat", channel: 3),
              let satelliteFirst = output.probeChannel(deviceUID: "sat", channel: 0) else { return nil }
        self.tee = tee
        self.masterProc = masterProc
        self.masterClientData = masterClientData ?? UnsafeMutableRawPointer(tee)
        self.slot = slot
        self.output = output
        sampleRate = rate
        self.masterBuffer = masterBuffer
        self.satelliteBuffer = satelliteBuffer
        masterChannels = Int(satelliteFirst)
        satelliteChannels = 4
        self.masterProbe = Int(masterProbe)
        self.satelliteProbe = Int(satelliteProbe - satelliteFirst)
        self.satelliteOffsetFrames = satelliteOffsetFrames
        self.satellitePpm = satellitePpm
        masterAir = masterAirFrames
        satelliteAir = satelliteAirFrames
        masterOut = [Float](repeating: 0, count: masterBuffer * masterChannels)
        satelliteOut = [Float](repeating: 0, count: satelliteBuffer * 4)
    }

    private func masterTime(_ frame: Int) -> Double { Self.origin + Double(frame) / sampleRate }
    private func satelliteTime(_ frame: Int) -> Double {
        Self.origin + Double(satelliteOffsetFrames) / sampleRate + Double(frame) / (sampleRate * (1 + satellitePpm * 1e-6))
    }

    private static func timestamp(_ seconds: Double) -> AudioTimeStamp {
        var ts = AudioTimeStamp()
        ts.mFlags = .hostTimeValid
        ts.mHostTime = AudioConvertNanosToHostTime(UInt64(seconds * 1e9))
        return ts
    }

    private static func call(
        _ proc: AudioDeviceIOProc, _ buffer: inout [Float], channels: Int, frames: Int, host: Double,
        clientData: UnsafeMutableRawPointer
    ) {
        var now = timestamp(host)
        buffer.withUnsafeMutableBufferPointer { out in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(frames * channels * 4),
                    mData: UnsafeMutableRawPointer(out.baseAddress)))
            var unused = AudioBufferList()
            _ = proc(0, &now, &unused, &now, &list, &now, clientData)
        }
    }

    /// Runs both devices until `seconds` after the start (master clock) or until `stop` holds for the satellite's report
    /// after one of its callbacks; returns the master-clock time at which `stop` first held. Each block is handed to the
    /// sinks with its first global frame.
    @discardableResult
    func run(
        until seconds: Double, stop: (SatelliteReport) -> Bool,
        masterSink: ((Int, [Float]) -> Void)? = nil, satelliteSink: ((Int, [Float]) -> Void)? = nil
    ) -> Double? {
        let slotData = UnsafeMutableRawPointer(slot)
        let end = Self.origin + seconds
        while min(masterTime(masterFrames), satelliteTime(satelliteFrames)) < end {
            if masterTime(masterFrames) <= satelliteTime(satelliteFrames) {
                masterPrepare?(masterFrames)
                Self.call(masterProc, &masterOut, channels: masterChannels, frames: masterBuffer,
                          host: masterTime(masterFrames), clientData: masterClientData)
                masterSink?(masterFrames, masterOut)
                masterFrames += masterBuffer
            } else {
                Self.call(N60SatelliteSlotIOProc, &satelliteOut, channels: satelliteChannels, frames: satelliteBuffer,
                          host: satelliteTime(satelliteFrames), clientData: slotData)
                satelliteSink?(satelliteFrames, satelliteOut)
                satelliteFrames += satelliteBuffer
                // Reports take the controller's lock; check once per 20 ms of satellite time.
                if satelliteFrames % (satelliteBuffer * max(1, Int(sampleRate * 0.02) / satelliteBuffer)) == 0,
                   let report = output.reports().first, stop(report) {
                    return masterTime(masterFrames) - Self.origin
                }
            }
        }
        return nil
    }

    func capture(seconds: Double, during action: () -> Void) async throws -> (a: [Float], b: [Float]) {
        action()
        let frames = Int((seconds * sampleRate).rounded(.up))
        var a = [Float](repeating: 0, count: frames), b = a
        let base = masterFrames
        let mc = masterChannels, sc = satelliteChannels, mp = masterProbe, sp = satelliteProbe
        let mAir = masterAir, sAir = satelliteAir, satOffset = satelliteOffsetFrames
        run(
            until: masterTime(base + frames) - Self.origin + 0.05, stop: { _ in false },
            masterSink: { first, block in
                for f in 0..<(block.count / mc) {
                    let n = first + f - base + mAir
                    if n >= 0, n < frames { a[n] = block[f * mc + mp] }
                }
            },
            satelliteSink: { first, block in
                for f in 0..<(block.count / sc) {
                    let n = first + f + satOffset - base + sAir
                    if n >= 0, n < frames { b[n] = block[f * sc + sp] }
                }
            })
        // A little deterministic noise so the correlation has a neighbourhood.
        var state: UInt32 = 12_345
        for i in 0..<frames {
            state = state &* 1_103_515_245 &+ 12_345
            a[i] += Float(Int32(bitPattern: state) >> 16) * 1e-9
            state = state &* 1_103_515_245 &+ 12_345
            b[i] += Float(Int32(bitPattern: state) >> 16) * 1e-9
        }
        return (a, b)
    }
}
