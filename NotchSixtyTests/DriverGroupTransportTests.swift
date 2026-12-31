import AudioToolbox
import CoreAudio
import XCTest
@testable import NotchSixty

/// E36 S12 (part 1): the virtual driver path playing to a DAC group, through the production start, recovery and
/// processing-off paths on fake devices, a fake driver plug-in and a plain-memory ring at the eight standard rates. The
/// main DAC's real `N60VirtualRingOutputIOProc` reads the ring and renders; the satellite's real slot IOProc plays its
/// part (`SatelliteRig`). What real DACs play is bench item B17 in docs/epics/E36.md.
@MainActor
final class DriverGroupTransportTests: XCTestCase {
    private static let rates = VirtualDeviceCaptureTests.rates
    private static let appGroup = "ABCDE12345.group.n60vd"
    private static let frames = 512
    /// The second DAC's first block starts this many frames after the main DAC's.
    private static let satelliteOffset = 1_000
    /// The two program channels differ in level and pitch, so an output fed from the wrong one is caught.
    private static let leftAmplitude: Float = 0.3
    private static let rightAmplitude: Float = 0.15
    /// Not a simple fraction of any tested rate, so 0.1 s of it reaches its peak level.
    private static let rightHz = 7_900.0
    private let flags = FeatureFlags()
    private let suite = "DriverGroupTransportTests.\(UUID().uuidString)"

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        flags.resetOverrides()
    }

    // MARK: Fakes

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
        func remove(_ uid: String) { devices.removeAll { $0.uid == uid } }
        func set(_ uid: String, rate: Double) {
            guard let index = devices.firstIndex(where: { $0.uid == uid }) else { return }
            let old = devices[index]
            devices[index] = AudioOutputDevice(
                deviceID: old.deviceID, uid: old.uid, name: old.name, nominalSampleRate: rate,
                availableSampleRateRanges: old.availableSampleRateRanges, outputChannelCount: old.outputChannelCount)
        }
    }

    private final class RateController: OutputSampleRateControlling, @unchecked Sendable {
        let catalog: Catalog
        init(_ catalog: Catalog) { self.catalog = catalog }
        func availableRates(deviceID: AudioDeviceID) throws -> [Double] { [] }
        func nominalRate(deviceID: AudioDeviceID) throws -> Double {
            catalog.devices.first { $0.deviceID == deviceID }?.nominalSampleRate ?? 0
        }
        func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {
            if let uid = catalog.devices.first(where: { $0.deviceID == deviceID })?.uid { catalog.set(uid, rate: rate) }
        }
        func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? { nil }
    }

    private final class BufferSizes: OutputBufferSizeControlling {
        var frames: [AudioDeviceID: UInt32] = [:]
        func bufferFrameSizeRange(deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> { 14...4_096 }
        func bufferFrameSize(deviceID: AudioDeviceID) throws -> UInt32 { frames[deviceID] ?? 512 }
        func setBufferFrameSize(_ value: UInt32, deviceID: AudioDeviceID) throws { frames[deviceID] = value }
    }

    private final class Monitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        var rateReader: ((AudioDeviceID) -> Double?)?
        func nominalSampleRate(of deviceID: AudioDeviceID) -> Double? { rateReader?(deviceID) }
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
    }

    private final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: 0.7, muted: false)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    private final class Quiet: LeaseScheduler {
        final class Timer: LeaseTimer { func cancel() {} }
        func schedule(everyMs interval: UInt32, _ handler: @escaping @Sendable () -> Void) -> any LeaseTimer { Timer() }
    }

    /// Frames of program written to the ring so far, so the tones stay continuous across callbacks.
    private final class Program {
        var frame = 0
        /// Set for the alignment check: instead of the tones, both channels carry one burst centred on this frame.
        var burstCentre: Int?
    }

    private final class Starts {
        var rings: [VirtualDeviceCaptureTests.MemoryRing] = []
        var plugIns: [VirtualDeviceCaptureTests.FakePlugIn] = []
        var refusedSelector: UInt32?
    }

    private struct Rig {
        let engine: AudioIOEngine
        let catalog: Catalog
        let monitor: Monitor
        let driver: FakeSatelliteDriver
        let starts: Starts
        @MainActor var session: CoreAudioNChannelTransportSession? { engine.nChannelTransportSession }
    }

    private enum Kind: CaseIterable {
        /// Left full range on the main DAC, Right full range on the second.
        case fullRange
        /// Woofers on the main DAC, tweeters on the second, split at 2 kHz.
        case active
    }

    nonisolated private static let wide = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]

    nonisolated private static func device(
        _ id: AudioDeviceID, _ uid: String, rate: Double, ranges: [AudioSampleRateRange] = wide
    ) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: uid, nominalSampleRate: rate, availableSampleRateRanges: ranges,
            outputChannelCount: 4)
    }

    private static func pair(rate: Double) -> [AudioOutputDevice] {
        [device(10, "main", rate: rate), device(11, "sat", rate: rate)]
    }

    private static func routing(_ kind: Kind) -> SpeakerRoutingConfiguration {
        func end(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
            PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
        }
        switch kind {
        case .fullRange:
            return SpeakerRoutingTemplate.mainsPlusSub.build(mains: [
                .init(lane: 0, name: "Left", endpoints: [end("main", 0)]),
                .init(lane: 1, name: "Right", endpoints: [end("sat", 0)])])!
        case .active:
            return SpeakerRoutingTemplate.twoWay.build(mains: [
                .init(lane: 0, name: "Left", endpoints: [end("main", 0), end("sat", 0)]),
                .init(lane: 1, name: "Right", endpoints: [end("main", 1), end("sat", 1)])], crossoverHz: [2_000])!
        }
    }

    private func makeRig(_ kind: Kind, devices: [AudioOutputDevice]) throws -> Rig {
        let catalog = Catalog(devices)
        let monitor = Monitor()
        monitor.rateReader = { id in catalog.devices.first { $0.deviceID == id }?.nominalSampleRate }
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: "main"),
            eventMonitor: monitor, masterVolumeController: Volume(), outputBufferSizeController: BufferSizes())
        engine.recovery.groupRateController = RateController(catalog)
        engine.transport.commissioningConfirmationStore = SpeakerCommissioningConfirmationStore(
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        _ = try engine.refreshOutputDevices()
        try engine.replaceSpeakerRoutingConfiguration(Self.routing(kind))
        engine.setOutputGroup(OutputGroup(
            members: devices.map { OutputGroupMember(deviceUID: $0.uid, detectedChannelCount: 4, channelsInUse: 4) },
            leaderUID: "main"))
        let driver = FakeSatelliteDriver()
        driver.devices = devices
        driver.buffer = 480
        let starts = Starts()
        engine.transport.routedSessionFactoryForTesting = { request in
            let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = descriptions.withUnsafeBufferPointer {
                N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            let ring = VirtualDeviceCaptureTests.MemoryRing(channels: 2, rate: request.output.nominalSampleRate)
            let plugIn = VirtualDeviceCaptureTests.FakePlugIn()
            plugIn.failSelector = starts.refusedSelector
            starts.rings.append(ring)
            starts.plugIns.append(plugIn)
            let driverRequest = DriverCaptureSelection.Request(
                plugIn: 77, appGroupID: Self.appGroup, access: plugIn,
                mapper: VirtualDeviceCaptureTests.FakeMapper(ring: ring), scheduler: Quiet(),
                dacRates: { _, _ in Self.rates }, followsPlayerRate: { true })
            return try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: driver, driverRequest: driverRequest)
        }
        return Rig(engine: engine, catalog: catalog, monitor: monitor, driver: driver, starts: starts)
    }

    private func finish(_ rig: Rig) {
        rig.engine.stop(cause: .stop)
        rig.engine.transport.routedSessionFactoryForTesting = nil
    }

    private func until(_ what: String, timeout: Double = 3, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    // MARK: Audio

    /// Writes one DAC block of program: 200 Hz on the left and `rightHz` on the right, or the burst.
    private static func write(_ ring: VirtualDeviceCaptureTests.MemoryRing, _ program: Program, rate: Double) {
        var block = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let t = Double(program.frame + i) / rate
            if let centre = program.burstCentre {
                // A 2 kHz (the active crossover) tone under a 2 ms Gaussian: one arrival, unlike a tone, and narrow
                // enough in frequency that the woofer and the tweeter give it nearly the same shape.
                let x = Double(program.frame + i - centre) / rate
                let value = leftAmplitude * Float(exp(-0.5 * pow(x / 0.002, 2)) * cos(2 * .pi * 2_000 * x))
                block[i * 2] = value
                block[i * 2 + 1] = value
            } else {
                block[i * 2] = leftAmplitude * Float(sin(2 * .pi * 200 * t))
                block[i * 2 + 1] = rightAmplitude * Float(sin(2 * .pi * rightHz * t))
            }
        }
        program.frame += frames
        _ = block.withUnsafeBufferPointer { n60_vd_ring_write(ring.storage, $0.baseAddress, UInt32(frames), 1) }
    }

    /// Plays both DACs from the ring: the main DAC's driver IOProc and the second DAC's satellite IOProc.
    private func player(_ rig: Rig, rate: Double, program: Program = Program()) throws -> SatelliteRig {
        let session = try XCTUnwrap(rig.session, "\(rate)")
        let ring = try XCTUnwrap(rig.starts.rings.last)
        let satellites = try XCTUnwrap(session.satelliteOutput, "\(rate): the group runs on clock sync")
        // New speaker ways are held silent until identified (E8 S14); this user has identified them.
        let routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        try rig.engine.confirmCommissioningWays(routing.speakers.flatMap(\.ways).map(\.id))
        let player = try XCTUnwrap(SatelliteRig(
            session: session, output: satellites, rate: rate, masterBuffer: Self.frames, satelliteBuffer: 480,
            satelliteOffsetFrames: Self.satelliteOffset, satellitePpm: 0, masterAirFrames: 0, satelliteAirFrames: 0,
            masterProc: N60VirtualRingOutputIOProc,
            masterClientData: try XCTUnwrap(session.testingDriverOutputClientData)))
        for _ in 0..<8 { Self.write(ring, program, rate: rate) }
        player.masterPrepare = { _ in Self.write(ring, program, rate: rate) }
        return player
    }

    /// Peak level of each of the four channels of each DAC over `seconds` of master time starting at `start`.
    private func peaks(_ player: SatelliteRig, from start: Double, seconds: Double) -> (main: [Float], sat: [Float]) {
        var main: [Float] = [0, 0, 0, 0], sat: [Float] = [0, 0, 0, 0]
        func measure(_ block: [Float], _ into: inout [Float]) {
            // Both DACs are four-channel.
            for f in 0..<(block.count / 4) {
                for c in 0..<4 { into[c] = max(into[c], abs(block[f * 4 + c])) }
            }
        }
        player.run(until: start, stop: { _ in false })
        player.run(until: start + seconds, stop: { _ in false },
                   masterSink: { _, block in measure(block, &main) }, satelliteSink: { _, block in measure(block, &sat) })
        return (main, sat)
    }

    /// Runs until the second DAC has locked, returning the time of the lock.
    private func lock(_ player: SatelliteRig, rate: Double) throws -> Double {
        try XCTUnwrap(player.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED }, "\(rate): never locked")
    }

    func testTheDriversProgramPlaysOnBothDACsOfAGroupAtEveryRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for kind in Kind.allCases {
                let context = "\(kind) at \(rate)"
                let rig = try makeRig(kind, devices: Self.pair(rate: rate))
                try rig.engine.start()
                defer { finish(rig) }
                XCTAssertEqual(rig.driver.log, ["create 11", "start 11"], "only the second DAC gets a satellite: \(context)")
                let player = try player(rig, rate: rate)
                let locked = try lock(player, rate: rate)
                let level = peaks(player, from: locked + 0.2, seconds: 0.1)
                // Full range: left on main output 1, right on the second DAC's output 1. Active: the left woofer (200 Hz
                // passes) is on the main DAC and the right tweeter (`rightHz` passes) on the second; the other two ways
                // reject their tone. Outputs 3 and 4 of both DACs (and 2 in full range) are not in the speaker setup.
                XCTAssertEqual(level.main[0], Self.leftAmplitude, accuracy: 0.015, "left: \(context)")
                if kind == .fullRange {
                    XCTAssertEqual(level.sat[0], Self.rightAmplitude, accuracy: 0.015, "right: \(context)")
                    XCTAssertEqual(Array(level.main[1...]), [0, 0, 0], context)
                    XCTAssertEqual(Array(level.sat[1...]), [0, 0, 0], context)
                } else {
                    XCTAssertLessThan(level.main[1], 0.01, context)
                    XCTAssertLessThan(level.sat[0], 0.01, context)
                    XCTAssertEqual(level.sat[1], Self.rightAmplitude, accuracy: 0.015, "right: \(context)")
                    XCTAssertEqual(Array(level.main[2...]), [0, 0], context)
                    XCTAssertEqual(Array(level.sat[2...]), [0, 0], context)
                }
                let report = try XCTUnwrap(rig.session?.satelliteOutput?.reports().first)
                XCTAssertEqual(report.underruns, 0, context)
            }
        }
    }

    /// How much later, in frames, `sat` carries what `main` carries (the best cross-correlation), and how alike they
    /// are there (1 is the same shape).
    private static func lag(_ main: [Float], _ sat: [Float], within range: Int) -> (frames: Int, likeness: Double) {
        let peak = main.map(abs).max() ?? 0
        guard peak > 0, let first = main.firstIndex(where: { abs($0) > 0.01 * peak }),
              let last = main.lastIndex(where: { abs($0) > 0.01 * peak }) else { return (0, 0) }
        var best = (frames: 0, likeness: 0.0)
        for shift in -range...range where first + shift >= 0 && last + shift < sat.count {
            var cross = 0.0, a = 0.0, b = 0.0
            for i in first...last {
                let x = Double(main[i]), y = Double(sat[i + shift])
                cross += x * y
                a += x * x
                b += y * y
            }
            let likeness = b > 0 ? cross / (a * b).squareRoot() : 0
            if likeness > best.likeness { best = (shift, likeness) }
        }
        return best
    }

    /// Every DAC plays the same frame at the same instant. As in `ClockSyncEndToEndTests`, the fake driver reports each
    /// DAC's latency and the simulated DACs take that long to sound; the engine aligns the graph from those reports and
    /// the satellite path's own delay. One burst then goes through the driver's ring, on both ways' or speakers' inputs.
    ///
    /// Tolerance: 1 frame. The latencies are whole frames and both clocks are exact, so the only residue is the
    /// satellite resampler's sub-frame phase while it is locked but not yet bypassed.
    func testEveryDACOfTheGroupPlaysTheSameFrameAtTheSameInstantAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for kind in Kind.allCases {
                let context = "\(kind) at \(rate)"
                let rig = try makeRig(kind, devices: Self.pair(rate: rate))
                let masterAir = Int((0.0011 * rate).rounded()), satelliteAir = Int((0.0023 * rate).rounded())
                rig.driver.timings = [
                    10: SatelliteOutputTiming(latencySeconds: Double(masterAir) / rate, leadSeconds: 0.006),
                    11: SatelliteOutputTiming(latencySeconds: Double(satelliteAir) / rate, leadSeconds: 0.004)]
                try rig.engine.start()
                defer { finish(rig) }
                // The satellite report reaches the engine on the main queue and aligns the running graph.
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { done.resume() }
                }
                XCTAssertFalse(try XCTUnwrap(rig.session?.satelliteOutput).appliedDeviceLatencySeconds.isEmpty, context)
                let program = Program()
                let player = try player(rig, rate: rate, program: program)
                let locked = try lock(player, rate: rate)
                player.run(until: locked + 0.2, stop: { _ in false })
                // The tones already in the ring (eight blocks) have played out before the capture starts.
                program.burstCentre = program.frame + Int(0.2 * rate)

                // What each DAC sounds, on one time line in frames. Output 1 of each, or the right tweeter (output 2).
                let start = Int((locked + 0.4) * rate), length = Int(0.24 * rate)
                var main = [Float](repeating: 0, count: length), sat = main
                let satelliteChannel = kind == .fullRange ? 0 : 1
                func place(_ block: [Float], at first: Int, channel: Int, _ into: inout [Float]) {
                    for f in 0..<(block.count / 4) {
                        let n = first + f - start
                        if n >= 0, n < length { into[n] = block[f * 4 + channel] }
                    }
                }
                player.run(
                    until: locked + 0.66, stop: { _ in false },
                    masterSink: { first, block in place(block, at: first + masterAir, channel: 0, &main) },
                    satelliteSink: { first, block in
                        place(block, at: first + Self.satelliteOffset + satelliteAir, channel: satelliteChannel, &sat)
                    })
                let found = Self.lag(main, sat, within: Int(0.02 * rate))
                XCTAssertGreaterThan(found.likeness, 0.98, "the second DAC plays the same burst: \(context)")
                XCTAssertLessThanOrEqual(abs(found.frames), 1, "frames late on the second DAC: \(context)")
            }
        }
    }

    /// E36 S12 (G76): processing off with silencing off forwards on the main DAC only; with silencing on neither plays.
    func testProcessingOffForwardsOnTheMainDACOnlyAtEveryRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for kind in Kind.allCases {
                let context = "\(kind) at \(rate)"
                let rig = try makeRig(kind, devices: Self.pair(rate: rate))
                try rig.engine.start()
                defer { finish(rig) }
                let session = try XCTUnwrap(rig.session)
                let player = try player(rig, rate: rate)
                let locked = try lock(player, rate: rate)

                session.setOutputSilenced(true)
                var level = peaks(player, from: locked + 0.4, seconds: 0.1)
                XCTAssertEqual(level.main + level.sat, [Float](repeating: 0, count: 8),
                               "silenced: nothing on either DAC: \(context)")

                session.setDriverForwardGain(0.5)
                level = peaks(player, from: locked + 0.8, seconds: 0.1)
                XCTAssertEqual(level.sat, [0, 0, 0, 0], "the second DAC stays silent: \(context)")
                XCTAssertEqual(Array(level.main[1...]), [0, 0, 0], "\(context)")
                if kind == .fullRange {
                    XCTAssertEqual(level.main[0], 0.5 * Self.leftAmplitude, accuracy: 0.01, "left, unprocessed: \(context)")
                } else {
                    XCTAssertEqual(level.main[0], 0, "a crossover way never gets the forward: \(context)")
                }
            }
        }
    }

    /// The pop-up line says which outputs play when the forward reaches a group.
    func testTheProcessingOffLineNamesTheMainDACOfAGroup() throws {
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let rig = try makeRig(.fullRange, devices: Self.pair(rate: 48_000))
        let silence = ProcessingOffSilenceCoordinator(flagEnabled: true, defaults: defaults)
        silence.attach(to: rig.engine)
        silence.driverPathActive = { true }
        silence.appVolumeGain = { 0.5 }
        var forwarded: [Double?] = []
        silence.addPath(DriverProcessingOffPath { forwarded.append($0) })
        silence.setSettingOn(false)
        silence.inputPathDidChange()
        try rig.engine.start()
        defer { finish(rig) }
        rig.engine.switchProcessingOff()
        XCTAssertEqual(forwarded.last, 0.5)
        XCTAssertEqual(silence.status, .forwardedToGroupMain(outputName: "main"))
        XCTAssertEqual(ProcessingOffPresentation.headline(silence.status), "Processing off: audio plays unprocessed")
        let detail = try XCTUnwrap(ProcessingOffPresentation.detail(silence.status))
        XCTAssertTrue(detail.contains("The other DACs of the group stay silent"), detail)
    }

    // MARK: Rates, refusals and lifecycle

    func testTheDriverIsOfferedOnlyRatesEveryDACOfTheGroupSupports() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        let narrow = [AudioSampleRateRange(minimum: 44_100, maximum: 192_000)]
        let rig = try makeRig(.active, devices: [Self.device(10, "main", rate: 48_000),
                                                 Self.device(11, "sat", rate: 48_000, ranges: narrow)])
        try rig.engine.start()
        defer { finish(rig) }
        let written = try XCTUnwrap(rig.starts.plugIns.last?.writes.last { $0.selector == N60_VD_PROP_DAC_RATES })
        let offered = written.data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        XCTAssertEqual(offered, Self.rates.filter { $0 <= 192_000 })
    }

    func testAnUnservableGroupIsRefusedByNameAndNothingStarts() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        flags.setEnabled(false, for: .clockSync)
        let rig = try makeRig(.active, devices: Self.pair(rate: 48_000))
        XCTAssertThrowsError(try rig.engine.start()) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "The virtual audio driver cannot play to this group of DACs: multi-DAC clock sync is turned off.")
        }
        defer { finish(rig) }
        XCTAssertNil(rig.session)
        XCTAssertTrue(rig.starts.plugIns.allSatisfy { $0.writes.isEmpty }, "the driver is never attached")
        XCTAssertTrue(rig.driver.log.isEmpty, "no DAC is opened")
    }

    /// The attach fails after the group's tee and controller exist: nothing is left open and the next start works.
    func testADriverThatRefusesTheAttachLeavesNoDACOfTheGroupOpen() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        let rig = try makeRig(.active, devices: Self.pair(rate: 48_000))
        rig.starts.refusedSelector = N60_VD_PROP_LAYOUT
        XCTAssertThrowsError(try rig.engine.start())
        defer { finish(rig) }
        XCTAssertNil(rig.session)
        XCTAssertTrue(rig.driver.log.isEmpty, "no DAC was started: \(rig.driver.log)")

        rig.starts.refusedSelector = nil
        rig.engine.stop()  // clears the failed state, as Stop does before the next Start
        try rig.engine.start()
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertNotNil(rig.session?.testingDriverOutputClientData)
        XCTAssertEqual(rig.driver.log, ["create 11", "start 11"])
    }

    func testLosingEitherDACStopsTheGroupAndItRestartsWhenBothReturnAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for unplugged in ["main", "sat"] {
                let context = "\(unplugged) at \(rate)"
                let devices = Self.pair(rate: rate)
                let rig = try makeRig(.active, devices: devices)
                try rig.engine.start()
                defer { finish(rig) }
                rig.catalog.remove(unplugged)
                rig.monitor.onDeviceListChanged?()
                XCTAssertEqual(rig.engine.lifecycleState, .recoveringOutput, context)
                XCTAssertNil(rig.session, "the whole group stops: \(context)")
                XCTAssertEqual(rig.driver.log.suffix(2), ["stop 11", "destroy 11"], context)

                rig.catalog.devices.append(try XCTUnwrap(devices.first { $0.uid == unplugged }))
                rig.monitor.onDeviceListChanged?()
                await until("\(context): restarts") { rig.engine.lifecycleState == .running }
                XCTAssertNotNil(rig.session?.satelliteOutput, context)
                XCTAssertNotNil(rig.session?.testingDriverOutputClientData, context)
                XCTAssertEqual(rig.starts.rings.count, 2, "the driver is attached again: \(context)")
            }
        }
    }

    func testARateChangeAndStopStartRebuildTheDriverGroupAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let changed = rate == 48_000 ? 96_000.0 : 48_000.0
            let rig = try makeRig(.active, devices: Self.pair(rate: rate))
            try rig.engine.start()
            defer { finish(rig) }
            rig.catalog.set("main", rate: changed)
            rig.monitor.onSelectedOutputSampleRateChanged?()
            await until("\(rate): rebuilt at \(changed)") {
                rig.starts.rings.count == 2 && rig.engine.lifecycleState == .running
            }
            XCTAssertEqual(rig.session?.outputFormat.sampleRate, changed, "\(rate)")
            XCTAssertNotNil(rig.session?.satelliteOutput, "\(rate)")

            rig.engine.stop(cause: .stop)
            XCTAssertNil(rig.session, "\(rate)")
            try rig.engine.start()
            XCTAssertNotNil(rig.session?.testingDriverOutputClientData, "\(rate)")
            XCTAssertEqual(rig.starts.rings.count, 3, "\(rate)")
        }
    }

    /// The group limit and every reason a group cannot be served, by name.
    func testDriverRefusalsAndTheNineDACLimit() {
        func refusal(_ uids: [String], reference: String = "d0", selected: String = "d0", enabled: Bool = true,
                     missing: String? = nil, channels: UInt32 = 4) -> String? {
            let plan = LiveNChannelOutputRoutePlan(
                programLayout: .stereo, orderedDeviceUIDs: uids, referenceDeviceUID: reference,
                physicalChannelCount: UInt32(uids.count * 4), programPhysicalChannels: [], subwooferPhysicalChannels: [],
                subwooferCount: 0, bassManagementEnabled: false, speakerCalibrations: [:], subwooferCalibrations: [])
            let devices = uids.filter { $0 != missing }.enumerated().map { index, uid in
                AudioOutputDevice(
                    deviceID: AudioDeviceID(index + 1), uid: uid, name: uid, nominalSampleRate: 48_000,
                    availableSampleRateRanges: Self.wide, outputChannelCount: channels)
            }
            return SatelliteOutputController.driverRefusal(
                routePlan: plan, selectedOutputUID: selected, flagEnabled: enabled, devices: devices)
        }
        func uids(_ count: Int) -> [String] { (0..<count).map { "d\($0)" } }
        XCTAssertNil(refusal(uids(2)))
        XCTAssertNil(refusal(uids(9)), "a main DAC and eight satellites")
        XCTAssertEqual(refusal(uids(10)), "it uses 10 DACs, and at most 9 can play at once")
        XCTAssertEqual(refusal(uids(2), enabled: false), "multi-DAC clock sync is turned off")
        XCTAssertEqual(refusal(uids(2), selected: "d1"), "the selected output is not the group's main DAC")
        XCTAssertEqual(refusal(uids(3), missing: "d2"), "one of its DACs is not connected")
        XCTAssertEqual(refusal(uids(2), channels: 2), "its DACs have fewer output channels than the speaker setup uses")
    }
}
