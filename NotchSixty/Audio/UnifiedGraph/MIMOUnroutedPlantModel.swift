import Foundation

// E19 S8 remainder (G33, G34): the unrouted treatment's plant model, built from the published graph configuration.
//
// - Downstream chain (design note 2): the linear stages after the MIMO stage of one lane, as taps at the graph rate: the
//   speaker-feed gain and polarity, the output trim, the lane delay (including the calibration delay and a sub's delay) and,
//   on a two-lane graph, the room correction and speaker-IR convolvers. The measured plant is the raw per-output capture
//   convolved with this chain.
// - Upstream feeds: the programme's small-signal response from the graph input to each lane at the stage, rendered offline
//   from the same configuration with the downstream terms reset. Bass management, crossovers and EQ make the feeds unequal,
//   so the prediction uses them instead of one equal feed on every source.
// - Arrival onset (G6): the first sample of a plant that reaches a fraction of its peak.
// - Default support (G34): from the capture's -10 dB point.
//
// Control plane only: allocates and renders offline (about 0.5 s of audio), so it runs off the main actor. Never on an audio
// callback; it publishes, stages and arms nothing.
enum MIMOUnroutedPlantModel {
    /// Fraction of a plant's peak that marks the direct arrival (-20 dB).
    static let onsetFraction: Float = 0.1
    static let feedSeconds = 0.5
    static let impulseAmplitude: Float = 0.05

    // MARK: Downstream chain

    /// The linear chain of graph lane `lane` (program lanes first, then subs) after the MIMO stage. Always at least one tap.
    static func downstreamChain(of configuration: UnifiedGraphConfiguration, lane: Int) -> [Float] {
        let rate = configuration.sampleRate
        var gain: Float = 1
        var delay = 0.0
        if lane < configuration.lanes.count {
            let spec = configuration.lanes[lane]
            gain = spec.outputGain
            if spec.polarityInverted { gain = -gain }
            let base = spec.fractionalDelayFrames
                ?? (spec.delayMilliseconds * 0.001 * rate).rounded() + Double(spec.delayFrames)
            delay = base + spec.calibrationDelayFrames
        } else if let subs = configuration.bassManagement?.subwoofers, lane - configuration.lanes.count < subs.count {
            delay = (subs[lane - configuration.lanes.count].delayMilliseconds * 0.001 * rate).rounded()
        }
        gain *= configuration.outputProtection?.trimGain(lane: lane) ?? 1
        var chain = fractionalDelay(delay, gain: gain)
        if lane < 2, configuration.lanes.count == 2 {
            for program in [configuration.stereoStages.roomFIR, configuration.stereoStages.speakerIR] {
                guard let program else { continue }
                let taps = lane == 1 ? (program.right ?? program.left) : program.left
                if !taps.isEmpty { chain = convolve(chain, taps) }
            }
        }
        return chain
    }

    /// A delay of `frames` (linear interpolation of the fraction) with a gain. The taps are designed in libn60core
    /// (`n60_mimo_fractional_delay_taps`, mimo v5 append-only, E21 S15 part 3q). A delay of 2^63 frames or more cannot be
    /// sized and gives one zero tap (unreachable: lane delays are seconds; the old Swift trapped there).
    static func fractionalDelay(_ frames: Double, gain: Float) -> [Float] {
        let count = n60_mimo_fractional_delay_taps(frames, gain, nil, 0)
        guard count > 0, count <= UInt64(Int.max) else { return [0] }
        var taps = [Float](repeating: 0, count: Int(count))
        _ = taps.withUnsafeMutableBufferPointer { n60_mimo_fractional_delay_taps(frames, gain, $0.baseAddress, count) }
        return taps
    }

    /// A rendered response divided by the probe impulse amplitude, in libn60core (`n60_mimo_divide`, mimo v5 append-only; a true
    /// float division per sample, bit-identical to the Swift it replaces).
    static func unscaled(_ response: [Float], by amplitude: Float) -> [Float] {
        var out = [Float](repeating: 0, count: response.count)
        response.withUnsafeBufferPointer { input in
            out.withUnsafeMutableBufferPointer { n60_mimo_divide(input.baseAddress, UInt64(input.count), amplitude, $0.baseAddress) }
        }
        return out
    }

    /// Full linear convolution in libn60core (`n60_measure_convolve`: direct when the shorter input has at most 32 samples,
    /// else by FFT; E21 S14 part 2, G78, and S15 part 3m).
    static func convolve(_ a: [Float], _ b: [Float]) -> [Float] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        return MeasurementCore.convolve(a, b)
    }

    // MARK: Upstream feeds

    /// The configuration with every term downstream of the MIMO stage reset, so a render shows the feed at the stage.
    static func upstreamConfiguration(of configuration: UnifiedGraphConfiguration) -> UnifiedGraphConfiguration {
        var up = configuration
        up.mimo = nil
        // E19 G46: a routed graph's feed at the stage is on the source lanes, before ROUTE, so a render stops there.
        up.routing = nil
        up.stereoStages.roomFIR = nil
        up.stereoStages.speakerIR = nil
        up.outputProtection = nil
        for index in up.lanes.indices {
            up.lanes[index].outputGain = 1
            up.lanes[index].polarityInverted = false
            up.lanes[index].delayMilliseconds = 0
            up.lanes[index].delayFrames = 0
            up.lanes[index].fractionalDelayFrames = nil
            up.lanes[index].calibrationDelayFrames = 0
        }
        if var bass = up.bassManagement {
            for index in bass.subwoofers.indices { bass.subwoofers[index].delayMilliseconds = 0 }
            up.bassManagement = bass
        }
        return up
    }

    /// The programme feed at the stage of each of `lanes`: a unit impulse on every graph input rendered through the upstream
    /// configuration. Offline; throws when the graph cannot be built.
    static func upstreamFeeds(of configuration: UnifiedGraphConfiguration, lanes: [Int]) throws -> [[Float]] {
        let up = upstreamConfiguration(of: configuration)
        let host = try UnifiedGraphHost(spec: try up.makeSpec())
        defer { host.release() }
        let block = 512
        let frames = (Int(feedSeconds * up.sampleRate) + block - 1) / block * block
        var out = [[Float]](repeating: [], count: Int(host.outputChannels))
        var position = 0
        while position < frames {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(host.inputChannels))
            if position == 0 { for channel in 0..<input.count { input[channel][0] = impulseAmplitude } }
            let rendered = try host.processOffline(input: input, frames: block)
            for lane in 0..<rendered.count { out[lane] += rendered[lane] }
            position += block
        }
        return lanes.map { lane in
            guard lane < out.count else { return [0] }
            return trimmed(unscaled(out[lane], by: impulseAmplitude))
        }
    }

    /// Drops the silent tail; keeps at least one sample.
    static func trimmed(_ response: [Float]) -> [Float] {
        let length = Int(n60_mimo_trimmed_length(response, UInt64(response.count), 1e-6))
        return length == 0 ? [0] : Array(response[..<length])
    }

    // MARK: Arrival and support

    /// Onset of the direct sound in seconds (G6): the first sample at or above `onsetFraction` of the peak. nil for silence.
    static func arrivalSeconds(of plant: [Float], sampleRate: Double) -> Double? {
        var index: UInt64 = 0
        guard n60_mimo_arrival_index(plant, UInt64(plant.count), onsetFraction, &index) == 1 else { return nil }
        return Double(index) / sampleRate
    }

    /// Default support (G34): the low edge from the median -10 dB point of the seat captures (15 Hz when none falls that far),
    /// the high edge the planner's 150 Hz.
    static func defaultSupportHz(captures: [[Float]], sampleRate: Double) -> ClosedRange<Double> {
        let window = MIMORoutedTreatmentPlanner.defaultSupportHz
        let points = captures.map { MIMORoutedTreatmentPlanner.minusTenDBPoint(of: $0, sampleRate: sampleRate) }
        guard !points.isEmpty else { return window }
        let low = min(max(n60_mimo_upper_median(points, UInt64(points.count)), window.lowerBound), 60)
        return low...window.upperBound
    }
}
