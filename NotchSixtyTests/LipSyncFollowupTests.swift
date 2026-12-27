import CoreAudio
import XCTest
@testable import NotchSixty

/// E31 S7 part 2: the lip-sync follow-ups.
///   - G21: a rate-converting bridge (clock core or legacy SRC) runs its capture and output callbacks at two periods that
///     are not phase-locked, so a sample's mean delay after capture is the target plus half the shorter period; the
///     same-rate queue keeps the whole block. The core harness `n60core_lipsync_input_delay` measures both converters
///     against an impulse over phases and positions; these tests pin the rule the total applies at the eight rates.
///   - G22: the anchored satellite path's latency includes the satellite's own lead (its I/O buffer and safety offset).
///   - G23: one rack rule for the page and the lip-sync total (`SignalPathModel.effectiveSpec`).
///   - G13, G25: the Core Audio reads behind the page, the Dashboard and the driver source run off the main actor.
@MainActor
final class LipSyncFollowupTests: XCTestCase {
    private typealias F = SignalPathFixtures

    // MARK: G21

    /// A rate-converting bridge's input side equals the aggregate's latency plus the target plus half the shorter of the
    /// capture and output periods (what the core harness measures from the capture instant, on average), at the eight
    /// tap rates against a lower and a higher output rate.
    func testRateConvertingInputSideCountsTheMeanWaitNotTheWholeBlock() throws {
        let buffer: UInt32 = 512
        for rate in F.rates {
            for out in [rate == 48_000 ? 44_100.0 : 48_000.0, rate * 2] {
                var capacity: UInt32 = 0
                var target: UInt32 = 0
                XCTAssertNotEqual(n60_clock_ring_sizing(rate, out, buffer, buffer, 0, 0, &capacity, &target), 0)
                let captureSeconds = Double(buffer) / rate  // the aggregate's input buffer: one capture period
                let outputSeconds = Double(buffer) / out
                let reading = AudioDeviceLatencyReader.Reading(latencySeconds: 0.0007, bufferSeconds: captureSeconds)
                let clock = try XCTUnwrap(SignalPathInputBuffering.make(
                    TransportCaptureBuffering(aggregateDeviceID: 9, ringPrimeFrames: nil, bridgeTargetFrames: target,
                                              inputRate: rate, rateConverting: true),
                    aggregateReading: reading, outputBufferSeconds: outputSeconds))
                let meanWait = min(captureSeconds, outputSeconds) / 2
                XCTAssertEqual(clock.seconds, 0.0007 + Double(target) / rate + meanWait, accuracy: 1e-12, "\(rate) to \(out)")
                XCTAssertEqual(clock.captureSeconds, 0.0007 + captureSeconds, accuracy: 1e-12)

                // Without an output reading: half the capture block.
                let unknown = try XCTUnwrap(SignalPathInputBuffering.make(
                    TransportCaptureBuffering(aggregateDeviceID: 9, ringPrimeFrames: nil, bridgeTargetFrames: target,
                                              inputRate: rate, rateConverting: true),
                    aggregateReading: reading))
                XCTAssertEqual(unknown.seconds, 0.0007 + Double(target) / rate + captureSeconds / 2, accuracy: 1e-12)

                // Same-rate queue: the whole capture block, then the target.
                let sameRate = try XCTUnwrap(SignalPathInputBuffering.make(
                    TransportCaptureBuffering(aggregateDeviceID: 9, ringPrimeFrames: nil, bridgeTargetFrames: target,
                                              inputRate: rate),
                    aggregateReading: reading, outputBufferSeconds: outputSeconds))
                XCTAssertEqual(sameRate.seconds, 0.0007 + captureSeconds + Double(target) / rate, accuracy: 1e-12)
            }
        }
    }

    func testHeldBlockNeverMakesTheQueueNegativeAndTheDriverPathIsUnchanged() throws {
        let tiny = try XCTUnwrap(SignalPathInputBuffering.make(
            TransportCaptureBuffering(aggregateDeviceID: 9, ringPrimeFrames: nil, bridgeTargetFrames: 10, inputRate: 48_000,
                                      rateConverting: true),
            aggregateReading: .init(latencySeconds: 0, bufferSeconds: 0.01), outputBufferSeconds: 0.001))
        XCTAssertEqual(tiny.queueSeconds, 0)
        let driver = try XCTUnwrap(SignalPathInputBuffering.make(
            TransportCaptureBuffering(aggregateDeviceID: nil, ringPrimeFrames: 1_024, bridgeTargetFrames: 512, inputRate: 48_000,
                                      rateConverting: true),
            aggregateReading: nil))
        XCTAssertEqual(driver.seconds, 1_536 / 48_000, accuracy: 1e-12, "the driver ring prime is not a capture block")
    }

    // MARK: G22

    /// A satellite with a longer lead (larger buffer and safety offset) reports a path latency longer by that lead, so the
    /// E37 map entry, and with it "to the speaker", already counts the satellite's own I/O buffer.
    func testSatellitePathLatencyIncludesItsOwnLead() throws {
        func added(leadSeconds: Double) throws -> Double {
            let bridge = UnsafeMutablePointer<N60LiveNChannelBridge>.allocate(capacity: 1)
            defer { bridge.deallocate() }
            let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4_096))
            defer { N60SatelliteTeeDestroy(tee) }
            let driver = LeadDriver()
            driver.devices = [Self.device(id: 10, uid: "main", channels: 4, rate: 48_000),
                              Self.device(id: 11, uid: "sub", channels: 2, rate: 44_100)]
            driver.timings = [10: SatelliteOutputTiming(latencySeconds: 0.001, leadSeconds: 0.006),
                              11: SatelliteOutputTiming(latencySeconds: 0.002, leadSeconds: leadSeconds)]
            let controller = try XCTUnwrap(SatelliteOutputController(
                tee: tee, satellites: [SatelliteChannelLayout(uid: "sub", firstChannel: 4, channelCount: 2)],
                masterRate: 48_000, masterBufferFrames: 256, driver: driver, events: nil, masterUID: "main"))
            controller.start()
            defer { controller.stop() }
            return try XCTUnwrap(controller.latencySnapshot().satellites.first?.addedLatencySeconds)
        }
        let short = try added(leadSeconds: 0.004), long = try added(leadSeconds: 0.016)
        // The lead is rounded up to whole master frames; one frame of tolerance at 48 kHz.
        XCTAssertEqual(long - short, 0.012, accuracy: 1.0 / 48_000)
        XCTAssertGreaterThan(short, 0.004, "the 4 ms lead (buffer plus safety offset) is inside the path latency")
    }

    // MARK: G23

    /// A two-channel rack staged before the spec carries it: on 5.1 with a 480-sample sub delay, a 200-frame rack sits on
    /// lanes 0 and 1 and does not raise the lane maximum; a 600-frame rack raises it by 120. The total and the page agree.
    func testRackRuleIsTheSameForTheTotalAndThePage() throws {
        for rate in F.rates {
            let spec = F.fivePointOne(rate)
            let host = try UnifiedGraphLatency.describe(spec).maxFrames
            XCTAssertEqual(host, 480)
            for (rack, expected) in [(SignalPathRack(latencyFrames: 200, channelCount: 2), 480),
                                     (SignalPathRack(latencyFrames: 600, channelCount: 2), 600),
                                     (SignalPathRack(latencyFrames: 200, channelCount: 6), 680)] {
                let total = SignalPathModel.graphLatencyFrames(published: spec, hostLatencyFrames: host, rack: rack)
                XCTAssertEqual(total, expected, "rack \(rack) at \(rate)")
                let page = try SignalPathModel.build(spec: spec, lane: 0, outputFormat: F.int24, rack: rack)
                XCTAssertEqual(page.graphLatencyFrames, total, "page and total at \(rate)")
            }
            // A rack already in the spec, or none: the running host's figure as it is.
            let staged = spec.insertingExternalRackStage(latencyFrames: 600, laneCount: 2)
            XCTAssertEqual(SignalPathModel.graphLatencyFrames(
                published: staged, hostLatencyFrames: 600, rack: SignalPathRack(latencyFrames: 600, channelCount: 2)), 600)
            XCTAssertEqual(SignalPathModel.graphLatencyFrames(published: spec, hostLatencyFrames: host, rack: nil), host)
            XCTAssertEqual(SignalPathModel.effectiveSpec(published: staged, rack: SignalPathRack(latencyFrames: 9, channelCount: 2)),
                           staged)
        }
    }

    // MARK: G13, G25

    /// The reads behind the total run on a detached task and give the same readings as on the main actor.
    func testLipSyncReadsRunOffTheMainActor() async throws {
        let gather = LipSyncTotalsGather(
            spec: F.stereo(96_000), hostLatencyFrames: 63, rack: SignalPathRack(latencyFrames: 37, channelCount: 2),
            lipSync: LipSyncGather(
                sampleRate: 96_000, outputDeviceID: nil, satelliteSeconds: ["a": 0.002, "b": 0.005], routed: true,
                capture: TransportCaptureBuffering(aggregateDeviceID: nil, ringPrimeFrames: 1_024, bridgeTargetFrames: 512,
                                                   inputRate: 96_000)))
        let (offMain, onMainThread) = await Task.detached(priority: .utility) { (gather.totals(), pthread_main_np() != 0) }.value
        XCTAssertFalse(onMainThread)
        XCTAssertEqual(offMain, gather.totals())
        XCTAssertEqual(offMain.graphFrames, 63 + 37)
        XCTAssertEqual(offMain.deviceSeconds, 0.002, "the earliest device of the map")
        XCTAssertEqual(try XCTUnwrap(offMain.input).seconds, 1_536 / 96_000, accuracy: 1e-12)
    }

    /// The driver source answers the poll from the off-main reading: one synchronous read on engage, none on later polls
    /// while the reading is fresh, and a synchronous read again once it is stale.
    func testDriverSourcePollsFromTheOffMainReading() async throws {
        let clock = MainActorBox<TimeInterval>(100)
        let syncValue = MainActorBox(SignalPathTotals(sampleRate: 48_000, graphFrames: 100, bufferSeconds: nil, deviceSeconds: nil))
        let offValue = MainActorBox(SignalPathTotals(sampleRate: 48_000, graphFrames: 300, bufferSeconds: nil, deviceSeconds: nil))
        var offCalls = 0
        let cache = LipSyncLatencyCache(
            totals: { syncValue.value }, offMain: { offCalls += 1; return offValue.value }, maxAge: 5, now: { clock.value })
        XCTAssertEqual(cache.value()?.addedDelayFrames, 100, "engage reads at once")
        XCTAssertEqual(cache.synchronousReads, 1)
        clock.value += 2
        XCTAssertEqual(cache.value()?.addedDelayFrames, 100, "the poll answers from the last reading")
        await cache.refreshing?.value
        XCTAssertEqual(offCalls, 1)
        clock.value += 2
        XCTAssertEqual(cache.value()?.addedDelayFrames, 300, "and follows the off-main reading one poll later")
        await cache.refreshing?.value
        XCTAssertEqual(cache.synchronousReads, 1, "no property reads on the main actor while polling")
        offValue.value = SignalPathTotals(sampleRate: 48_000, graphFrames: 400, bufferSeconds: nil, deviceSeconds: nil)
        syncValue.value = SignalPathTotals(sampleRate: 48_000, graphFrames: 500, bufferSeconds: nil, deviceSeconds: nil)
        clock.value += 60
        XCTAssertEqual(cache.value()?.addedDelayFrames, 500, "a stale reading is replaced at once")
        XCTAssertEqual(cache.synchronousReads, 2)
    }

    /// A refresh that started before a newer synchronous read never overwrites it when it finishes late.
    func testLateRefreshNeverOverwritesANewerReading() async throws {
        let clock = MainActorBox<TimeInterval>(100)
        let syncValue = MainActorBox(SignalPathTotals(sampleRate: 48_000, graphFrames: 100, bufferSeconds: nil, deviceSeconds: nil))
        let (gate, open) = AsyncStream<Void>.makeStream()
        let cache = LipSyncLatencyCache(
            totals: { syncValue.value },
            offMain: {
                for await _ in gate { break }
                return SignalPathTotals(sampleRate: 48_000, graphFrames: 200, bufferSeconds: nil, deviceSeconds: nil)
            },
            maxAge: 5, now: { clock.value })
        XCTAssertEqual(cache.value()?.addedDelayFrames, 100)
        clock.value += 2
        _ = cache.value()  // starts the slow refresh (its read starts at 102)
        clock.value += 60
        syncValue.value = SignalPathTotals(sampleRate: 48_000, graphFrames: 700, bufferSeconds: nil, deviceSeconds: nil)
        XCTAssertEqual(cache.value()?.addedDelayFrames, 700, "stale: a synchronous read at 162")
        open.yield()
        await cache.refreshing?.value
        clock.value += 1
        XCTAssertEqual(cache.value()?.addedDelayFrames, 700, "the late refresh from 102 was dropped")
    }

    func testDriverSourceWithTheFlagOffWritesNothing() {
        let source = LipSyncLatencySource.make(
            enabled: { false }, totals: { SignalPathTotals(sampleRate: 48_000, graphFrames: 1, bufferSeconds: nil, deviceSeconds: nil) },
            offMain: { nil })
        XCTAssertNil(source())
    }

    private static func device(id: AudioDeviceID, uid: String, channels: UInt32, rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: uid, nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: channels)
    }
}

/// A satellite device driver with fixed output timings and no HAL (G22).
private final class LeadDriver: SatelliteDeviceDriving {
    var devices: [AudioOutputDevice] = []
    var timings: [AudioDeviceID: SatelliteOutputTiming] = [:]
    private var nextProc = 1
    func outputDevices() -> [AudioOutputDevice] { devices }
    func bufferFrames(of deviceID: AudioDeviceID) -> UInt32? { 256 }
    func createIOProc(deviceID: AudioDeviceID, proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer)
        -> (status: OSStatus, procID: AudioDeviceIOProcID?) {
        defer { nextProc += 1 }
        return (noErr, unsafeBitCast(nextProc, to: AudioDeviceIOProcID.self))
    }
    func start(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) -> OSStatus { noErr }
    func stop(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) {}
    func destroy(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) {}
    func outputTiming(of deviceID: AudioDeviceID) -> SatelliteOutputTiming? { timings[deviceID] }
}
