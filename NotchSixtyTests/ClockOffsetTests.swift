import CoreAudio
import XCTest
@testable import NotchSixty

/// E37 S4a: device offset measurement and compensation. The compiler's device-latency alignment, the stored offset table
/// (and its place in the output device profile), the compensation map, the Q13 cable rule, the measurer's flow against a
/// fake probe and loopback, and the satellite controller's probe and latency snapshot against a fake Core Audio driver.
@MainActor
final class ClockOffsetTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    // MARK: Compiler alignment (G10)

    private func base(rate: Double) -> UnifiedGraphConfiguration {
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane](repeating: UnifiedGraphLane(), count: 2))
        c.outputProtection = nil
        return c
    }

    /// Left and right two-way speakers: woofers on the master ("main"), tweeters on the satellite ("sat").
    private func splitRouting() -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 0),
                                                             PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: 0)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 1),
                                                              PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: 1)])],
            crossoverHz: [2_000])!
    }

    private func delays(_ config: UnifiedGraphConfiguration) -> [String: [Double]] {
        let endpoints = splitRouting().outputEndpoints
        var out: [String: [Double]] = [:]
        for (index, lane) in (config.routing?.outputs ?? []).enumerated() {
            out[endpoints[index].deviceUID, default: []].append(lane.delayFrames)
        }
        return out
    }

    func testEmptyDeviceMapIsBitIdentical() throws {
        for rate in Self.rates {
            let plain = try SpeakerRoutingCompiler.compile(splitRouting(), onto: base(rate: rate))
            let empty = try SpeakerRoutingCompiler.compile(splitRouting(), onto: base(rate: rate), deviceLatencySeconds: [:])
            XCTAssertEqual(plain, empty, "\(rate)")
            XCTAssertEqual(try plain.makeSpec(), try empty.makeSpec(), "\(rate)")
        }
    }

    func testLaterSatelliteDelaysTheMasterAndEarlierOneItself() throws {
        for rate in Self.rates {
            // The satellite is 1.25 ms later: every master output is delayed by that, the satellite's by nothing.
            let later = delays(try SpeakerRoutingCompiler.compile(
                splitRouting(), onto: base(rate: rate), deviceLatencySeconds: ["main": 0.002, "sat": 0.00325]))
            for d in later["main"] ?? [] { XCTAssertEqual(d, 0.00125 * rate, accuracy: 1e-6, "\(rate)") }
            for d in later["sat"] ?? [] { XCTAssertEqual(d, 0, accuracy: 1e-9, "\(rate)") }
            // An earlier satellite delays its own outputs.
            let earlier = delays(try SpeakerRoutingCompiler.compile(
                splitRouting(), onto: base(rate: rate), deviceLatencySeconds: ["main": 0.004, "sat": 0.001]))
            for d in earlier["sat"] ?? [] { XCTAssertEqual(d, 0.003 * rate, accuracy: 1e-6, "\(rate)") }
            for d in earlier["main"] ?? [] { XCTAssertEqual(d, 0, accuracy: 1e-9, "\(rate)") }
        }
    }

    func testFractionalDeviceDelayIsKept() throws {
        let config = try SpeakerRoutingCompiler.compile(
            splitRouting(), onto: base(rate: 48_000), deviceLatencySeconds: ["main": 0, "sat": 10.37 / 48_000])
        for d in delays(config)["main"] ?? [] { XCTAssertEqual(d, 10.37, accuracy: 1e-9) }
        XCTAssertNoThrow(try config.makeSpec())
    }

    func testWayDelaysAddOnTopOfTheDeviceAlignment() throws {
        var routing = splitRouting()
        routing.speakers[0].ways[0].delayMilliseconds = 1  // the left woofer (on "main")
        let config = try SpeakerRoutingCompiler.compile(
            routing, onto: base(rate: 96_000), deviceLatencySeconds: ["main": 0, "sat": 0.0005])
        let outputs = try XCTUnwrap(config.routing?.outputs)
        let endpoints = routing.outputEndpoints
        let delayed = routing.speakers[0].ways[0].endpoint
        for (index, endpoint) in endpoints.enumerated() {
            let want: Double = endpoint.deviceUID == "sat" ? 0 : (endpoint == delayed ? 96 + 48 : 48)  // 1 ms user + 0.5 ms
            XCTAssertEqual(outputs[index].delayFrames, want, accuracy: 1e-6, "\(endpoint)")
        }
    }

    func testOverTheGraphDelayLimitIsRefused() {
        XCTAssertThrowsError(try SpeakerRoutingCompiler.compile(
            splitRouting(), onto: base(rate: 384_000), deviceLatencySeconds: ["main": 0, "sat": 11.0])) {
            XCTAssertEqual($0 as? UnifiedGraphFallbackReason, .latencyAlignment)
        }
        XCTAssertThrowsError(try SpeakerRoutingCompiler.compile(
            splitRouting(), onto: base(rate: 48_000), deviceLatencySeconds: ["main": 0, "sat": .nan]))
    }

    // MARK: Storage

    private func record(_ master: String, _ mRate: Double, _ sat: String, _ sRate: Double, _ residual: Double) -> DeviceOffsetRecord {
        DeviceOffsetRecord(
            masterUID: master, masterRate: mRate, satelliteUID: sat, satelliteRate: sRate, residualSeconds: residual,
            spreadMasterFrames: 0.05, measuredAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testTableLookupReversedPairAndRates() {
        var table = DeviceOffsetTable()
        table.store(record("a", 48_000, "b", 96_000, 0.0012))
        XCTAssertEqual(table.residualSeconds(masterUID: "a", masterRate: 48_000, satelliteUID: "b", satelliteRate: 96_000), 0.0012)
        // The master override swaps the roles: the same two converters, measured from the other side.
        XCTAssertEqual(table.residualSeconds(masterUID: "b", masterRate: 96_000, satelliteUID: "a", satelliteRate: 48_000), -0.0012)
        XCTAssertNil(table.residualSeconds(masterUID: "a", masterRate: 44_100, satelliteUID: "b", satelliteRate: 96_000))
        XCTAssertNil(table.residualSeconds(masterUID: "a", masterRate: 48_000, satelliteUID: "b", satelliteRate: 48_000))
        XCTAssertNil(table.residualSeconds(masterUID: "a", masterRate: 48_000, satelliteUID: "c", satelliteRate: 96_000))
        // A new measurement of the reversed pair replaces the old one.
        table.store(record("b", 96_000, "a", 48_000, -0.0013))
        XCTAssertEqual(table.records.count, 1)
        XCTAssertEqual(table.residualSeconds(masterUID: "a", masterRate: 48_000, satelliteUID: "b", satelliteRate: 96_000), 0.0013)
    }

    func testCodableRoundTripAndNilProfileUnchanged() throws {
        var table = DeviceOffsetTable()
        table.store(record("a", 48_000, "b", 48_000, 0.0001))
        table.loopback = DeviceOffsetLoopbackSetup(
            inputDeviceUID: "interface", inputChannelA: 0, inputChannelB: 1,
            outputs: [.init(deviceUID: "a", channel: 6, isSpare: true), .init(deviceUID: "b", channel: 2, isSpare: false)])
        var profile = OutputDeviceProfileConfiguration(enabled: true, referenceDeviceUID: "a")
        let plainData = try JSONEncoder().encode(profile)
        XCTAssertFalse(String(decoding: plainData, as: UTF8.self).contains("deviceOffsets"), "nil leaves the stored profile as it was")
        XCTAssertNil(try JSONDecoder().decode(OutputDeviceProfileConfiguration.self, from: plainData).deviceOffsets)
        profile.deviceOffsets = table
        let decoded = try JSONDecoder().decode(OutputDeviceProfileConfiguration.self, from: try JSONEncoder().encode(profile))
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(decoded.deviceOffsets, table)
    }

    // MARK: Compensation map

    func testCompensationEntriesUseReportsAndTheStoredResidual() {
        let master = DeviceLatencyCompensation.Device(uid: "a", rate: 48_000, halLatencySeconds: 0.001, addedLatencySeconds: 0)
        let sat = DeviceLatencyCompensation.Device(uid: "b", rate: 96_000, halLatencySeconds: 0.002, addedLatencySeconds: 0.03)
        let estimated = DeviceLatencyCompensation.entries(master: master, satellites: [sat], table: nil)
        XCTAssertEqual(estimated["a"], DeviceLatencyCompensation.Entry(seconds: 0.001, measured: true))
        XCTAssertEqual(estimated["b"]?.seconds ?? 0, 0.032, accuracy: 1e-12)
        XCTAssertEqual(estimated["b"]?.measured, false)
        var table = DeviceOffsetTable()
        table.store(record("a", 48_000, "b", 96_000, 0.0004))
        let measured = DeviceLatencyCompensation.entries(master: master, satellites: [sat], table: table)
        XCTAssertEqual(measured["b"]?.seconds ?? 0, 0.0324, accuracy: 1e-12)
        XCTAssertEqual(measured["b"]?.measured, true)
    }

    func testRebuildOnlyWhenTheAlignmentMovesAQuarterFrame() {
        let rate = 192_000.0
        let old = ["a": 0.001, "b": 0.03]
        XCTAssertFalse(DeviceLatencyCompensation.moved(from: old, to: old, sampleRate: rate))
        XCTAssertFalse(DeviceLatencyCompensation.moved(from: old, to: ["a": 0.001, "b": 0.03 + 0.2 / rate], sampleRate: rate))
        XCTAssertTrue(DeviceLatencyCompensation.moved(from: old, to: ["a": 0.001, "b": 0.03 + 0.3 / rate], sampleRate: rate))
        // A common shift of both devices changes no alignment.
        XCTAssertFalse(DeviceLatencyCompensation.moved(from: old, to: ["a": 0.002, "b": 0.031], sampleRate: rate))
        XCTAssertTrue(DeviceLatencyCompensation.moved(from: [:], to: old, sampleRate: rate))
    }

    // MARK: Q13 cable rule

    func testCableRule() throws {
        // Flattened channels as the satellite controller maps them: device "a" at 0..7, "b" at 8..15.
        func flat(_ o: DeviceOffsetLoopbackSetup.Output) -> UInt32? {
            guard o.channel < 8 else { return nil }
            return o.deviceUID == "a" ? o.channel : o.deviceUID == "b" ? 8 + o.channel : nil
        }
        let driven: Set<UInt32> = [0, 9]  // "a" out 1 and "b" out 2 carry speakers
        let isDriven: (DeviceOffsetLoopbackSetup.Output) -> Bool? = { flat($0).map { driven.contains($0) } }
        let spare = DeviceOffsetLoopbackSetup(
            inputDeviceUID: "i", inputChannelA: 0, inputChannelB: 1,
            outputs: [.init(deviceUID: "a", channel: 7, isSpare: true), .init(deviceUID: "b", channel: 3, isSpare: true)])
        XCTAssertNoThrow(try spare.checkCables(amplifierOffConfirmed: false, isDriven: isDriven))
        var wrongSpare = spare
        wrongSpare.outputs[1].channel = 1
        XCTAssertThrowsError(try wrongSpare.checkCables(amplifierOffConfirmed: true, isDriven: isDriven)) {
            XCTAssertEqual($0 as? DeviceOffsetLoopbackSetup.CableRefusal, .spareChannelInUse(deviceUID: "b", channel: 1))
        }
        var borrowed = spare
        borrowed.outputs[0] = .init(deviceUID: "a", channel: 0, isSpare: false)
        XCTAssertThrowsError(try borrowed.checkCables(amplifierOffConfirmed: false, isDriven: isDriven)) {
            XCTAssertEqual($0 as? DeviceOffsetLoopbackSetup.CableRefusal, .borrowedChannelNeedsConfirmation(deviceUID: "a", channel: 0))
        }
        XCTAssertNoThrow(try borrowed.checkCables(amplifierOffConfirmed: true, isDriven: isDriven))
        var outside = spare
        outside.outputs[0] = .init(deviceUID: "c", channel: 0, isSpare: true)
        XCTAssertThrowsError(try outside.checkCables(amplifierOffConfirmed: true, isDriven: isDriven)) {
            XCTAssertEqual($0 as? DeviceOffsetLoopbackSetup.CableRefusal, .channelUnavailable(deviceUID: "c", channel: 0))
        }
    }

    /// Review finding: a session with no speaker routing (an output device profile) still drives its program channels, so
    /// a "spare" cable on one of them is refused; the used set comes from the live plan, not the stored routing.
    func testDrivenChannelsComeFromTheLivePlanWithoutRouting() throws {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .stereo, orderedDeviceUIDs: ["a", "b"], referenceDeviceUID: "a", physicalChannelCount: 8,
            programPhysicalChannels: [0, 1], subwooferPhysicalChannels: [5], subwooferCount: 1,
            bassManagementEnabled: true, speakerCalibrations: [:], subwooferCalibrations: [nil])
        XCTAssertFalse(plan.isRouted)
        XCTAssertEqual(plan.drivenPhysicalChannels, [0, 1, 5])
        let setup = DeviceOffsetLoopbackSetup(
            inputDeviceUID: "i", inputChannelA: 0, inputChannelB: 1,
            outputs: [.init(deviceUID: "a", channel: 1, isSpare: true), .init(deviceUID: "b", channel: 3, isSpare: true)])
        // "a" holds flattened 0..3 and "b" 4..7, so "b" out 2 is the subwoofer at 5 and "b" out 4 is 7.
        let driven = plan.drivenPhysicalChannels
        let isDriven: (DeviceOffsetLoopbackSetup.Output) -> Bool? = {
            driven.contains(($0.deviceUID == "a" ? 0 : 4) + $0.channel)
        }
        XCTAssertThrowsError(try setup.checkCables(amplifierOffConfirmed: false, isDriven: isDriven)) {
            XCTAssertEqual($0 as? DeviceOffsetLoopbackSetup.CableRefusal, .spareChannelInUse(deviceUID: "a", channel: 1))
        }
        var free = setup
        free.outputs[0].channel = 3
        XCTAssertNoThrow(try free.checkCables(amplifierOffConfirmed: false, isDriven: isDriven))
        free.outputs[1].channel = 1
        XCTAssertThrowsError(try free.checkCables(amplifierOffConfirmed: false, isDriven: isDriven)) {
            XCTAssertEqual($0 as? DeviceOffsetLoopbackSetup.CableRefusal, .spareChannelInUse(deviceUID: "b", channel: 1))
        }
    }

    // MARK: Loopback recorder IOProc

    func testRecorderWindowAndChannelLayoutCounter() throws {
        let recorder = try XCTUnwrap(N60LoopbackRecorderCreate(1_000, 1, 2))
        defer { N60LoopbackRecorderDestroy(recorder) }
        XCTAssertNil(N60LoopbackRecorderCreate(100, 1, 1), "two different channels")
        func deliver(frames: Int, channels: UInt32) {
            var samples = [Float](repeating: 0, count: frames * Int(channels))
            for f in 0..<frames { for c in 0..<Int(channels) { samples[f * Int(channels) + c] = Float(c) + Float(f) * 1e-3 } }
            samples.withUnsafeMutableBufferPointer { buffer in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(buffer.count * 4),
                                          mData: UnsafeMutableRawPointer(buffer.baseAddress)))
                var out = AudioBufferList()
                var ts = AudioTimeStamp()
                _ = N60LoopbackRecorderIOProc(0, &ts, &list, &ts, &out, &ts, UnsafeMutableRawPointer(recorder))
            }
        }
        deliver(frames: 256, channels: 4)
        XCTAssertEqual(N60LoopbackRecorderWritten(recorder), 0, "nothing recorded while disarmed")
        XCTAssertTrue(N60LoopbackRecorderArm(recorder))
        XCTAssertFalse(N60LoopbackRecorderArm(recorder), "busy while a window runs")
        for _ in 0..<4 { deliver(frames: 256, channels: 4) }
        XCTAssertEqual(N60LoopbackRecorderWritten(recorder), 1_000)
        XCTAssertEqual(N60LoopbackRecorderArmed(recorder), 0, "a full window disarms itself")
        XCTAssertEqual(recorder.pointee.a![3], 1 + 3e-3, accuracy: 1e-5)
        XCTAssertEqual(recorder.pointee.b![3], 2 + 3e-3, accuracy: 1e-5)
        // The input loses channel 2: those frames are silence and the counter says why.
        let missing = N60LoopbackRecorderMissingChannelBlocks(recorder)
        XCTAssertTrue(N60LoopbackRecorderArm(recorder))
        XCTAssertEqual(N60LoopbackRecorderWritten(recorder), 0, "a new window starts at frame 0")
        deliver(frames: 256, channels: 2)
        XCTAssertEqual(N60LoopbackRecorderMissingChannelBlocks(recorder), missing + 1)
        XCTAssertEqual(recorder.pointee.a![10], 0)
        N60LoopbackRecorderDisarm(recorder)
    }

    // MARK: Measurer flow

    func testMeasurerRecoversTheResidualAtEveryInputRate() async throws {
        for rate in Self.rates {
            let probe = FakeProbe()
            let recorder = FakeLoopback(rate: rate, probe: probe)
            recorder.masterArrival = 0.08
            recorder.satelliteArrival = 0.08 + 0.0123
            let measurer = ClockOffsetMeasurer(probe: probe, recorder: recorder, masterRate: 96_000, repeats: 4)
            let result = try await measurer.measure(
                masterChannel: 1, satelliteChannel: 9, masterName: "Main", satelliteName: "Sub",
                reportedMasterSeconds: 0.002, reportedSatelliteSeconds: 0.0135)
            // The fake places each chirp on whole input frames.
            let want = ((0.08 + 0.0123) * rate).rounded() / rate - (0.08 * rate).rounded() / rate
            XCTAssertEqual(result.offsetSeconds, want, accuracy: 0.25 / 96_000, "\(rate)")
            XCTAssertEqual(result.residualSeconds, want - 0.0115, accuracy: 0.25 / 96_000, "\(rate)")
            XCTAssertEqual(probe.cues, 2 + 4, "\(rate): two cable checks and four repeats")
            XCTAssertNil(probe.targets.last.flatMap { $0.0 ?? $0.1 }, "\(rate): targets cleared at the end")
        }
    }

    func testMeasurerRefusesSwappedAndMissingCables() async {
        let probe = FakeProbe()
        let swapped = FakeLoopback(rate: 48_000, probe: probe)
        swapped.swapped = true
        do {
            _ = try await ClockOffsetMeasurer(probe: probe, recorder: swapped, masterRate: 48_000).measure(
                masterChannel: 0, satelliteChannel: 4, masterName: "Main", satelliteName: "Sub",
                reportedMasterSeconds: 0, reportedSatelliteSeconds: 0)
            XCTFail("swapped cables measured")
        } catch {
            XCTAssertEqual(error as? ClockOffsetMeasurementError, .cableWrongInput(device: "Main"))
        }
        let silent = FakeLoopback(rate: 48_000, probe: probe)
        silent.satelliteMuted = true
        do {
            _ = try await ClockOffsetMeasurer(probe: probe, recorder: silent, masterRate: 48_000).measure(
                masterChannel: 0, satelliteChannel: 4, masterName: "Main", satelliteName: "Sub",
                reportedMasterSeconds: 0, reportedSatelliteSeconds: 0)
            XCTFail("a missing cable measured")
        } catch {
            XCTAssertEqual(error as? ClockOffsetMeasurementError, .cableNoSignal(device: "Sub"))
        }
        let noProbe = FakeProbe()
        noProbe.available = false
        do {
            _ = try await ClockOffsetMeasurer(probe: noProbe, recorder: FakeLoopback(rate: 48_000, probe: noProbe), masterRate: 48_000)
                .measure(masterChannel: 0, satelliteChannel: 4, masterName: "Main", satelliteName: "Sub",
                         reportedMasterSeconds: 0, reportedSatelliteSeconds: 0)
            XCTFail("measured without a probe")
        } catch {
            XCTAssertEqual(error as? ClockOffsetMeasurementError, .noProbe)
        }
    }

    // MARK: Satellite controller (fake Core Audio)

    func testControllerAnchorsReportsLatenciesAndOwnsTheProbe() throws {
        let bridge = UnsafeMutablePointer<N60LiveNChannelBridge>.allocate(capacity: 1)
        defer { bridge.deallocate() }
        let tee = try XCTUnwrap(N60SatelliteTeeCreate(bridge, 6, 0, 4, 4096))
        defer { N60SatelliteTeeDestroy(tee) }
        let driver = TimingDriver()
        driver.devices = [Self.device(id: 10, uid: "main", channels: 4, rate: 48_000),
                          Self.device(id: 11, uid: "sub", channels: 2, rate: 44_100)]
        driver.timings = [10: SatelliteOutputTiming(latencySeconds: 0.0011, leadSeconds: 0.006),
                          11: SatelliteOutputTiming(latencySeconds: 0.0023, leadSeconds: 0.004)]
        let controller = try XCTUnwrap(SatelliteOutputController(
            tee: tee, satellites: [SatelliteChannelLayout(uid: "sub", firstChannel: 4, channelCount: 2)],
            masterRate: 48_000, masterBufferFrames: 256, driver: driver, events: nil, masterUID: "main"))
        XCTAssertFalse(controller.setProbeTargets(0, 4), "no probe before start")
        controller.start()
        let snapshot = controller.latencySnapshot()
        XCTAssertEqual(snapshot.master?.halLatencySeconds, 0.0011)
        XCTAssertEqual(snapshot.satellites.map(\.uid), ["sub"])
        XCTAssertEqual(snapshot.satellites.first?.halLatencySeconds, 0.0023)
        // Anchored: the path latency includes the satellite's lead (4 ms) on top of the ring's start fill.
        XCTAssertGreaterThan(snapshot.satellites.first?.addedLatencySeconds ?? 0, 0.004)
        XCTAssertEqual(controller.probeChannel(deviceUID: "main", channel: 2), 2)
        XCTAssertEqual(controller.probeChannel(deviceUID: "sub", channel: 1), 5)
        XCTAssertNil(controller.probeChannel(deviceUID: "sub", channel: 2))
        XCTAssertNil(controller.probeChannel(deviceUID: "other", channel: 0))
        XCTAssertTrue(controller.setProbeTargets(2, 5))
        controller.stop()
        XCTAssertFalse(controller.setProbeTargets(2, 5), "the probe goes with the path")
    }

    private static func device(id: AudioDeviceID, uid: String, channels: UInt32, rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: uid, nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: channels)
    }
}

private final class FakeProbe: ClockOffsetProbing {
    var available = true
    var targets: [(UInt32?, UInt32?)] = []
    var cues = 0
    func setProbeTargets(_ channelA: UInt32?, _ channelB: UInt32?) -> Bool {
        targets.append((channelA, channelB))
        return available
    }
    func cueProbe() { cues += 1 }
}

/// A loopback that plays the offset chirp (at its own rate) on input A when the master channel is a target and on input B
/// when the satellite channel is, at fixed arrival times. `swapped` crosses the cables; `satelliteMuted` drops B.
private final class FakeLoopback: ClockOffsetLoopbackRecording {
    let sampleRate: Double
    private let probe: FakeProbe
    var masterArrival = 0.05
    var satelliteArrival = 0.06
    var swapped = false
    var satelliteMuted = false

    init(rate: Double, probe: FakeProbe) {
        sampleRate = rate
        self.probe = probe
    }

    func capture(seconds: Double, during action: () -> Void) async throws -> (a: [Float], b: [Float]) {
        action()
        let frames = Int((seconds * sampleRate).rounded(.up))
        var a = [Float](repeating: 0, count: frames), b = a
        let chirp = ClockOffsetProbeSignal.samples(rate: sampleRate)
        let masterOn = probe.targets.last.map { $0.0 != nil } ?? false
        let satOn = probe.targets.last.map { $0.1 != nil } ?? false
        func place(_ into: inout [Float], at seconds: Double) {
            // Sub-sample placement by linear interpolation is not band-limited; use whole frames plus the chirp itself.
            let start = Int((seconds * sampleRate).rounded())
            for (i, v) in chirp.enumerated() where start + i < into.count { into[start + i] += v }
        }
        if masterOn { swapped ? place(&b, at: masterArrival) : place(&a, at: masterArrival) }
        if satOn, !satelliteMuted { swapped ? place(&a, at: satelliteArrival) : place(&b, at: satelliteArrival) }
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

private final class TimingDriver: SatelliteDeviceDriving {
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
