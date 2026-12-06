import XCTest
@testable import NotchSixty

/// E31 S3: the lip-sync total. An impulse is played through the production graph by a fake transport that keeps the
/// production timing rules (capture buffers delivered whole, the bridge gate from `AudioStartupGatePolicy`, an output buffer
/// presented one buffer ahead, each device's own latency), and it must reach the speaker at the frame "to the speaker"
/// predicts, within one frame, at the eight rates. The chain carries the linear-phase EQ, a protection look-ahead, an AU rack
/// fake with a declared latency and one satellite device aligned by a lane delay.
@MainActor
final class LipSyncTotalTests: XCTestCase {
    private typealias F = SignalPathFixtures

    /// The AU rack fake: a pure delay of `frames`, its declared latency.
    private final class DelayRack {
        let frames: Int
        var ring: [[Float]]
        var position = 0
        init(frames: Int, channels: Int) {
            self.frames = frames
            ring = [[Float]](repeating: [Float](repeating: 0, count: frames), count: channels)
        }
    }

    private static let rackProcess: n60_external_process_fn = { context, input, output, channels, frames in
        guard let context, let input, let output else { return 0 }
        let rack = Unmanaged<DelayRack>.fromOpaque(context).takeUnretainedValue()
        for i in 0..<Int(frames) {
            for c in 0..<min(Int(channels), rack.ring.count) {
                guard let src = input[c], let dst = output[c] else { return 0 }
                let x = src[i]
                dst[i] = rack.ring[c][rack.position]
                rack.ring[c][rack.position] = x
            }
            rack.position = (rack.position + 1) % rack.frames
        }
        return 1
    }

    /// The default (21 ms) linear-phase EQ of one +3 dB peak at 1 kHz, as the program FIR stage the EQ publishes.
    private func linearPhaseEQ(_ rate: Double) throws -> UnifiedGraphStageSpec {
        let delay = EQLinearPhaseLength.default.groupDelayFrames(sampleRate: rate)
        var coefficients = [Double](repeating: 0, count: 5)
        XCTAssertEqual(n60_eq_design_section(0, rate, 1_000, 3, 1, &coefficients), 1)
        let section = coefficients.map(Float.init)
        var taps = [Float](repeating: 0, count: Int(delay) * 2 + 1)
        let designed = taps.withUnsafeMutableBufferPointer { out in
            section.withUnsafeBufferPointer { n60_eq_linear_phase_design(rate, delay, $0.baseAddress, 1, out.baseAddress, UInt64(out.count), nil) }
        }
        XCTAssertEqual(designed, 1, "linear-phase design at \(rate)")
        return F.stage(N60_STAGE_FIR, id: 4, laneA: 0, mask: 3, capacity: delay, params: taps)
    }

    /// `fraction` nil: the integer LANE_DELAY alignment. Otherwise the alignment is a FRAC_DELAY (Thiran all-pass) of
    /// `alignFrames + fraction` frames at the DELAY position, as the routing compiler builds a fractional one (G26).
    private func chain(_ rate: Double, alignFrames: UInt32, rackFrames: UInt32, fraction: Float? = nil) throws -> UnifiedGraphSpec {
        var protection = UnifiedGraphOutputProtection.hardLimitParameters
        protection[4] = 10
        let align: UnifiedGraphStageSpec? = fraction == nil
            ? F.stage(N60_STAGE_LANE_DELAY, id: 6, laneA: 0, capacity: 1_024, params: [Float(alignFrames)]) : nil
        let fractional: UnifiedGraphStageSpec? = fraction.map {
            F.stage(N60_STAGE_FRAC_DELAY, id: 9, laneA: 0, params: [Float(alignFrames), $0])
        }
        return UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [
            F.stage(N60_STAGE_SANITISE, id: 1),
            F.stage(N60_STAGE_METER_IN, id: 2),
            F.stage(N60_STAGE_GAIN, id: 3, params: [1]),
            try linearPhaseEQ(rate),
            F.stage(N60_STAGE_METER_OUT, id: 5),
            // The satellite alignment the routing compiler adds: lane 0 is the master, lane 1 the later satellite.
            align,
            fractional,
            F.stage(N60_STAGE_PROTECTION, id: 7, params: protection),
            F.stage(N60_STAGE_FINAL_METER, id: 8),
        ].compactMap { $0 }, denoiserPark: nil).insertingExternalRackStage(latencyFrames: rackFrames)
    }

    /// The fake transport. Returns, per lane, the speaker frame of the largest output sample minus the impulse's frame.
    private func arrival(
        host: UnifiedGraphHost, buffer: Int, captureLatency: Int, deviceLatency: [Int], impulseAt t0: Int, callbacks: Int
    ) throws -> [Int] {
        let gate = AudioStartupGatePolicy(outputBufferFrames: UInt32(buffer), sampleRate: host.appliedSpec.sampleRate)
        let lanes = 2
        var fifo = [[Float]](repeating: [], count: lanes)
        var open = false
        var best = [(value: Float, at: Int)](repeating: (0, -1), count: lanes)
        for k in 0..<callbacks {
            // Capture callback at time (k + 1) * buffer: the block heard over [k * buffer, (k + 1) * buffer), shifted by the
            // input latency.
            for lane in 0..<lanes {
                for j in 0..<buffer { fifo[lane].append(k * buffer + j - captureLatency == t0 ? 0.01 : 0) }
            }
            // Output callback at the same time: waits for the activation fill, then takes one buffer, presented one buffer on.
            if !open, fifo[0].count >= Int(gate.activationBufferedFrames) { open = true }
            guard open else { continue }
            let block = fifo.map { Array($0.prefix(buffer)) }
            for lane in 0..<lanes { fifo[lane].removeFirst(buffer) }
            XCTAssertEqual(fifo[0].count, Int(gate.steadyStateTargetFrames), "steady queue is the policy's target")
            let out = try host.processOffline(input: block, frames: buffer)
            for lane in 0..<lanes {
                for (j, y) in out[lane].enumerated() where abs(y) > best[lane].value {
                    best[lane] = (abs(y), (k + 1) * buffer + buffer + j + deviceLatency[lane])
                }
            }
        }
        return best.map { $0.at - t0 }
    }

    func testImpulseReachesTheSpeakerWhereTheTotalPredictsAtEveryRate() throws {
        try assertImpulseArrival(fraction: nil)
    }

    /// G26: the satellite alignment as a Thiran fractional delay (96.5 frames). The core reports the whole frames as the
    /// latency; the half frame lands within the one-frame tolerance at every rate.
    func testFractionalDelayAlignmentReachesTheSpeakerWhereTheTotalPredictsAtEveryRate() throws {
        try assertImpulseArrival(fraction: 0.5)
    }

    private func assertImpulseArrival(fraction: Float?) throws {
        let buffer = 512, captureLatency = 40, rackFrames = 37, align = 96, master = 48
        for rate in F.rates {
            let spec = try chain(rate, alignFrames: UInt32(align), rackFrames: UInt32(rackFrames), fraction: fraction)
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            let rack = DelayRack(frames: rackFrames, channels: 2)
            let raw = try XCTUnwrap(host.rawGraph)
            XCTAssertEqual(n60_graph_set_external_processor(
                OpaquePointer(raw), Self.rackProcess, Unmanaged.passUnretained(rack).toOpaque(), 2), N60_STATUS_OK)
            defer { _ = n60_graph_set_external_processor(OpaquePointer(raw), nil, nil, 0) }

            // The production rules: the model's graph total, the session's capture side, the aligned device latency.
            let model = try SignalPathModel.build(spec: host.appliedSpec, lane: 0, outputFormat: F.int24)
            XCTAssertEqual(model.graphLatencyFrames, Int(host.latencyFrames), "model total is the core's at \(rate)")
            let gate = AudioStartupGatePolicy(outputBufferFrames: UInt32(buffer), sampleRate: rate)
            let input = try XCTUnwrap(SignalPathInputBuffering.make(
                TransportCaptureBuffering(aggregateDeviceID: 1, ringPrimeFrames: nil, bridgeTargetFrames: gate.steadyStateTargetFrames,
                                          inputRate: rate),
                aggregateReading: .init(latencySeconds: Double(captureLatency) / rate, bufferSeconds: Double(buffer) / rate)))
            let device = SignalPathTotals.alignedDeviceSeconds(
                single: 0.5, satellites: ["master": Double(master) / rate, "satellite": Double(master + align) / rate])
            let totals = SignalPathTotals(
                sampleRate: rate, graphFrames: model.graphLatencyFrames, bufferSeconds: Double(buffer) / rate,
                deviceSeconds: device, rackFrames: rackFrames, input: input)
            let predicted = try XCTUnwrap(totals.toSpeakerSeconds) * rate

            let callbacks = (model.graphLatencyFrames + 8 * buffer) / buffer + 4
            let measured = try withExtendedLifetime(rack) {
                try arrival(host: host, buffer: buffer, captureLatency: captureLatency,
                            deviceLatency: [master, master + align], impulseAt: 3 * buffer + 100, callbacks: callbacks)
            }
            for lane in 0..<2 {
                // The core reports a FRAC_DELAY's whole frames as its latency (graph.h "Fractional delay"); the Thiran
                // all-pass's fraction (here on lane 0) is the only part the total leaves out.
                let fractionFrames = lane == 0 ? Double(fraction ?? 0) : 0
                XCTAssertEqual(Double(measured[lane]), predicted + fractionFrames, accuracy: 1, "lane \(lane) at \(rate)")
            }
            XCTAssertEqual(try XCTUnwrap(totals.driverLatencyInputs).totalFrames, UInt32(predicted.rounded()), "driver value at \(rate)")
        }
    }

    func testCaptureSideOnTheTapAndTheDriver() throws {
        for rate in F.rates {
            let tap = try XCTUnwrap(SignalPathInputBuffering.make(
                TransportCaptureBuffering(aggregateDeviceID: 9, ringPrimeFrames: nil, bridgeTargetFrames: 256, inputRate: rate),
                aggregateReading: .init(latencySeconds: 0.001, bufferSeconds: 0.002)))
            XCTAssertEqual(tap.path, .processTap)
            XCTAssertEqual(tap.seconds, 0.003 + 256 / rate, accuracy: 1e-12)
            let driver = try XCTUnwrap(SignalPathInputBuffering.make(
                TransportCaptureBuffering(aggregateDeviceID: nil, ringPrimeFrames: VirtualDeviceCaptureSource.primeFrames(maxCallbackFrames: 512),
                                          bridgeTargetFrames: 512, inputRate: rate), aggregateReading: nil))
            XCTAssertEqual(driver.path, .virtualDriver)
            XCTAssertEqual(driver.seconds, (1_024 + 512) / rate, accuracy: 1e-12)
        }
        XCTAssertNil(SignalPathInputBuffering.make(
            TransportCaptureBuffering(aggregateDeviceID: 1, ringPrimeFrames: nil, bridgeTargetFrames: 1, inputRate: 0), aggregateReading: nil))
        XCTAssertNil(SignalPathInputBuffering.make(
            TransportCaptureBuffering(aggregateDeviceID: nil, ringPrimeFrames: nil, bridgeTargetFrames: 512, inputRate: 48_000),
            aggregateReading: nil), "tap path with no aggregate reading is not reported, not 0 ms")
        XCTAssertEqual(VirtualDeviceCaptureSource.primeFrames(maxCallbackFrames: 4_096), 8_192)
        XCTAssertEqual(VirtualDeviceCaptureSource.primeFrames(maxCallbackFrames: .max), .max)
    }

    func testHintNamesTheOffsetOnTheTapAndTheDriverOnTheDriver() {
        var totals = SignalPathTotals(sampleRate: 48_000, graphFrames: 480, bufferSeconds: 0.01, deviceSeconds: 0.002)
        totals.input = SignalPathInputBuffering(path: .processTap, captureSeconds: 0.01, queueSeconds: 0.01)
        XCTAssertEqual(totals.addedText, "40.0 ms")
        XCTAssertTrue(totals.hint.contains("set the video player's audio offset to 40.0 ms"))
        XCTAssertEqual(totals.shortHint, "Video audio offset: 40.0 ms")
        totals.input?.path = .virtualDriver
        XCTAssertTrue(totals.hint.contains("from the Notch Sixty driver"))
        XCTAssertFalse(totals.shortHint.contains("offset"))
    }

    /// One output: its own latency. Satellites: the earliest device, since every other lane is delayed to land with the latest.
    func testAlignedDeviceLatencyIsTheEarliestDevice() {
        XCTAssertEqual(SignalPathTotals.alignedDeviceSeconds(single: 0.004, satellites: [:]), 0.004)
        XCTAssertEqual(SignalPathTotals.alignedDeviceSeconds(single: 0.004, satellites: ["a": 0.003, "b": 0.009]), 0.003)
        XCTAssertNil(SignalPathTotals.alignedDeviceSeconds(single: nil, satellites: [:]))
    }

    /// The page re-reads the total when the rate, the buffer, a satellite or the rack changes.
    func testPageTotalFollowsRateBufferSatelliteAndRackChanges() async throws {
        let input = SignalPathInputBuffering(path: .processTap, captureSeconds: 0.002, queueSeconds: 0.001)
        var snapshot = F.snapshot(F.stereo(48_000))
        snapshot.input = input
        let source = FakeSignalPathSource(snapshot)
        let page = SignalPathPageModel(source: source)
        await page.pollOnce()
        var last = try XCTUnwrap(page.totals)
        XCTAssertEqual(last.input, input)
        XCTAssertEqual(last.addedSeconds, 0.003 + last.graphSeconds + 0.005, accuracy: 1e-12)

        func expectChange(_ what: String, _ change: (inout SignalPathSnapshot) -> Void) async throws {
            change(&snapshot)
            source.snap = snapshot
            await page.pollOnce()
            let next = try XCTUnwrap(page.totals)
            XCTAssertNotEqual(next, last, what)
            last = next
        }
        try await expectChange("rate") { $0.spec = F.stereo(96_000) }
        try await expectChange("buffer") { $0.bufferSeconds = 0.010; $0.input?.queueSeconds = 0.002 }
        try await expectChange("satellite") { $0.deviceSeconds = 0.020 }
        try await expectChange("rack") { $0.rack = SignalPathRack(latencyFrames: 512, channelCount: 2) }
        XCTAssertEqual(last.rackFrames, 512)
    }

    func testDashboardTileShowsTheAddedDelayAndTheHintWhenGiven() {
        var inputs = DashboardInputs()
        inputs.latencyMilliseconds = 10
        inputs.deviceLatencyMilliseconds = 2
        inputs.bufferMilliseconds = 5
        let before = DashboardModel.health(inputs).first { $0.id == "latency" }
        XCTAssertEqual(before?.title, "Total latency", "without the lip-sync total the G71 tile stays")
        XCTAssertNil(before?.detail)
        inputs.lipSync = SignalPathTotals(
            sampleRate: 48_000, graphFrames: 480, bufferSeconds: 0.01, deviceSeconds: 0.002,
            input: SignalPathInputBuffering(path: .processTap, captureSeconds: 0.01, queueSeconds: 0.01))
        let item = DashboardModel.health(inputs).first { $0.id == "latency" }
        XCTAssertEqual(item?.title, "Added delay")
        XCTAssertEqual(item?.value, "40.0 ms")
        XCTAssertEqual(item?.detail, "To the speaker 42.0 ms. Video audio offset: 40.0 ms")
    }
}
