import Foundation

// E37 S4c (Q11 (ii), owner 3 Dec 2026): the HAL measurement aggregate's own offset between the master and a satellite,
// measured with the S4 loopback cables through `MultichannelCalibrationTransport`. Lab and calibration captures run on that
// aggregate (Q3), so a capture of a way on the satellite carries this offset; the alignment planner shifts it out before
// designing (`SpeakerRoutingAlignmentPlanner`).
//
// One pass, one aggregate (a second aggregate could start with a different offset): the master's cabled channel is the
// transport's primary output and the satellite's is its reference program; input A (master cable) is the transport's
// primary input and input B (satellite cable) its reference input, both channels of one device, so the input's latency
// and clock cancel in the difference. The pass is `2 + repeats` windows from the end of the lead-in:
//
//   window 0: chirp on the master only        (cable check: must arrive on A only)
//   window 1: chirp on the satellite only     (cable check: must arrive on B only)
//   window 2...: chirp on both at the same frame (the offset, median of the repeats)
//
// The chirp is the S4 offset probe (2 to 18 kHz, 50 ms, -30 dBFS peak; `n60_measure_offset_chirp_defaults`), so a borrowed
// speaker channel gets the same Q13 level as the satellite-path measurement. Control plane only: the transport prepares
// every buffer before its IOProc starts and nothing here runs in an audio callback.

/// Builds the transport for one aggregate pass from the program (the master's train), the loopback input's two channels,
/// the master's flattened output channel and the satellite's program (its train on its own flattened channel). The engine
/// binds the route plan, outputs and input device to a `MultichannelCalibrationTransport`; tests simulate the aggregate.
typealias AggregateOffsetTransportFactory = @Sendable (
    _ program: RoomCorrectionSweepProgram,
    _ inputChannelA: Int,
    _ inputChannelB: Int,
    _ masterChannel: UInt32,
    _ satelliteProgram: MultichannelReferenceProgram
) throws -> any MultichannelCalibrationTransporting

struct AggregateOffsetMeasurement: Equatable {
    /// Satellite arrival minus master arrival through the aggregate (positive: the satellite plays later).
    var offsetSeconds: Double
    var spreadFrames: Double
    var repeats: UInt32
}

/// The pass layout at one rate.
struct AggregateOffsetProgram {
    static let windowSeconds = ClockOffsetMeasurer.windowSeconds
    static let leadInSeconds = 0.1
    static let tailSeconds = 0.05

    let sampleRate: Double
    let repeats: UInt32
    let chirp: [Float]
    let windowFrames: Int
    let leadInFrames: Int
    let tailFrames: Int

    init(sampleRate: Double, repeats: UInt32 = ClockOffsetMeasurer.defaultRepeats) throws {
        guard sampleRate.isFinite, sampleRate >= 8_000 else { throw ClockOffsetMeasurementError.recorder("unsupported rate") }
        self.sampleRate = sampleRate
        self.repeats = min(max(repeats, 1), UInt32(N60_MEASURE_OFFSET_MAX_REPEATS))
        chirp = ClockOffsetProbeSignal.samples(rate: sampleRate)
        guard !chirp.isEmpty else { throw ClockOffsetMeasurementError.recorder("unsupported rate") }
        windowFrames = Int((Self.windowSeconds * sampleRate).rounded())
        leadInFrames = Int((Self.leadInSeconds * sampleRate).rounded())
        tailFrames = Int((Self.tailSeconds * sampleRate).rounded())
    }

    var windowCount: Int { 2 + Int(repeats) }

    /// One output's samples from the end of the lead-in: the chirp at the start of each window it plays in.
    private func train(cableCheckWindow: Int) -> [Float] {
        var out = [Float](repeating: 0, count: windowCount * windowFrames)
        for w in 0..<windowCount where w == cableCheckWindow || w >= 2 {
            out.replaceSubrange((w * windowFrames)..<(w * windowFrames + chirp.count), with: chirp)
        }
        return out
    }

    var masterSamples: [Float] { train(cableCheckWindow: 0) }
    var satelliteSamples: [Float] { train(cableCheckWindow: 1) }

    /// The transport's program: the master's train is the primary output; analysis never deconvolves it.
    var program: RoomCorrectionSweepProgram {
        RoomCorrectionSweepProgram(
            settings: RoomCorrectionSweepSettings(sampleRate: sampleRate), sampleRate: sampleRate, sweepSamples: masterSamples,
            inverseFilter: [], leadInFrames: leadInFrames, tailFrames: tailFrames)
    }

    func satelliteProgram(outputChannel: UInt32) -> MultichannelReferenceProgram {
        MultichannelReferenceProgram(samples: satelliteSamples, startFrame: leadInFrames, outputChannelIndex: outputChannel)
    }

    /// Window `w` of a capture (frames from the chirp's start in that window).
    func window(_ w: Int, of capture: [Float]) -> ArraySlice<Float> {
        let start = leadInFrames + w * windowFrames
        guard capture.count >= start + windowFrames else { return [] }
        return capture[start..<(start + windowFrames)]
    }

    /// Cable check on windows 0 and 1, then the offset over the remaining windows.
    func analyse(a: [Float], b: [Float], masterName: String, satelliteName: String) throws -> AggregateOffsetMeasurement {
        var params = n60_measure_offset_params()
        n60_measure_offset_defaults(sampleRate, sampleRate, &params)
        guard a.count >= leadInFrames + windowCount * windowFrames, b.count == a.count else {
            throw ClockOffsetMeasurementError.recorder("short capture")
        }
        for (w, expected, name) in [(0, UInt32(0), masterName), (1, UInt32(1), satelliteName)] {
            let wa = Array(window(w, of: a)), wb = Array(window(w, of: b))
            var cable = n60_measure_offset_cable()
            let status = wa.withUnsafeBufferPointer { pa in
                wb.withUnsafeBufferPointer { pb in
                    chirp.withUnsafeBufferPointer {
                        n60_measure_offset_check_cable(
                            &params, $0.baseAddress!, UInt64($0.count), pa.baseAddress!, pb.baseAddress!, UInt64(windowFrames),
                            expected, &cable)
                    }
                }
            }
            switch status {
            case N60_MEASURE_OK: break
            case N60_MEASURE_ERR_OFFSET_WRONG_INPUT: throw ClockOffsetMeasurementError.cableWrongInput(device: name)
            case N60_MEASURE_ERR_OFFSET_WEAK: throw ClockOffsetMeasurementError.cableNoSignal(device: name)
            default: throw ClockOffsetMeasurementError.failed(status)
            }
        }
        let start = leadInFrames + 2 * windowFrames
        let end = start + Int(repeats) * windowFrames
        let ra = Array(a[start..<end]), rb = Array(b[start..<end])
        var result = n60_measure_offset_result()
        let status = ra.withUnsafeBufferPointer { pa in
            rb.withUnsafeBufferPointer { pb in
                chirp.withUnsafeBufferPointer {
                    n60_measure_offset_estimate(
                        &params, $0.baseAddress!, UInt64($0.count), pa.baseAddress!, pb.baseAddress!, UInt64(windowFrames),
                        repeats, &result)
                }
            }
        }
        switch status {
        case N60_MEASURE_OK: break
        case N60_MEASURE_ERR_OFFSET_WEAK: throw ClockOffsetMeasurementError.weakArrival
        case N60_MEASURE_ERR_OFFSET_SPREAD: throw ClockOffsetMeasurementError.spread(masterFrames: result.spread_master_frames)
        case N60_MEASURE_ERR_OFFSET_LIMIT: throw ClockOffsetMeasurementError.overLimit(seconds: result.offset_seconds)
        default: throw ClockOffsetMeasurementError.failed(status)
        }
        return AggregateOffsetMeasurement(
            offsetSeconds: result.offset_seconds, spreadFrames: result.spread_master_frames, repeats: repeats)
    }
}

enum AggregateOffsetMeasurer {
    /// Longest wait for the pass to finish beyond its own length.
    static let completionMarginSeconds = 5.0

    /// Runs one aggregate pass and returns the offset. `masterChannel` and `satelliteChannel` are flattened channels of the
    /// aggregate's route plan; `inputChannelA` and `inputChannelB` are channels of the loopback input device.
    static func measure(
        sampleRate: Double, masterChannel: UInt32, satelliteChannel: UInt32, inputChannelA: Int, inputChannelB: Int,
        masterName: String, satelliteName: String, makeTransport: AggregateOffsetTransportFactory
    ) async throws -> AggregateOffsetMeasurement {
        guard masterChannel != satelliteChannel, inputChannelA != inputChannelB else {
            throw ClockOffsetMeasurementError.recorder("the two cables need different channels")
        }
        let layout = try AggregateOffsetProgram(sampleRate: sampleRate)
        let transport = try makeTransport(
            layout.program, inputChannelA, inputChannelB, masterChannel, layout.satelliteProgram(outputChannel: satelliteChannel))
        do {
            try transport.start()
            let seconds = Double(layout.program.captureFrameCount) / sampleRate
            let deadline = Date().addingTimeInterval(seconds + completionMarginSeconds)
            while transport.snapshot()?.complete != true {
                guard Date() < deadline else { throw MultichannelCalibrationTransportError.incompleteCapture }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let capture = try transport.finishAndMaterialize()
            guard let b = capture.referenceSamples else { throw MultichannelCalibrationTransportError.incompleteCapture }
            return try layout.analyse(a: capture.samples, b: b, masterName: masterName, satelliteName: satelliteName)
        } catch {
            transport.cancel()
            throw error
        }
    }
}
