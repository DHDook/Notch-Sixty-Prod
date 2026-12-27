import CoreAudio
import XCTest
@testable import NotchSixty

/// E37 S2: the satellite output path. The tee runs the real live bridge on a master device (channels 0 to 3 of a 5.1
/// route) and feeds a satellite device (channels 4 and 5) through the clock core, driven here by simulated device
/// clocks. The controller tests use a fake Core Audio driver, so unplug, return and wake never touch hardware.
final class SatelliteOutputTests: XCTestCase {
    private var hosts: [UnifiedGraphHost] = []

    override func tearDown() {
        hosts = []
        super.tearDown()
    }

    private static let streamLabels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right,
        kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
        kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
    ]
    private static let streamToCanonical = [0, 1, 4, 5, 2, 3]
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

    // MARK: Tee with the real bridge

    func testTeeSplitsTheBridgeOutputAcrossMasterAndSatelliteAtSeveralRatePairs() throws {
        let pairs: [(master: Double, satellite: Double)] = [
            (48_000, 48_000), (48_000, 44_100), (96_000, 48_000), (44_100, 96_000), (192_000, 192_000),
        ]
        for pair in pairs {
            try runTee(masterRate: pair.master, satelliteRate: pair.satellite, satelliteDriftPpm: 40)
        }
    }

    private func runTee(masterRate: Double, satelliteRate: Double, satelliteDriftPpm: Double) throws {
        let label = "master \(masterRate) Hz, satellite \(satelliteRate) Hz"
        let bridge = try makeBridge(sampleRate: masterRate, gateFrames: 512)
        defer { N60LiveNChannelBridgeDestroy(bridge) }
        let masterBlock = 256
        let satBlock = 240
        let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4096), label)
        defer { N60SatelliteTeeDestroy(tee) }
        let slotIndex = N60SatelliteTeeAddSlot(tee, 4, 2)
        XCTAssertEqual(slotIndex, 0, label)
        var cfg = n60_satellite_config()
        cfg.structSize = UInt32(MemoryLayout<n60_satellite_config>.size)
        cfg.channels = 2
        cfg.masterRate = masterRate
        cfg.satelliteRate = satelliteRate
        cfg.masterBufferFrames = UInt32(masterBlock)
        cfg.satelliteBufferFrames = UInt32(satBlock)
        _ = N60SatelliteTeeSetSatellite(tee, UInt32(slotIndex), try XCTUnwrap(n60_satellite_create(&cfg), label))
        let slot = try XCTUnwrap(N60SatelliteTeeSlot(tee, UInt32(slotIndex)), label)
        N60SatelliteTeeActivate(tee, UInt32(slotIndex))

        capture(bridge, frames: 512)
        // The master clock is exact; the satellite runs satelliteDriftPpm fast, as a second DAC's crystal would.
        let satActual = satelliteRate * (1 + satelliteDriftPpm * 1e-6)
        var masterTime = 5_000.0
        var satTime = 5_000.0 + 0.0013
        var masterOut = [Float](repeating: -1, count: masterBlock * 4)
        var satOut = [Float](repeating: -1, count: satBlock * 2)
        let duration = 25.0
        let end = 5_000.0 + duration
        var masterFrame = [Float](repeating: 0, count: 4)
        var satFrame = [Float](repeating: 0, count: 2)
        while min(masterTime, satTime) < end {
            if masterTime <= satTime {
                renderMaster(tee, &masterOut, frames: masterBlock, host: masterTime)
                capture(bridge, frames: masterBlock)
                masterFrame = Array(masterOut[(masterBlock - 1) * 4..<masterBlock * 4])
                masterTime += Double(masterBlock) / masterRate
            } else {
                renderSatellite(slot, &satOut, frames: satBlock, host: satTime)
                satFrame = Array(satOut[(satBlock - 1) * 2..<satBlock * 2])
                satTime += Double(satBlock) / satActual
            }
        }
        let expected = expectedPhysical()
        for c in 0..<4 { XCTAssertEqual(masterFrame[c], expected[c], accuracy: 1e-4, "\(label): master channel \(c)") }
        for c in 0..<2 { XCTAssertEqual(satFrame[c], expected[4 + c], accuracy: 2e-3, "\(label): satellite channel \(c)") }
        var status = n60_satellite_status()
        n60_satellite_status_get(slot.pointee.satellite, &status)
        XCTAssertEqual(status.state, UInt32(N60_CLOCK_STATE_LOCKED), label)
        XCTAssertEqual(status.underruns, 0, label)
        XCTAssertEqual(status.overruns, 0, label)
        XCTAssertEqual(N60SatelliteSlotOversizedBlocks(slot), 0, label)
        XCTAssertEqual(N60SatelliteTeeOversizedBlocks(tee), 0, label)

        // The satellite going away never touches the master: quiesce, keep rendering the master.
        XCTAssertTrue(N60SatelliteTeeQuiesce(tee, UInt32(slotIndex)), label)
        for _ in 0..<50 {
            renderMaster(tee, &masterOut, frames: masterBlock, host: masterTime)
            capture(bridge, frames: masterBlock)
            masterTime += Double(masterBlock) / masterRate
        }
        for c in 0..<4 {
            XCTAssertEqual(masterOut[(masterBlock - 1) * 4 + c], expected[c], accuracy: 1e-4, "\(label): master after quiesce \(c)")
        }
        renderSatellite(slot, &satOut, frames: satBlock, host: satTime)
        XCTAssertTrue(satOut.allSatisfy { $0 == 0 }, "\(label): an inactive satellite slot outputs silence")
    }

    func testTeeRejectsBadRangesAndOversizedBlocksGoSilent() throws {
        let bridge = try makeBridge(sampleRate: 48_000, gateFrames: 64)
        defer { N60LiveNChannelBridgeDestroy(bridge) }
        XCTAssertNil(N60SatelliteTeeCreate(bridge, 6, 4, 4, 256))
        let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 256))
        defer { N60SatelliteTeeDestroy(tee) }
        XCTAssertEqual(N60SatelliteTeeAddSlot(tee, 5, 2), -1)
        XCTAssertEqual(N60SatelliteTeeAddSlot(tee, 4, 0), -1)
        var out = [Float](repeating: 1, count: 512 * 4)
        renderMaster(tee, &out, frames: 512, host: 10)
        XCTAssertTrue(out.allSatisfy { $0 == 0 })
        XCTAssertEqual(N60SatelliteTeeOversizedBlocks(tee), 1)
    }

    // MARK: Controller with a fake driver

    /// E37 S4a: the offset probe runs in the master callback after the graph and before the split: it replaces its master
    /// channel bit-exactly from the cued block on, leaves every other channel as the graph rendered it, and a detached
    /// probe touches nothing.
    func testTeeProbeWritesItsChannelsBetweenRenderAndSplit() throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let bridge = try makeBridge(sampleRate: rate, gateFrames: 512)
            defer { N60LiveNChannelBridgeDestroy(bridge) }
            let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4096))
            defer { N60SatelliteTeeDestroy(tee) }
            let signal = ClockOffsetProbeSignal.samples(rate: rate)
            XCTAssertEqual(signal.count, Int((0.05 * rate).rounded()))
            let probe = try XCTUnwrap(n60_clock_probe_create(rate))
            XCTAssertEqual(Int(n60_clock_probe_frames(probe)), signal.count)
            XCTAssertTrue(N60SatelliteTeeSetProbe(tee, probe))
            n60_clock_probe_set_targets(probe, 1, 5)  // master channel 1 and the satellite's first channel
            let block = 256
            var out = [Float]()
            var host = 5_000.0
            capture(bridge, frames: 512)
            for _ in 0..<64 {  // past the start gate and its fade
                renderMaster(tee, &out, frames: block, host: host)
                capture(bridge, frames: block)
                host += Double(block) / rate
            }
            let expected = expectedPhysical()
            n60_clock_probe_cue(probe)
            var played: [Float] = []
            var otherDiffers = false
            while played.count < signal.count + block {
                renderMaster(tee, &out, frames: block, host: host)
                capture(bridge, frames: block)
                host += Double(block) / rate
                for f in 0..<block {
                    played.append(out[f * 4 + 1])
                    for c in [0, 2, 3] where abs(out[f * 4 + c] - expected[c]) > 1e-4 { otherDiffers = true }
                }
            }
            XCTAssertEqual(Array(played.prefix(signal.count)), signal, "\(rate): bit-exact probe on its master channel")
            XCTAssertEqual(played[signal.count + block - 1], expected[1], accuracy: 1e-4, "\(rate): the graph output returns")
            XCTAssertFalse(otherDiffers, "\(rate): other master channels untouched")
            var status = n60_clock_probe_status()
            n60_clock_probe_status_get(probe, &status)
            XCTAssertEqual(status.played, 1, "\(rate): once per cue")

            XCTAssertTrue(N60SatelliteTeeSetProbe(tee, nil))
            n60_clock_probe_cue(probe)
            renderMaster(tee, &out, frames: block, host: host)
            XCTAssertEqual(out[(block - 1) * 4 + 1], expected[1], accuracy: 1e-4, "\(rate): a detached probe plays nothing")
            n60_clock_probe_destroy(probe)
        }
    }

    func testControllerWaitsForTheSameDeviceAndRestartsOnReturnAndWake() throws {
        let bridge = UnsafeMutablePointer<N60LiveNChannelBridge>.allocate(capacity: 1)
        defer { bridge.deallocate() }
        let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4096))
        defer { N60SatelliteTeeDestroy(tee) }
        let driver = FakeSatelliteDriver()
        driver.devices = [Self.device(id: 11, uid: "sub", channels: 2, rate: 44_100)]
        let controller = try XCTUnwrap(SatelliteOutputController(
            tee: tee, satellites: [SatelliteChannelLayout(uid: "sub", firstChannel: 4, channelCount: 2)],
            masterRate: 48_000, masterBufferFrames: 256, driver: driver, events: nil))
        controller.start()
        XCTAssertEqual(controller.reports().map(\.state), [.running])
        XCTAssertEqual(driver.log, ["create 11", "start 11"])

        // Unplug: the satellite stops and waits; nothing else is touched.
        driver.devices = []
        controller.refresh()
        if case .waitingForDevice = controller.reports()[0].state {} else { XCTFail("expected waiting") }
        XCTAssertEqual(driver.log.suffix(2), ["stop 11", "destroy 11"])

        // The same UID returns under a new device ID.
        driver.devices = [Self.device(id: 12, uid: "sub", channels: 2, rate: 44_100)]
        controller.refresh()
        XCTAssertEqual(controller.reports().map(\.state), [.running])
        XCTAssertEqual(driver.log.suffix(2), ["create 12", "start 12"])
        XCTAssertGreaterThan(controller.reports()[0].addedLatencySeconds, 0)

        // A device list event that changes nothing restarts nothing.
        let before = driver.log.count
        controller.refresh()
        XCTAssertEqual(driver.log.count, before)

        // Wake restarts the satellite cleanly.
        controller.didWake()
        XCTAssertEqual(driver.log.suffix(4), ["stop 12", "destroy 12", "create 12", "start 12"])

        controller.stop()
        XCTAssertEqual(driver.log.suffix(2), ["stop 12", "destroy 12"])
    }

    /// E39 S8 (G19): the offset check waits as long as the longest buffer needs for its stamps, never under 8 s.
    func testStampWaitGrowsWithALongBufferAtEveryRate() throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let bridge = UnsafeMutablePointer<N60LiveNChannelBridge>.allocate(capacity: 1)
            defer { bridge.deallocate() }
            let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 32_768))
            defer { N60SatelliteTeeDestroy(tee) }
            let driver = FakeSatelliteDriver()
            driver.devices = [Self.device(id: 11, uid: "sub", channels: 2, rate: rate)]
            driver.buffer = 16_384
            let controller = try XCTUnwrap(SatelliteOutputController(
                tee: tee, satellites: [SatelliteChannelLayout(uid: "sub", firstChannel: 4, channelCount: 2)],
                masterRate: rate, masterBufferFrames: 256, driver: driver, events: nil))
            controller.start()
            XCTAssertEqual(controller.offsetStampWaitSeconds(for: 32), max(8, 40 * 16_384 / rate), accuracy: 1e-9, "\(rate)")
            controller.stop()
        }
    }

    func testControllerKeepsWaitingWhenTheDeviceFailsToStart() throws {
        let bridge = UnsafeMutablePointer<N60LiveNChannelBridge>.allocate(capacity: 1)
        defer { bridge.deallocate() }
        let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4096))
        defer { N60SatelliteTeeDestroy(tee) }
        let driver = FakeSatelliteDriver()
        driver.devices = [Self.device(id: 21, uid: "sub", channels: 2, rate: 48_000)]
        driver.startStatus = -1
        let controller = try XCTUnwrap(SatelliteOutputController(
            tee: tee, satellites: [SatelliteChannelLayout(uid: "sub", firstChannel: 4, channelCount: 2)],
            masterRate: 48_000, masterBufferFrames: 256, driver: driver, events: nil))
        controller.start()
        if case .waitingForDevice = controller.reports()[0].state {} else { XCTFail("expected waiting") }
        XCTAssertEqual(driver.log.suffix(1), ["destroy 21"])
        driver.startStatus = noErr
        controller.refresh()
        XCTAssertEqual(controller.reports().map(\.state), [.running])
        controller.stop()
    }

    /// G8: a satellite whose rate or buffer size changes at runtime is rebuilt at the new settings, driven by the observer.
    func testControllerRebuildsWhenTheSatelliteRateOrBufferSizeChanges() throws {
        let bridge = UnsafeMutablePointer<N60LiveNChannelBridge>.allocate(capacity: 1)
        defer { bridge.deallocate() }
        let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4096))
        defer { N60SatelliteTeeDestroy(tee) }
        let driver = FakeSatelliteDriver()
        driver.devices = [Self.device(id: 31, uid: "sub", channels: 2, rate: 44_100)]
        let controller = try XCTUnwrap(SatelliteOutputController(
            tee: tee, satellites: [SatelliteChannelLayout(uid: "sub", firstChannel: 4, channelCount: 2)],
            masterRate: 48_000, masterBufferFrames: 256, driver: driver, events: nil))
        controller.start()
        let observer = try XCTUnwrap(driver.handlers[31])
        XCTAssertEqual(driver.log, ["create 31", "start 31"])

        // Nothing changed: the observer firing restarts nothing.
        observer()
        XCTAssertEqual(driver.log.count, 2)

        // The device's rate changes.
        driver.devices = [Self.device(id: 31, uid: "sub", channels: 2, rate: 96_000)]
        observer()
        XCTAssertEqual(driver.log.suffix(4), ["stop 31", "destroy 31", "create 31", "start 31"])
        XCTAssertEqual(controller.reports().map(\.state), [.running])

        // Its buffer size changes.
        driver.buffer = 480
        observer()
        XCTAssertEqual(driver.log.suffix(4), ["stop 31", "destroy 31", "create 31", "start 31"])
        XCTAssertEqual(driver.log.count, 10)
        controller.stop()
    }

    /// E37 S6 (G22): the restart events that make a measured offset stale (wake, unplug and return, a rate change) each
    /// count once on the satellite's report, driven through the fake driver; a buffer-size rebuild and an idle device-list
    /// event count nothing, and a satellite that is waiting for its device keeps the count until it comes back.
    func testControllerCountsWakeReturnAndRateChangeButNotABufferSizeChange() throws {
        let bridge = UnsafeMutablePointer<N60LiveNChannelBridge>.allocate(capacity: 1)
        defer { bridge.deallocate() }
        let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4096))
        defer { N60SatelliteTeeDestroy(tee) }
        let driver = FakeSatelliteDriver()
        driver.devices = [Self.device(id: 41, uid: "sub", channels: 2, rate: 48_000)]
        let controller = try XCTUnwrap(SatelliteOutputController(
            tee: tee, satellites: [SatelliteChannelLayout(uid: "sub", firstChannel: 4, channelCount: 2)],
            masterRate: 48_000, masterBufferFrames: 256, driver: driver, events: nil))
        func stale() throws -> (UInt64, OffsetStaleEvent?) {
            let report = try XCTUnwrap(controller.reports().first)
            return (report.staleGeneration, report.staleEvent)
        }

        // The first bring-up is not a restart.
        controller.start()
        XCTAssertEqual(try stale().0, 0)
        XCTAssertNil(try stale().1)
        controller.refresh()
        XCTAssertEqual(try stale().0, 0, "a device-list event that changes nothing is not a restart")

        // Wake.
        controller.didWake()
        XCTAssertEqual(try stale().0, 1)
        XCTAssertEqual(try stale().1, .wake)

        // Unplug: nothing counts while the device is away; its return under a new device ID counts once.
        driver.devices = []
        controller.refresh()
        XCTAssertEqual(try stale().0, 1)
        controller.refresh()
        XCTAssertEqual(try stale().0, 1)
        driver.devices = [Self.device(id: 42, uid: "sub", channels: 2, rate: 48_000)]
        controller.refresh()
        XCTAssertEqual(controller.reports().map(\.state), [.running])
        XCTAssertEqual(try stale().0, 2)
        XCTAssertEqual(try stale().1, .returned)

        // A rate change, reported by the device-settings observer.
        let observer = try XCTUnwrap(driver.handlers[42])
        driver.devices = [Self.device(id: 42, uid: "sub", channels: 2, rate: 96_000)]
        observer()
        XCTAssertEqual(try stale().0, 3)
        XCTAssertEqual(try stale().1, .rateChange)

        // A buffer-size change rebuilds the satellite but leaves the offset valid.
        let rebuilds = driver.log.count
        driver.buffer = 480
        try XCTUnwrap(driver.handlers[42])()
        XCTAssertEqual(driver.log.count, rebuilds + 4, "the satellite was rebuilt at the new buffer size")
        XCTAssertEqual(try stale().0, 3)
        XCTAssertEqual(try stale().1, .rateChange)
        controller.stop()
    }

    // MARK: Eligibility and layout (the flags-off path stays the aggregate)

    func testOnlyAFlaggedMultiDeviceRouteOnItsReferenceUsesSatellites() {
        let multi = Self.plan(uids: ["main", "sub"], reference: "main")
        XCTAssertTrue(SatelliteOutputController.isEligible(routePlan: multi, selectedOutputUID: "main", flagEnabled: true))
        XCTAssertFalse(SatelliteOutputController.isEligible(routePlan: multi, selectedOutputUID: "main", flagEnabled: false))
        XCTAssertFalse(SatelliteOutputController.isEligible(routePlan: multi, selectedOutputUID: "sub", flagEnabled: true))
        let single = Self.plan(uids: ["main"], reference: "main")
        XCTAssertFalse(SatelliteOutputController.isEligible(routePlan: single, selectedOutputUID: "main", flagEnabled: true))
        XCTAssertTrue(FeatureFlag.clockSync.graduated, "graduated in E37 S6")
    }

    func testLayoutFlattensDevicesInRouteOrderAndNeedsEveryDevice() {
        let plan = Self.plan(uids: ["sub", "main"], reference: "main")
        let devices = [
            Self.device(id: 1, uid: "main", channels: 4, rate: 48_000),
            Self.device(id: 2, uid: "sub", channels: 2, rate: 44_100),
        ]
        let layout = SatelliteOutputController.layout(routePlan: plan, devices: devices)
        XCTAssertEqual(layout?.master, SatelliteChannelLayout(uid: "main", firstChannel: 2, channelCount: 4))
        XCTAssertEqual(layout?.satellites, [SatelliteChannelLayout(uid: "sub", firstChannel: 0, channelCount: 2)])
        XCTAssertNil(SatelliteOutputController.layout(routePlan: plan, devices: [devices[0]]))
    }

    // MARK: Fixtures

    private static func device(id: AudioDeviceID, uid: String, channels: UInt32, rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: uid, nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: channels)
    }

    private static func plan(uids: [String], reference: String) -> LiveNChannelOutputRoutePlan {
        LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: uids, referenceDeviceUID: reference, physicalChannelCount: 6,
            programPhysicalChannels: programPhysicalChannels, subwooferPhysicalChannels: [], subwooferCount: 0,
            bassManagementEnabled: false, speakerCalibrations: [:], subwooferCalibrations: [])
    }

    private func timestamp(_ seconds: Double) -> AudioTimeStamp {
        var ts = AudioTimeStamp()
        ts.mFlags = .hostTimeValid
        ts.mHostTime = AudioConvertNanosToHostTime(UInt64(seconds * 1e9))
        return ts
    }

    /// The master device exposes its four channels as two stereo buffers, to cover a multi-buffer layout.
    private func renderMaster(_ tee: UnsafeMutablePointer<N60SatelliteTee>, _ out: inout [Float], frames: Int, host: Double) {
        var left = [Float](repeating: -1, count: frames * 2)
        var right = [Float](repeating: -1, count: frames * 2)
        var now = timestamp(host)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                let raw = UnsafeMutableRawPointer.allocate(
                    byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size, alignment: 8)
                defer { raw.deallocate() }
                let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
                list.pointee.mNumberBuffers = 2
                withUnsafeMutablePointer(to: &list.pointee.mBuffers) { first in
                    let buffers = UnsafeMutableBufferPointer(start: first, count: 2)
                    buffers[0] = AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: UnsafeMutableRawPointer(l.baseAddress))
                    buffers[1] = AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: UnsafeMutableRawPointer(r.baseAddress))
                }
                var unused = AudioBufferList()
                _ = N60SatelliteMasterIOProc(0, &now, &unused, &now, list, &now, UnsafeMutableRawPointer(tee))
            }
        }
        if out.count != frames * 4 { out = [Float](repeating: 0, count: frames * 4) }
        for f in 0..<frames {
            out[f * 4] = left[f * 2]
            out[f * 4 + 1] = left[f * 2 + 1]
            out[f * 4 + 2] = right[f * 2]
            out[f * 4 + 3] = right[f * 2 + 1]
        }
    }

    private func renderSatellite(_ slot: UnsafeMutablePointer<N60SatelliteSlot>, _ out: inout [Float], frames: Int, host: Double) {
        if out.count != frames * 2 { out = [Float](repeating: -1, count: frames * 2) }
        var now = timestamp(host)
        out.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: UnsafeMutableRawPointer(buffer.baseAddress)))
            var unused = AudioBufferList()
            _ = N60SatelliteSlotIOProc(0, &now, &unused, &now, &list, &now, UnsafeMutableRawPointer(slot))
        }
    }

    private func capture(_ bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, frames: Int) {
        var samples = [Float](repeating: 0, count: frames * 6)
        for frame in 0..<frames {
            for stream in 0..<6 { samples[frame * 6 + stream] = programValue(Self.streamToCanonical[stream]) }
        }
        var timestamp = AudioTimeStamp()
        samples.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 6, mDataByteSize: UInt32(buffer.count * 4), mData: UnsafeMutableRawPointer(buffer.baseAddress)))
            var unused = AudioBufferList()
            _ = N60LiveNChannelCaptureIOProc(0, &timestamp, &list, &timestamp, &unused, &timestamp, UnsafeMutableRawPointer(bridge))
        }
    }

    private func makeBridge(sampleRate: Double, gateFrames: UInt32) throws -> UnsafeMutablePointer<N60LiveNChannelBridge> {
        let plan = Self.plan(uids: ["interface"], reference: "interface")
        let graph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: sampleRate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false))
        let descriptions = Self.streamLabels.map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        let mapped = descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), graph.programLayout, &inputMap)
        }
        XCTAssertTrue(mapped)
        let bridge = try XCTUnwrap(N60LiveNChannelBridgeCreate(16_384, inputMap, graph, gateFrames, 1))
        var configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: sampleRate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false)))
        configuration.maxBlockFrames = 4_096
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        XCTAssertTrue(N60LiveNChannelBridgeAttachGraph(
            bridge, try XCTUnwrap(host.rawGraph), UInt32(configuration.channelCount), configuration.maxBlockFrames))
        hosts.append(host)
        return bridge
    }
}

/// A fake Core Audio driver for the satellite path (shared with `ClockSyncEndToEndTests`).
final class FakeSatelliteDriver: SatelliteDeviceDriving {
    var devices: [AudioOutputDevice] = []
    var log: [String] = []
    var startStatus: OSStatus = noErr
    private var nextProc = 1

    func outputDevices() -> [AudioOutputDevice] { devices }
    var buffer: UInt32 = 240
    var handlers: [AudioDeviceID: () -> Void] = [:]
    func bufferFrames(of deviceID: AudioDeviceID) -> UInt32? { buffer }
    var timings: [AudioDeviceID: SatelliteOutputTiming] = [:]
    func outputTiming(of deviceID: AudioDeviceID) -> SatelliteOutputTiming? { timings[deviceID] }

    private final class Token {}
    func observeDeviceSettings(deviceID: AudioDeviceID, handler: @escaping () -> Void) -> AnyObject? {
        handlers[deviceID] = handler
        return Token()
    }

    func createIOProc(deviceID: AudioDeviceID, proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer)
        -> (status: OSStatus, procID: AudioDeviceIOProcID?) {
        log.append("create \(deviceID)")
        defer { nextProc += 1 }
        return (noErr, unsafeBitCast(nextProc, to: AudioDeviceIOProcID.self))
    }

    func start(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) -> OSStatus {
        log.append("start \(deviceID)")
        return startStatus
    }

    func stop(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) { log.append("stop \(deviceID)") }
    func destroy(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) { log.append("destroy \(deviceID)") }
}
