import CoreAudio
import XCTest
@testable import NotchSixty

// E36 S3b: the sessions' driver path. The session constructors need a real output device, so what runs here is everything
// they call: the attachment (ring, pump, steering, IOProc hand-over) at the eight standard rates for each layout, and the
// engine switch through the coordinator. The session constructors on hardware are bench B3 and B8 (G19).
@MainActor
final class DriverSessionWiringTests: XCTestCase {
    typealias Plug = VirtualDeviceCaptureTests.FakePlugIn
    typealias DriverPlug = VirtualDeviceDriverTests.FakePlugIn
    static let rates = VirtualDeviceCaptureTests.rates
    static let group = "ABCDE12345.group.n60vd"

    private var retainedSwitchers: [DriverEngineSwitcher] = []

    // MARK: Fakes

    final class QuietScheduler: LeaseScheduler {
        final class Timer: LeaseTimer { var cancelled = false; func cancel() { cancelled = true } }
        var timer = Timer()
        var intervals: [UInt32] = []
        func schedule(everyMs interval: UInt32, _ handler: @escaping @Sendable () -> Void) -> any LeaseTimer {
            intervals.append(interval)
            return timer
        }
    }

    final class FakeEngine: InputSwitchEngine {
        var running = true
        var failed = false
        var refusalLeavesIdle = false
        var startError: Error?
        var opener: (() throws -> Void)?
        var log: [String] = []
        let selection: DriverCaptureSelection
        init(selection: DriverCaptureSelection) { self.selection = selection }
        var isRunningForInputSwitch: Bool { running }
        var isFailedForInputSwitch: Bool { failed }
        func stopForInputSwitch() { log.append("stop"); running = false; failed = false }
        /// The user's Stop (any path that ends in `AudioIOEngine.stop`).
        var notes: [String] = []
        func noteInputSwitch(_ message: String) { notes.append(message) }
        func userStop() { log.append("userStop"); running = false; failed = false; userStopsForInputSwitch += 1 }
        var userStopsForInputSwitch = 0
        var silencesWhileOffForInputSwitch = false
        var restartsSilent = false
        func restartSilentForInputSwitch() { restartsSilent = true }
        func startForInputSwitch() throws {
            if failed { stopForInputSwitch() }
            log.append("start:\(selection.current == nil ? "tap" : "driver")\(restartsSilent ? ":silent" : "")")
            do { try opener?() } catch { failed = !refusalLeavesIdle; throw error }
            if let startError { failed = true; throw startError }
            running = true
        }
    }

    /// Records what the "session" IOProcs are handed. Plain statics: the callbacks are C function pointers.
    enum Recorder {
        nonisolated(unsafe) static var channels: UInt32 = 0
        nonisolated(unsafe) static var captured: [Float] = []
        nonisolated(unsafe) static var outputCalls = 0
        static func reset() { channels = 0; captured = []; outputCalls = 0 }
    }

    private static let captureProc: AudioDeviceIOProc = { _, _, input, _, _, _, _ in
        let buffer = input.pointee.mBuffers
        Recorder.channels = buffer.mNumberChannels
        let count = Int(buffer.mDataByteSize) / 4
        let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
        Recorder.captured.append(contentsOf: UnsafeBufferPointer(start: samples, count: count))
        return noErr
    }
    private static let outputProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in
        Recorder.outputCalls += 1
        return noErr
    }

    private func request(_ plug: Plug, ring: VirtualDeviceCaptureTests.MemoryRing?, scheduler: QuietScheduler = QuietScheduler())
        -> DriverCaptureSelection.Request {
        DriverCaptureSelection.Request(
            plugIn: 77, appGroupID: Self.group, access: plug, mapper: VirtualDeviceCaptureTests.FakeMapper(ring: ring),
            scheduler: scheduler, dacRates: { _, _ in Self.rates })
    }

    // MARK: Attachment at the standard rates

    func testRingFeedsTheSessionProcsWithTheLayoutChannelsAtEveryRate() throws {
        for rate in Self.rates {
            for layout in VirtualDeviceLayout.allCases {
                Recorder.reset()
                let channels = layout.channelCount
                let ring = VirtualDeviceCaptureTests.MemoryRing(channels: UInt32(channels), rate: rate)

                let plug = Plug()
                let scheduler = QuietScheduler()
                var token = 0
                let attachment = try DriverCaptureAttachment.open(
                    request(plug, ring: ring, scheduler: scheduler), outputUID: "dac", outputDeviceID: 5, dacRate: rate,
                    maxCallbackFrames: 512, channelCount: channels, clientData: &token, captureProc: Self.captureProc,
                    outputProc: Self.outputProc)
                // The reader attaches at the live edge, so the driver's frames arrive after the app has attached, in blocks of
                // the client's size (the reader sizes its cushion from it, E36 S9).
                var block = [Float](repeating: 0, count: 512 * channels)
                for frame in 0..<512 { for channel in 0..<channels { block[frame * channels + channel] = Float(channel + 1) / 16 } }
                for _ in 0..<8 { _ = block.withUnsafeBufferPointer { n60_vd_ring_write(ring.storage, $0.baseAddress, 512, 1) } }
                XCTAssertEqual(scheduler.intervals, [VirtualDeviceProtocol.leaseRenewMs], "steering runs on the control timer")
                XCTAssertEqual(plug.writes.filter { $0.selector == N60_VD_PROP_LAYOUT }.count, 1)

                var list = AudioBufferList()
                var out = [Float](repeating: 0, count: 512 * channels)
                var time = AudioTimeStamp()
                out.withUnsafeMutableBytes { raw in
                    list.mNumberBuffers = 1
                    list.mBuffers.mNumberChannels = UInt32(channels)
                    list.mBuffers.mDataByteSize = UInt32(raw.count)
                    list.mBuffers.mData = raw.baseAddress
                    var inList = list
                    for _ in 0..<4 {
                        XCTAssertEqual(N60VirtualRingOutputIOProc(5, &time, &inList, &time, &list, &time, attachment.outputClientData), noErr)
                    }
                }
                XCTAssertEqual(Recorder.channels, UInt32(channels), "\(layout) at \(rate)")
                XCTAssertEqual(Recorder.outputCalls, 4)
                XCTAssertEqual(Recorder.captured.count, 4 * 512 * channels)
                // Once primed the last block carries the ring's per-channel values, in channel order.
                let tail = Array(Recorder.captured.suffix(channels))
                XCTAssertEqual(tail, (0..<channels).map { Float($0 + 1) / 16 }, "\(layout) at \(rate)")
                attachment.close()
                XCTAssertTrue(scheduler.timer.cancelled)
            }
        }
    }

    func testRefusalsAndMissingDriverThrow() {
        var token = 0
        let plug = Plug()
        XCTAssertThrowsError(try DriverCaptureAttachment.open(
            request(plug, ring: nil), outputUID: "dac", outputDeviceID: 5, dacRate: 48_000, maxCallbackFrames: 512,
            channelCount: 2, clientData: &token, captureProc: Self.captureProc, outputProc: Self.outputProc),
            "no driver publishing a ring: no silent fallback") {
            guard case DriverCaptureError.open = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try DriverCaptureAttachment.open(
            request(plug, ring: nil), outputUID: "dac", outputDeviceID: 5, dacRate: 48_000, maxCallbackFrames: 512,
            channelCount: 3, clientData: &token, captureProc: Self.captureProc, outputProc: Self.outputProc)) {
            XCTAssertEqual($0 as? DriverCaptureError, .unsupportedChannelCount(3))
        }
        XCTAssertThrowsError(try DriverCaptureAttachment.open(
            request(plug, ring: VirtualDeviceCaptureTests.MemoryRing(channels: 2, rate: 48_000)), outputUID: N60_VD_DEVICE_UID,
            outputDeviceID: 5, dacRate: 48_000, maxCallbackFrames: 512, channelCount: 2, clientData: &token,
            captureProc: Self.captureProc, outputProc: Self.outputProc), "the virtual device is never the output")
    }

    func testLayoutLabelsResolveToDistinctProgramRoles() {
        for layout in VirtualDeviceLayout.allCases {
            XCTAssertEqual(layout.channelLabels.count, layout.channelCount)
            let roles = layout.channelDescriptions.map { OutputProgramRole(realtime: N60ProgramChannelRoleFromAudioChannelLabel($0.mChannelLabel)) }
            XCTAssertFalse(roles.contains { $0 == nil }, "\(layout)")
            XCTAssertEqual(Set(roles.compactMap { $0 }.map(\.hashValue)).count, layout.channelCount, "\(layout) roles are distinct")
            let format = layout.streamFormat(sampleRate: 96_000)
            XCTAssertTrue(format.isSupportedFloat32TransportFormat)
            XCTAssertEqual(format.channelCount, UInt32(layout.channelCount))
            XCTAssertEqual(format.isSupportedStereoTransportFormat, layout == .stereo)
        }
    }

    func testAppGroupComesFromTheEntitlementAndFitsTheShmName() {
        XCTAssertEqual(DriverCaptureAttachment.appGroupID(entitlementGroups: ["ABCDE12345.group.other", Self.group]), Self.group)
        XCTAssertNil(DriverCaptureAttachment.appGroupID(entitlementGroups: ["ABCDE12345.group.other"]))
        XCTAssertNil(DriverCaptureAttachment.appGroupID(entitlementGroups: nil))
    }

    // MARK: The switch, through the coordinator and the engine

    private func makeSwitch(plug: DriverPlug = DriverPlug())
        -> (DriverInputCoordinator, FakeEngine, DriverCaptureSelection, DriverPlug, DriverEngineSwitcher) {
        let selection = DriverCaptureSelection()
        let fake = FakeEngine(selection: selection)
        let switcher = DriverEngineSwitcher(selection: selection, request: { [plug] in
            DriverCaptureSelection.Request(plugIn: 77, appGroupID: Self.group, access: plug)
        })
        switcher.attach(fake)
        retainedSwitchers.append(switcher)  // the hooks hold it weakly
        let lease = DriverLeaseWriter(access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
        let driver = DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease)
        let output = DriverInputCoordinatorTests.FakeOutput()
        let coordinator = DriverInputCoordinator(
            driver: driver, output: output, store: DriverInputCoordinatorTests.FakeStore(), hooks: switcher.hooks)
        return (coordinator, fake, selection, plug, switcher)
    }

    func testSwitchStopsFadesBuildsTheNextSessionOnTheNewSourceAndBack() {
        let (coordinator, engine, selection, _, _) = makeSwitch()
        XCTAssertNil(selection.current, "the tap is the default")
        coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(engine.log, ["stop", "start:driver"], "fade-out stop, then the new session reads the ring source")
        XCTAssertEqual(selection.current?.plugIn, 77)
        XCTAssertEqual(selection.current?.appGroupID, Self.group)
        XCTAssertEqual(coordinator.lifecycle.state, .running)
        coordinator.switchTo(.processTap)
        XCTAssertEqual(engine.log, ["stop", "start:driver", "stop", "start:tap"])
        XCTAssertNil(selection.current)
        XCTAssertEqual(coordinator.path, .processTap)
    }

    /// Output moved away: back to the tap through the real switcher; a processing-off session stays off.
    func testMovingTheOutputAwayNeverStartsAStoppedEngine() {
        for stopped in [false, true] {
            let selection = DriverCaptureSelection(), plug = DriverPlug()
            let engine = FakeEngine(selection: selection)
            let switcher = DriverEngineSwitcher(selection: selection, request: { [plug] in
                DriverCaptureSelection.Request(plugIn: 77, appGroupID: Self.group, access: plug)
            })
            switcher.attach(engine)
            let lease = DriverLeaseWriter(access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
            let output = DriverInputCoordinatorTests.FakeOutput()
            let coordinator = DriverInputCoordinator(
                driver: DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease),
                output: output, store: DriverInputCoordinatorTests.FakeStore(), hooks: switcher.hooks)
            coordinator.switchTo(.virtualDriver)
            if stopped { engine.userStop() }
            engine.log.removeAll()
            output.current = "other.uid"
            coordinator.defaultOutputChanged()
            XCTAssertEqual(engine.log, stopped ? [] : ["stop", "start:tap"])
            XCTAssertEqual(engine.notes, [DriverInputCoordinator.outputChangedMessage])
            XCTAssertNil(selection.current)
            XCTAssertEqual(output.current, "other.uid")
            withExtendedLifetime(switcher) {}
        }
    }

    /// The ring start was refused with the engine still idle: the driver turns off and the tap session still starts.
    func testARefusedIdleRingStartReturnsToTheTapSession() {
        let (coordinator, engine, _, _, _) = makeSwitch()
        struct Refused: Error {}
        var refusals = 1
        engine.opener = { if refusals > 0 { refusals -= 1; throw Refused() } }
        engine.refusalLeavesIdle = true
        coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(coordinator.path, .processTap)
        XCTAssertEqual(engine.log, ["stop", "start:driver", "start:tap"])
        XCTAssertTrue(engine.running)
    }

    func testStoppedEngineIsNotStartedBySwitching() {
        let (coordinator, engine, selection, _, _) = makeSwitch()
        engine.running = false
        coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(engine.log, [])
        XCTAssertNotNil(selection.current, "the next Start builds the ring session")
    }

    func testEngineThatCannotStartOnTheRingTurnsTheDriverOff() {
        let (coordinator, engine, selection, _, _) = makeSwitch()
        var refusals = 1
        engine.opener = { if refusals > 0 { refusals -= 1; throw DriverCaptureError.open("ring unavailable") } }
        coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(coordinator.path, .processTap)
        XCTAssertEqual(coordinator.lifecycle.state, .running)
        XCTAssertNil(selection.current)
        XCTAssertTrue(engine.running)
        XCTAssertEqual(engine.log.suffix(1), ["start:tap"])
        XCTAssertTrue(coordinator.statusMessage?.contains("ring unavailable") == true)
        XCTAssertEqual(engine.notes.count, 1)
    }

    func testMissingDriverNeverTouchesTheEngineSource() {
        let plug = DriverPlug()
        plug.installed = false
        let (coordinator, engine, selection, _, _) = makeSwitch(plug: plug)
        coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(coordinator.lifecycle.state, .waitingForInputDevice)
        XCTAssertNil(selection.current)
        XCTAssertEqual(engine.log, [], "the running tap session is left alone")
        XCTAssertTrue(engine.running)
    }

    // MARK: S7 gaps G21 and G22

    /// G21: the ring cannot be opened (the real attachment throws on a driver with no ring): the driver turns off. A tap
    /// session that then cannot start is retried, and a user Stop during that wait ends the retry.
    func testRingOpenFailureReturnsToTheTapAndAUserStopEndsItsRetry() {
        let (coordinator, engine, selection, _, _) = makeSwitch()
        // The session's own open: a driver with no ring published makes the real attachment throw.
        engine.opener = { [weak self] in
            guard let self else { return }
            var token = 0
            _ = try DriverCaptureAttachment.open(
                self.request(Plug(), ring: nil), outputUID: "dac", outputDeviceID: 5, dacRate: 48_000, maxCallbackFrames: 512,
                channelCount: 2, clientData: &token, captureProc: Self.captureProc, outputProc: Self.outputProc)
        }
        coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(coordinator.path, .processTap)
        XCTAssertNil(selection.current)
        XCTAssertEqual(coordinator.lifecycle.state, .waitingForInputDevice, "the fake's tap start fails too")
        XCTAssertTrue(engine.failed)
        let starts = engine.log.filter { $0.hasPrefix("start") }.count

        engine.userStop()
        engine.opener = nil
        coordinator.reconcile()
        XCTAssertFalse(engine.running, "the user's Stop stands: the retry does not start the engine")
        XCTAssertEqual(engine.log.filter { $0.hasPrefix("start") }.count, starts)
        XCTAssertEqual(coordinator.lifecycle.state, .running)
        XCTAssertEqual(coordinator.path, .processTap)
    }

    func testUserStartDuringTheTapRetryIsNotStartedTwice() {
        let (coordinator, engine, _, _, _) = makeSwitch()
        coordinator.switchTo(.virtualDriver)
        engine.startError = DriverCaptureError.open("no tap")
        coordinator.switchTo(.processTap)
        engine.startError = nil
        engine.userStop()
        engine.running = true  // the user pressed Start and it worked
        let before = engine.log
        coordinator.reconcile()
        XCTAssertEqual(engine.log, before)
        XCTAssertTrue(engine.running)
    }

    /// G48: a Stop on the idle engine cancels the owed tap restart, however it was refused. With processing-off silence
    /// the restart becomes the silent session, and the output stays on the virtual device until that runs.
    func testAUserStopWhileATapRestartIsOwedNeverTurnsProcessingOn() {
        struct Refused: Error {}
        for silences in [false, true] {
            for leavesIdle in [false, true] {
                let (coordinator, engine, _, _, _) = makeSwitch()
                coordinator.switchTo(.virtualDriver)
                engine.silencesWhileOffForInputSwitch = silences
                engine.refusalLeavesIdle = leavesIdle
                var refuses = true
                engine.opener = { if refuses { throw Refused() } }
                coordinator.switchTo(.processTap)
                XCTAssertEqual(coordinator.lifecycle.state, .waitingForInputDevice)
                engine.userStop()
                engine.log.removeAll()
                if silences {
                    coordinator.reconcile()
                    XCTAssertEqual(engine.log.last, "start:tap:silent")
                    XCTAssertEqual(coordinator.lifecycle.state, .waitingForInputDevice, "still owed, the output not released")
                }
                refuses = false
                engine.log.removeAll()
                coordinator.reconcile()
                XCTAssertEqual(engine.log.filter { $0.hasPrefix("start") }, silences ? ["start:tap:silent"] : [],
                               "silences \(silences), idle \(leavesIdle)")
                XCTAssertEqual(engine.running, silences)
                XCTAssertEqual(coordinator.lifecycle.state, .running)
                engine.log.removeAll()
                coordinator.reconcile()
                XCTAssertTrue(engine.log.isEmpty)
            }
        }
    }

    /// G22: the three layouts with no protocol code are refused with their own name, in the stereo and binaural paths.
    func testLayoutsWithNoProtocolCodeAreRefusedByName() {
        for layout in [OutputProgramLayout.threeOne, .fiveOneTwo, .nineOneSix] {
            XCTAssertNil(layout.driverLayout)
            let error = DriverCaptureError.unsupportedLayout(layout.displayName)
            XCTAssertTrue(error.localizedDescription.contains(layout.displayName))
            XCTAssertTrue(error.localizedDescription.contains("default capture path"))
            XCTAssertTrue(AudioInputPathPresentation.supportedLayoutsNote.contains(layout.displayName))
        }
        for layout in [OutputProgramLayout.stereo, .fiveOne, .sevenOne, .fiveOneFour, .sevenOneFour] {
            XCTAssertNotNil(layout.driverLayout)
        }
    }

    /// S7 end to end through production wiring with fakes: the Settings model's switch drives the coordinator, which stops
    /// and restarts the engine on the ring source, takes the output over, and a vanished driver returns to the tap.
    func testSettingsSwitchReachesTheEngineAndBack() {
        let (coordinator, engine, selection, plug, _) = makeSwitch()
        let model = AudioInputPathModel(
            probe: { coordinator.status }, downloadURL: nil, openURL: { _ in }, coordinator: coordinator)
        XCTAssertEqual(model.selectedPath, .processTap)
        XCTAssertTrue(model.status.isUsable)
        model.select(.virtualDriver)
        XCTAssertEqual(model.selectedPath, .virtualDriver)
        XCTAssertEqual(engine.log, ["stop", "start:driver"])
        XCTAssertEqual(selection.current?.plugIn, 77)
        XCTAssertNil(model.waitingMessage)
        model.select(.processTap)
        XCTAssertEqual(model.selectedPath, .processTap)
        XCTAssertNil(selection.current)
        XCTAssertEqual(engine.log.suffix(1), ["start:tap"])

        model.select(.virtualDriver)
        plug.installed = false
        model.refresh()
        XCTAssertEqual(model.selectedPath, .processTap, "a vanished driver turns the switch off")
        XCTAssertEqual(model.waitingMessage, DriverInputCoordinator.outputChangedMessage)
        XCTAssertNil(selection.current)
        XCTAssertEqual(engine.log.suffix(1), ["start:tap"])
    }

    /// X2-G3: the numeric Core Audio labels the driver publishes per ring index (`channelLabel` in the driver repository's
    /// `channel_order.hpp`, copied here as data) equal the labels the app reads each layout's channels by.
    func testAppLabelsMatchTheDriversChannelOrderTable() {
        let l = (left: 1, right: 2, centre: 3, lfe: 4, ls: 5, rs: 6, ltf: 13, rtf: 15, lrs: 33, rrs: 34, ltr: 52, rtr: 54)
        let bed = [l.left, l.right, l.centre, l.lfe, l.ls, l.rs]
        let tops = [l.ltf, l.rtf, l.ltr, l.rtr]
        let table: [VirtualDeviceLayout: [Int]] = [
            .stereo: [l.left, l.right],
            .surround51: bed,
            .surround71: bed + [l.lrs, l.rrs],
            .surround514: bed + tops,
            .surround714: bed + [l.lrs, l.rrs] + tops,
        ]
        XCTAssertEqual(Set(table.keys), Set(VirtualDeviceLayout.allCases), "every layout the app has is in the driver table")
        for (layout, expected) in table {
            XCTAssertEqual(layout.channelLabels.map { Int($0) }, expected, "\(layout)")
            XCTAssertEqual(layout.channelCount, expected.count)
        }
    }
}
