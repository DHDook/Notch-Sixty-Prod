import CoreAudio
import XCTest
@testable import NotchSixty

// E36 S3: the app side of the driver's programme ring, on a fake plug-in and in-memory rings, at the eight standard rates.
final class VirtualDeviceCaptureTests: XCTestCase {
    static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    final class FakePlugIn: DriverPluginAccess {
        var writes: [(selector: UInt32, data: Data)] = []
        var failSelector: UInt32?
        func pluginObject(forBundleID bundleID: String) -> AudioObjectID? { 77 }
        func readUInt32(object: AudioObjectID, selector: UInt32) -> (status: OSStatus, value: UInt32) { (noErr, N60_VD_PROTOCOL_VERSION) }
        func writeData(object: AudioObjectID, selector: UInt32, data: Data) -> OSStatus {
            if selector == failSelector { return kAudioHardwareUnknownPropertyError }
            writes.append((selector, data))
            return noErr
        }
        func scalars() -> [Double] {
            writes.filter { $0.selector == N60_VD_PROP_CLOCK_SCALAR }.map { $0.data.withUnsafeBytes { $0.loadUnaligned(as: Double.self) } }
        }
    }

    /// Plain memory standing in for the shared-memory object the driver writes.
    final class MemoryRing: VirtualRingMapping {
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(N60_VD_RING_BYTES), alignment: 4096)
        var base: UnsafeRawPointer { UnsafeRawPointer(storage) }
        var bytes: Int { Int(N60_VD_RING_BYTES) }
        init(channels: UInt32, rate: Double) {
            memset(storage, 0, bytes)
            XCTAssertEqual(n60_vd_ring_writer_init(storage, bytes, channels, UInt32(rate)), N60_VD_OK)
        }
        deinit { storage.deallocate() }
        func write(frames: Int, channels: Int, value: Float) {
            let block = [Float](repeating: value, count: frames * channels)
            _ = block.withUnsafeBufferPointer { n60_vd_ring_write(storage, $0.baseAddress, UInt32(frames), 1) }
        }
    }

    struct FakeMapper: VirtualRingMapper {
        var ring: MemoryRing?
        var errorCode: Int32 = ENOENT
        var requestedNames: Box = Box()
        final class Box { var names: [String] = [] }
        func map(name: String) -> Result<any VirtualRingMapping, VirtualRingMapError> {
            requestedNames.names.append(name)
            if let ring { return .success(ring) }
            return .failure(.unavailable(errorCode))
        }
    }

    private func configuration(rate: Double = 48_000, layout: VirtualDeviceLayout = .stereo, output: String = "dac-uid") -> VirtualDeviceCaptureSource.Configuration {
        .init(outputUID: output, dacRate: rate, dacRates: Self.rates, layout: layout, maxCallbackFrames: 512,
              appGroupID: "ABCDE12345.group.n60vd", plugIn: 77)
    }

    func testLayoutCodesMatchTheProtocolHeader() {
        XCTAssertEqual(VirtualDeviceLayout.stereo.rawValue, N60_VD_LAYOUT_STEREO)
        XCTAssertEqual(VirtualDeviceLayout.surround51.rawValue, N60_VD_LAYOUT_5_1)
        XCTAssertEqual(VirtualDeviceLayout.surround71.rawValue, N60_VD_LAYOUT_7_1)
        XCTAssertEqual(VirtualDeviceLayout.surround514.rawValue, N60_VD_LAYOUT_5_1_4)
        XCTAssertEqual(VirtualDeviceLayout.surround714.rawValue, N60_VD_LAYOUT_7_1_4)
        XCTAssertEqual(VirtualDeviceLayout.surround31.rawValue, N60_VD_LAYOUT_3_1)
        XCTAssertEqual(VirtualDeviceLayout.surround512.rawValue, N60_VD_LAYOUT_5_1_2)
        XCTAssertEqual(VirtualDeviceLayout.surround916.rawValue, N60_VD_LAYOUT_9_1_6)
        XCTAssertEqual(VirtualDeviceLayout.allCases.map(\.channelCount), [2, 6, 8, 10, 12, 4, 8, 16])
        for layout in VirtualDeviceLayout.allCases {
            XCTAssertLessThanOrEqual(layout.channelCount, Int(N60_VD_RING_MAX_CHANNELS))
        }
    }

    func testRingNameStaysWithinThePosixLimit() {
        XCTAssertEqual(VirtualRingNaming.shmName(appGroupID: "ABCDE12345.group.n60vd"), "ABCDE12345.group.n60vd/n60vd")
        XCTAssertNil(VirtualRingNaming.shmName(appGroupID: "ABCDE12345.group.com.dhdook.notchsixty"))
        XCTAssertNil(VirtualRingNaming.shmName(appGroupID: ""))
    }

    func testRefusesTheVirtualDeviceAsOutput() {
        let source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: MemoryRing(channels: 2, rate: 48_000)), access: FakePlugIn())
        let bridge = N60RealtimeAudioBridgeCreate(4096)!
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        XCTAssertThrowsError(try source.open(configuration(output: N60_VD_DEVICE_UID), bridge: bridge)) {
            XCTAssertEqual($0 as? VirtualDeviceCaptureSource.OpenError, .outputIsVirtualDevice)
        }
        XCTAssertFalse(source.isOpen)
    }

    func testOpenPinsRateAndLayoutAndMapsTheNamedRing() throws {
        let plugIn = FakePlugIn()
        let mapper = FakeMapper(ring: MemoryRing(channels: 12, rate: 384_000))
        let source = VirtualDeviceCaptureSource(mapper: mapper, access: plugIn)
        let bridge = N60RealtimeAudioBridgeCreate(4096)!
        defer { source.close(); N60RealtimeAudioBridgeDestroy(bridge) }
        try source.open(configuration(rate: 384_000, layout: .surround714), bridge: bridge)
        XCTAssertEqual(mapper.requestedNames.names, ["ABCDE12345.group.n60vd/n60vd"])
        XCTAssertEqual(source.captureDeviceID, AudioDeviceID(kAudioObjectUnknown), "no input stream, no capture device")
        let rates = plugIn.writes.first { $0.selector == N60_VD_PROP_DAC_RATES }!.data
        let decoded = rates.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        XCTAssertEqual(decoded, [384_000], "rate following is off: only the DAC's rate is offered")
        let layout = plugIn.writes.first { $0.selector == N60_VD_PROP_LAYOUT }!.data
        XCTAssertEqual(layout.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }, N60_VD_LAYOUT_7_1_4)
        XCTAssertThrowsError(try source.open(configuration(), bridge: bridge)) {
            XCTAssertEqual($0 as? VirtualDeviceCaptureSource.OpenError, .alreadyOpen)
        }
    }

    /// Moves its rate as the real driver does: it keeps the current one while that is in the written list, and otherwise
    /// takes the nearest. A fresh driver runs at 48 kHz and offers the standard rates.
    final class RateDriver: DriverPluginAccess {
        var rate = 48_000.0
        var offered = VirtualDeviceCaptureTests.rates
        func pluginObject(forBundleID bundleID: String) -> AudioObjectID? { 77 }
        func readUInt32(object: AudioObjectID, selector: UInt32) -> (status: OSStatus, value: UInt32) { (noErr, N60_VD_PROTOCOL_VERSION) }
        func writeData(object: AudioObjectID, selector: UInt32, data: Data) -> OSStatus {
            guard selector == N60_VD_PROP_DAC_RATES else { return noErr }
            offered = stride(from: 0, to: data.count, by: 8).map { offset in
                data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Double.self) }
            }
            if !offered.contains(rate) { rate = offered.min { abs($0 - rate) < abs($1 - rate) }! }
            return noErr
        }
    }

    func testAFreshDriverMovesToTheDACRateAtEveryRate() throws {
        let bridge = N60RealtimeAudioBridgeCreate(4096)!
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        for rate in Self.rates {
            for follows in [false, true] {
                let driver = RateDriver()
                let source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: MemoryRing(channels: 2, rate: rate)), access: driver)
                defer { source.close() }
                var chosen = configuration(rate: rate)
                chosen.followsPlayerRate = follows
                try source.open(chosen, bridge: bridge)
                XCTAssertEqual(driver.rate, rate, "following \(follows)")
                XCTAssertEqual(driver.offered, follows ? Self.rates : [rate], "\(rate) Hz, following \(follows)")
            }
        }
    }

    /// The switch in Settings reaches the open session: the model, the engine switcher, the selection, the source.
    @MainActor
    func testTogglingRateFollowingWhileOpenRewritesTheList() throws {
        final class Store: RateFollowingStore { var isEnabled = false }
        let driver = RateDriver()
        let selection = DriverCaptureSelection()
        let switcher = DriverEngineSwitcher(selection: selection, request: {
            DriverCaptureSelection.Request(
                plugIn: 77, appGroupID: "ABCDE12345.group.n60vd", access: driver,
                mapper: FakeMapper(ring: MemoryRing(channels: 2, rate: 96_000)), scheduler: QuietScheduler(),
                dacRates: { _, _ in Self.rates })
        })
        switcher.hooks.applySource(.virtualDriver)
        var token = 0
        let proc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }
        let attachment = try DriverCaptureAttachment.open(
            try XCTUnwrap(selection.current), outputUID: "dac", outputDeviceID: 5, dacRate: 96_000, maxCallbackFrames: 512,
            layout: .stereo, clientData: &token, captureProc: proc, outputProc: proc)
        defer { attachment.close() }
        XCTAssertEqual(driver.offered, [96_000])
        let model = AudioInputPathModel(probe: { .inUse(version: 1) }, downloadURL: nil, openURL: { _ in })
        model.engineSwitcher = switcher
        model.rateFollower = DriverRateFollower(store: Store(), ports: DriverRatePorts(
            playerRate: { driver.rate }, dacRate: { 96_000 }, dacRates: { Self.rates }, setDACRate: { _ in false }))
        model.setRateFollowing(true)
        XCTAssertEqual(driver.offered, Self.rates)
        XCTAssertEqual(driver.rate, 96_000, "the longer list does not move the driver")
        driver.rate = 44_100  // a player picks another rate
        model.setRateFollowing(false)
        XCTAssertEqual(driver.offered, [96_000])
        XCTAssertEqual(driver.rate, 96_000, "the driver is brought back to the DAC")

        // Following on, and the DAC refuses the player's rate: the driver goes back to the DAC's, following stays on.
        model.select(.virtualDriver)
        model.setRateFollowing(true)
        driver.rate = 44_100
        model.refresh(); model.refresh()
        XCTAssertEqual(driver.rate, 96_000, "not left apart from the DAC")
        XCTAssertEqual(driver.offered, Self.rates)
    }

    private final class QuietScheduler: LeaseScheduler {
        final class Timer: LeaseTimer { func cancel() {} }
        func schedule(everyMs interval: UInt32, _ handler: @escaping @Sendable () -> Void) -> any LeaseTimer { Timer() }
    }

    /// Records what the session's capture proc is handed. Plain statics: the callback is a C function pointer.
    private enum Heard {
        nonisolated(unsafe) static var samples: [Float] = []
    }

    /// While a player holds the driver at another rate than the DAC's, the DAC gets silence, nothing steers, and when the
    /// rates agree again the reader primes afresh, with none of the audio written at the wrong rate.
    func testARingAtAnotherRateIsSilenceThenACleanRestart() throws {
        let capture: AudioDeviceIOProc = { _, _, input, _, _, _, _ in
            let buffer = input.pointee.mBuffers
            let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
            Heard.samples.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(buffer.mDataByteSize) / 4))
            return noErr
        }
        for rate in Self.rates {
            let other = rate == 48_000 ? 44_100.0 : 48_000.0
            let ring = MemoryRing(channels: 2, rate: rate)
            let plugIn = FakePlugIn()
            let source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: ring), access: plugIn)
            var token = 0
            try source.open(configuration(rate: rate), clientData: &token, captureProc: capture, outputProc: capture)
            defer { source.close() }
            let pump = try XCTUnwrap(source.pump)
            func run(blocks: Int, value: Float) {
                for _ in 0..<blocks {
                    ring.write(frames: 512, channels: 2, value: value)
                    N60VirtualRingPumpProcess(pump, 512)
                }
            }
            func restart(at rate: Double) {
                XCTAssertEqual(n60_vd_ring_writer_init(ring.storage, ring.bytes, 2, UInt32(rate)), N60_VD_OK)
            }

            Heard.samples = []
            ring.write(frames: 1024, channels: 2, value: 0.25)  // the cushion, so the fill after each read is the target
            run(blocks: 8, value: 0.25)
            XCTAssertEqual(Heard.samples.last, 0.25, "\(rate) Hz plays")
            XCTAssertNotNil(source.steerOnce(dt: 0.25))

            restart(at: other)
            Heard.samples = []
            run(blocks: 200, value: 0.5)
            XCTAssertEqual(Heard.samples.count, 200 * 512 * 2, "the bridge still gets full blocks")
            XCTAssertTrue(Heard.samples.allSatisfy { $0 == 0 }, "\(other) Hz ring on a \(rate) Hz DAC")
            XCTAssertEqual(source.counters?.underrunFrames, 0)
            XCTAssertEqual(source.counters?.fillFrames, 0)
            XCTAssertNil(source.steerOnce(dt: 0.25), "nothing to steer on")

            // The rates agree again in the same ring (no restart): the backlog written meanwhile is not played.
            UnsafeMutableRawPointer(ring.storage).storeBytes(
                of: UInt32(rate), toByteOffset: MemoryLayout.offset(of: \n60_vd_ring_header.sampleRate)!, as: UInt32.self)
            Heard.samples = []
            run(blocks: 1, value: 0.25)
            ring.write(frames: 1024, channels: 2, value: 0.25)
            run(blocks: 8, value: 0.25)
            XCTAssertEqual(Heard.samples.first, 0, "primes afresh")
            XCTAssertEqual(Heard.samples.last, 0.25)
            XCTAssertFalse(Heard.samples.contains(0.5), "\(rate) Hz: no audio from the other rate")
            XCTAssertEqual(source.counters?.underrunFrames, 512, "one priming block, no more")
            XCTAssertEqual(source.counters?.droppedFrames, 0)
            XCTAssertEqual(try XCTUnwrap(source.steerOnce(dt: 0.25)), 1, accuracy: 2e-4, "\(rate) Hz: no windup")
        }
    }

    func testMissingOrInvalidRingAndFailedControlReportWithoutFallback() {
        let bridge = N60RealtimeAudioBridgeCreate(4096)!
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        var source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: nil), access: FakePlugIn())
        XCTAssertThrowsError(try source.open(configuration(), bridge: bridge)) {
            XCTAssertEqual($0 as? VirtualDeviceCaptureSource.OpenError, .ringUnavailable(ENOENT))
        }
        let blank = MemoryRing(channels: 2, rate: 48_000)
        memset(blank.storage, 0, 64)  // wipes the magic
        source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: blank), access: FakePlugIn())
        XCTAssertThrowsError(try source.open(configuration(), bridge: bridge)) {
            XCTAssertEqual($0 as? VirtualDeviceCaptureSource.OpenError, .ringInvalid(N60_VD_ERR_MAGIC))
        }
        let refusing = FakePlugIn()
        refusing.failSelector = N60_VD_PROP_LAYOUT
        source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: MemoryRing(channels: 2, rate: 48_000)), access: refusing)
        XCTAssertThrowsError(try source.open(configuration(), bridge: bridge)) {
            XCTAssertEqual($0 as? VirtualDeviceCaptureSource.OpenError, .controlFailed(kAudioHardwareUnknownPropertyError))
        }
        XCTAssertFalse(source.isOpen)
    }

    /// A driver that answers the layout write with `status`, as one that predates the code does.
    final class RefusingDriver: DriverPluginAccess {
        let status: OSStatus
        var refusedSelector = N60_VD_PROP_LAYOUT
        init(status: OSStatus) { self.status = status }
        func pluginObject(forBundleID bundleID: String) -> AudioObjectID? { 77 }
        func readUInt32(object: AudioObjectID, selector: UInt32) -> (status: OSStatus, value: UInt32) { (noErr, N60_VD_PROTOCOL_VERSION) }
        func writeData(object: AudioObjectID, selector: UInt32, data: Data) -> OSStatus {
            selector == refusedSelector ? status : noErr
        }
    }

    /// E36 S15 (G83): only a refused value on a newer code asks for a driver update, and nothing opens.
    func testAnOlderDriverAsksForAnUpdateOnlyForTheNewerLayouts() {
        let bridge = N60RealtimeAudioBridgeCreate(4096)!
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        func error(_ driver: RefusingDriver, _ layout: VirtualDeviceLayout) -> VirtualDeviceCaptureSource.OpenError? {
            let mapper = FakeMapper(ring: MemoryRing(channels: UInt32(layout.channelCount), rate: 48_000))
            let source = VirtualDeviceCaptureSource(mapper: mapper, access: driver)
            var thrown: VirtualDeviceCaptureSource.OpenError?
            XCTAssertThrowsError(try source.open(configuration(layout: layout), bridge: bridge)) {
                thrown = $0 as? VirtualDeviceCaptureSource.OpenError
            }
            XCTAssertFalse(source.isOpen, "\(layout)")
            XCTAssertTrue(mapper.requestedNames.names.isEmpty, "the ring of another layout is never read: \(layout)")
            return thrown
        }
        let badValue = OSStatus(kAudioHardwareIllegalOperationError)
        for layout in VirtualDeviceLayout.allCases {
            let newer = [.surround31, .surround512, .surround916].contains(layout)
            XCTAssertEqual(layout.needsNewerDriver, newer, "\(layout)")
            XCTAssertEqual(error(RefusingDriver(status: badValue), layout),
                           newer ? .layoutNeedsDriverUpdate : .controlFailed(badValue), "\(layout)")
            let other = OSStatus(kAudioHardwareUnspecifiedError)
            XCTAssertEqual(error(RefusingDriver(status: other), layout), .controlFailed(other), "\(layout)")
            let rates = RefusingDriver(status: badValue)
            rates.refusedSelector = N60_VD_PROP_DAC_RATES
            XCTAssertEqual(error(rates, layout), .controlFailed(badValue), "a refused rate list is not an old driver: \(layout)")
        }
    }

    func testClockScalarIsClampedToTheProtocolRange() {
        let plugIn = FakePlugIn()
        let writer = DriverControlWriter(access: plugIn)
        writer.writeClockScalar(plugIn: 77, 1.5)
        writer.writeClockScalar(plugIn: 77, 0.5)
        writer.writeClockScalar(plugIn: 77, 1.0002)
        XCTAssertEqual(plugIn.scalars(), [1.001, 0.999, 1.0002])
    }

    /// The pump hands ring frames to the bridge through the same entry the tap's capture proc uses, at every rate and
    /// channel count; a 16-channel ring at 384 kHz fits the fixed ring.
    func testPumpFeedsTheBridgeAtEveryRateAndLayout() throws {
        for rate in Self.rates {
            for layout in VirtualDeviceLayout.allCases {
                let ring = MemoryRing(channels: UInt32(layout.channelCount), rate: rate)
                let source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: ring), access: FakePlugIn())
                let bridge = N60RealtimeAudioBridgeCreate(UInt32(rate))!
                defer { source.close(); N60RealtimeAudioBridgeDestroy(bridge) }
                try source.open(configuration(rate: rate, layout: layout), bridge: bridge)
                let pump = try XCTUnwrap(source.pump)
                ring.write(frames: 4096, channels: layout.channelCount, value: 0.25)
                for _ in 0..<4 { N60VirtualRingPumpProcess(pump, 512) }
                let snapshot = N60RealtimeAudioBridgeGetSnapshot(bridge)
                XCTAssertEqual(snapshot.capturedFrames, 2048, "\(rate) Hz, \(layout)")
                XCTAssertEqual(snapshot.unsupportedBufferLayouts, 0)
                XCTAssertEqual(source.counters?.underrunFrames, 0)
            }
        }
    }

    /// Closed loop: a simulated driver whose clock is off by up to 200 ppm writes into a real ring, the pump reads it, and the
    /// steering step writes the scalar back through the fake plug-in. Converges inside 10 s with the fill in bounds.
    func testSteeringLoopConvergesAtEveryRate() throws {
        for rate in Self.rates {
            for ppm in [-200.0, 200.0] {
                let plugIn = FakePlugIn()
                let ring = MemoryRing(channels: 2, rate: rate)
                let source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: ring), access: plugIn)
                let bridge = N60RealtimeAudioBridgeCreate(UInt32(rate))!
                defer { source.close(); N60RealtimeAudioBridgeDestroy(bridge) }
                try source.open(configuration(rate: rate), bridge: bridge)
                let pump = try XCTUnwrap(source.pump)
                let block = 512
                let target = Double(max(1024, 2 * 512))
                ring.write(frames: Int(target), channels: 2, value: 0.1)
                var scalar = 1.0
                var carry = 0.0
                var elapsed = 0.0
                var sinceSteer = 0.0
                var worstFill = 0.0
                var maxAfterSettle = 0.0
                while elapsed < 20 {
                    carry += Double(block) * (1 + ppm * 1e-6) * scalar
                    let written = Int(carry)
                    carry -= Double(written)
                    ring.write(frames: written, channels: 2, value: 0.1)
                    N60VirtualRingPumpProcess(pump, UInt32(block))
                    let dt = Double(block) / rate
                    elapsed += dt
                    sinceSteer += dt
                    if sinceSteer >= 0.25 {
                        if let value = source.steerOnce(dt: sinceSteer) { scalar = value }
                        sinceSteer = 0
                    }
                    let fill = Double(source.counters?.fillFrames ?? 0)
                    worstFill = max(worstFill, abs(fill - target))
                    if elapsed > 10 { maxAfterSettle = max(maxAfterSettle, abs(fill - target)) }
                }
                XCTAssertEqual((scalar - 1) * 1e6, -ppm, accuracy: 25, "\(rate) Hz \(ppm) ppm")
                XCTAssertLessThan(maxAfterSettle, 600, "fill settled near the target after 10 s at \(rate) Hz")
                XCTAssertLessThan(worstFill, Double(ring.bytes) / 8 / 4, "bounded throughout")
                XCTAssertEqual(source.counters?.underrunFrames, 0, "no drops at \(rate) Hz")
                XCTAssertEqual(source.counters?.droppedFrames, 0)
            }
        }
    }

    func testSteeringTimerWritesOnlyWhileOpenAndCloseResetsTheClock() throws {
        final class Timer: LeaseTimer { var cancelled = false; func cancel() { cancelled = true } }
        final class Scheduler: LeaseScheduler {
            var timer = Timer(); var interval: UInt32 = 0
            func schedule(everyMs interval: UInt32, _ handler: @escaping @Sendable () -> Void) -> any LeaseTimer { self.interval = interval; return timer }
        }
        let plugIn = FakePlugIn()
        let ring = MemoryRing(channels: 2, rate: 48_000)
        let source = VirtualDeviceCaptureSource(mapper: FakeMapper(ring: ring), access: plugIn)
        let bridge = N60RealtimeAudioBridgeCreate(48_000)!
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        let scheduler = Scheduler()
        source.startSteering(scheduler: scheduler)
        XCTAssertEqual(scheduler.interval, 0, "nothing to steer before open")
        try source.open(configuration(), bridge: bridge)
        source.startSteering(scheduler: scheduler)
        XCTAssertEqual(scheduler.interval, VirtualDeviceProtocol.leaseRenewMs)
        XCTAssertNil(source.steerOnce(dt: 0.25), "no running reads yet, so the clock is left alone")
        source.close()
        XCTAssertTrue(scheduler.timer.cancelled)
        XCTAssertEqual(plugIn.scalars().last, 1.0)
        source.close()  // safe twice
        XCTAssertFalse(source.isOpen)
    }
}
