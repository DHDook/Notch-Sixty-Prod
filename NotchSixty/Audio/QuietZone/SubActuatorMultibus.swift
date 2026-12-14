import Foundation

// E26 S6a: multi-bus transport planning for the sub-aware Quiet Zone. The splitter-rendered through-feed (S2c) is
// split into the signal each hardware output plays (left main, right main, sub), so a sweep can drive the mains and
// the sub together on their real outputs, and each output can be swept alone for the post-split leakage sweep. Also
// verifies the band delay and level of that render against the impulse-response render (design 5).
//
// Realtime contract (AGENTS.md section 4): control plane only, allocates. The bridge's IOProc is the only realtime
// consumer, and it reads the lane programs this plan hands the transport. Sample rate: any; every quantity is in
// frames at the device rate or in seconds and hertz. Channels: at most 1 primary plus 7 lane programs.

/// Which hardware output channel plays which part of the split feed (a 2.1 interface with the sub on output 3 is
/// left 0, right 1, sub 2).
struct SubActuatorOutputMap: Equatable, Sendable {
    var leftOutput: UInt32
    var rightOutput: UInt32
    var subOutput: UInt32

    enum MapError: Error, Equatable, LocalizedError {
        case outputsClash
        case outputUnavailable(UInt32, available: Int)

        var errorDescription: String? {
            switch self {
            case .outputsClash: return "The left, right and sub outputs must be three different outputs."
            case .outputUnavailable(let channel, let available):
                return "Output \(channel + 1) does not exist on this device (\(available) outputs)."
            }
        }
    }

    func validate(outputChannelCount: Int) throws {
        guard Set([leftOutput, rightOutput, subOutput]).count == 3 else { throw MapError.outputsClash }
        for channel in [leftOutput, rightOutput, subOutput] where Int(channel) >= outputChannelCount {
            throw MapError.outputUnavailable(channel, available: outputChannelCount)
        }
    }
}

/// One output's signal, at the device rate.
struct SubActuatorOutputSignal: Equatable, Sendable {
    enum Role: Equatable, Sendable { case leftMain, rightMain, sub }
    var role: Role
    var outputChannel: UInt32
    var samples: [Float]

    var isSilent: Bool { samples.allSatisfy { $0 == 0 } }
}

/// The transport plan for one feed: the primary output plus up to six more outputs played in the same pass.
struct SubActuatorMultibusSweepPlan: Equatable, Sendable {
    var primary: SubActuatorOutputSignal
    var lanes: [SubActuatorOutputSignal]
    var frameCount: Int

    /// Every non-silent output, primary first. The mains split into low, mid and high buses that sum to the main's
    /// own output; the sub plays `SubMono`.
    static func make(
        rendered: ThroughFeedSplitterRenderer.Rendered, map: SubActuatorOutputMap, outputChannelCount: Int
    ) throws -> SubActuatorMultibusSweepPlan {
        try map.validate(outputChannelCount: outputChannelCount)
        func sum(_ buses: [N60SpeakerOutputBus]) -> [Float] {
            var out = [Float](repeating: 0, count: rendered.frameCount)
            let indices = buses.map { $0.rawValue }
            rendered.interleaved.withUnsafeBufferPointer {
                n60_measure_sum_channel_list(
                    $0.baseAddress, UInt32(ThroughFeedSplitterRenderer.busCount), indices, UInt32(indices.count),
                    UInt64(rendered.frameCount), &out)
            }
            return out
        }
        let left = SubActuatorOutputSignal(
            role: .leftMain, outputChannel: map.leftOutput,
            samples: sum([N60SpeakerOutputBusLeftLow, N60SpeakerOutputBusLeftMid, N60SpeakerOutputBusLeftHigh]))
        let right = SubActuatorOutputSignal(
            role: .rightMain, outputChannel: map.rightOutput,
            samples: sum([N60SpeakerOutputBusRightLow, N60SpeakerOutputBusRightMid, N60SpeakerOutputBusRightHigh]))
        let sub = SubActuatorOutputSignal(
            role: .sub, outputChannel: map.subOutput, samples: sum([N60SpeakerOutputBusSubMono]))
        let live = [left, right, sub].filter { !$0.isSilent }
        guard let primary = live.first else { throw ThroughFeedSplitterRenderer.RenderError.renderFailed }
        return SubActuatorMultibusSweepPlan(primary: primary, lanes: Array(live.dropFirst()), frameCount: rendered.frameCount)
    }

    /// The post-split leakage sweep per output: one single-output pass each, with that output's bus content as the
    /// sweep. Reuses the single-output transport unchanged.
    var leakagePasses: [SubActuatorOutputSignal] { [primary] + lanes }

    /// The lane programs the multi-bus transport attaches beside the primary sweep. `startFrame` is an absolute
    /// capture-timeline frame, so every lane starts where the primary sweep starts: after the lead-in.
    func laneProgramsForTransport(leadInFrames: Int) -> [MultichannelLaneProgram] {
        lanes.map {
            MultichannelLaneProgram(samples: $0.samples, startFrame: leadInFrames, outputChannelIndex: $0.outputChannel)
        }
    }
}

/// Re-verifies, on the splitter render, the band delay and level the anti-noise will see (design 5). A sweep cannot
/// go through the sweep analyzer for this (it re-times and normalises), so the render is divided by the dry sweep
/// band by band in the frequency domain, and compared with the impulse render's bands.
enum SplitterRenderVerifier {
    struct Result: Equatable, Sendable {
        var worstGainErrorDB: Double
        var worstDelayErrorSeconds: Double
        var bandsCompared: Int
        var passes: Bool
    }

    static let gainToleranceDB = 1.0
    static let delayToleranceSeconds = 0.0005
    /// Bands that stick out of the sweep's own range, or where the dry sweep has less than this fraction of its peak band energy, are skipped (the sweep gives no estimate there).
    static let minimumDryEnergyFraction = 1.0e-4

    /// The bands the verifier covers by default: the whole 20-450 Hz analysis range, so the sub bands are inside it
    /// (E26 S6b, G2). The lowest third-octave band reaches down to 17.8 Hz.
    static let defaultSweepRangeHz: ClosedRange<Double> = 15...450
    /// Both signals are boxcar-averaged and decimated to a rate of at least this before the band DFTs (control-plane
    /// cost only: the bands are below 500 Hz, and the same filter acts on both signals, so their ratio is unchanged).
    static let minimumAnalysisRateHz = 4_000.0

    static func verify(
        dry fullDry: [Float], rendered fullRendered: [Float], impulseBands: [CombinedPathBand], sampleRate fullRate: Double,
        sweepRangeHz: ClosedRange<Double> = defaultSweepRangeHz
    ) -> Result {
        guard fullDry.count == fullRendered.count, !fullDry.isEmpty, fullRate > 0, fullRate.isFinite else {
            return Result(worstGainErrorDB: .infinity, worstDelayErrorSeconds: .infinity, bandsCompared: 0, passes: false)
        }
        let factor = max(1, Int(fullRate / minimumAnalysisRateHz))
        let dry = decimate(fullDry, by: factor), rendered = decimate(fullRendered, by: factor)
        let sampleRate = fullRate / Double(factor)
        var energies: [Double] = []
        for band in impulseBands { energies.append(dryEnergy(dry, band: band, sampleRate: sampleRate)) }
        let peak = energies.max() ?? 0
        var worstGain = 0.0, worstDelay = 0.0, compared = 0
        for (i, band) in impulseBands.enumerated() where peak > 0 && energies[i] >= peak * minimumDryEnergyFraction
            && band.lowHz >= sweepRangeHz.lowerBound && band.highHz <= sweepRangeHz.upperBound {
            guard let reference = band.delaySeconds else { continue }
            let measured = bandResponse(dry: dry, rendered: rendered, band: band, sampleRate: sampleRate)
            guard let delay = measured.delay else { continue }
            let gainError = abs(n60_anc_amplitude_db_floor(measured.gain, 1e-12) - band.gainDB)
            worstGain = max(worstGain, gainError)
            worstDelay = max(worstDelay, abs(delay - reference))
            compared += 1
        }
        return Result(
            worstGainErrorDB: worstGain, worstDelayErrorSeconds: worstDelay, bandsCompared: compared,
            passes: compared > 0 && worstGain <= gainToleranceDB && worstDelay <= delayToleranceSeconds)
    }

    /// Block average (a boxcar low-pass) then keep one value per block. Both signals take the same path, so the
    /// filter's gain and half-block delay drop out of the ratio. E21 S15 part 3l: the maths below run in the core.
    private static func decimate(_ x: [Float], by factor: Int) -> [Float] {
        guard factor > 1 else { return x }
        var out = [Float](repeating: 0, count: x.count / factor)
        _ = n60_anc_boxcar_decimate(x, UInt32(x.count), UInt32(factor), &out)
        return out
    }

    private static func dryEnergy(_ dry: [Float], band: CombinedPathBand, sampleRate: Double) -> Double {
        n60_anc_hann_power(dry, UInt32(dry.count), (band.lowHz + band.highHz) / 2, sampleRate)
    }

    /// H(f) = Y(f) / X(f) at the band's frequencies (Hann-windowed DFTs), with the same weighting as the impulse
    /// analysis.
    private static func bandResponse(
        dry: [Float], rendered: [Float], band: CombinedPathBand, sampleRate: Double
    ) -> (gain: Double, delay: Double?) {
        var gain = 0.0, delay = 0.0
        guard n60_anc_band_transfer(
            dry, rendered, UInt32(min(dry.count, rendered.count)), band.lowHz, band.highHz, sampleRate, &gain, &delay
        ) == N60_ANC_DESIGN_OK else { return (0, nil) }
        return (gain, delay.isNaN ? nil : delay)
    }
}
