import Foundation

/// E17 S2 (design note 8): the Equalizer APO export. A folder with `NotchSixty.txt` (included from APO's `config.txt`) and an
/// `ir/` folder. Pure: it builds an `ExportFileSet`.
///
/// Each output is written one of two ways:
/// - **Parametric** when the chain on its lane is only input gain, output gain (with polarity), parametric EQ and delay and
///   the output has just its own input: `Preamp:`, the filter lines from the shared `EqualizerAPOCodec` (E33 S2, never a
///   second writer), `Delay:`.
/// - **Convolution** otherwise (FIR, room correction, crossovers, bass management, routing, mid/side): `Convolution:` of the
///   rendered path. Bass management and routing become one `Copy:` line; an output fed by several inputs is written only
///   when every input path has the same shape (a scaled copy of the first), as `Copy: SUB=1*L+0.5*R` and one IR.
///   An output whose input paths are filtered differently is refused, and the message points to the WAV set.
/// "Convolution only" writes every output that way and no parametric lines. The headroom gain is a global `Preamp:`.
enum APOExportWriter {
    struct Options: Equatable, Sendable {
        var convolutionOnly = false
        var rate: Double
        var format: WAVFileWriter.SampleFormat = .float32
        var appVersion = "unknown"
    }

    enum ExportError: Error, Equatable {
        /// Outputs APO cannot carry (paths filtered differently); each entry names the output and why.
        case refused([String])
        case resampleFailed(Double)
        case nothingToWrite
    }

    struct Result: Equatable, Sendable {
        var files: ExportFileSet
        var parametricChannels: [String]
        var convolutionChannels: [String]
        var notes: [String]
    }

    static let mainFile = "NotchSixty.txt"

    /// One lane's parametric description.
    struct LaneChain: Equatable {
        var bands: [EQBand] = []
        var gainDB = 0.0
        var inverted = false
        var delayFrames = 0
    }

    static func build(set: ExportImpulseSet, plan: FilterExportPlan, headroom: ExportHeadroom, options: Options) throws -> Result {
        let names = ExportChannelNames.names(count: set.outputCount)
        let inNames = ExportChannelNames.names(count: set.inputCount)
        var refusals: [String] = []
        var parametric: [Int: LaneChain] = [:]
        var convolution: [Int: (input: Int, h: [Float])] = [:]
        var copies: [Int: [(input: Int, weight: Double)]] = [:]
        var notes: [String] = []
        let spec = plan.renderSpec

        for o in 0..<set.outputCount {
            let feeding = (0..<set.inputCount).filter { !set.isSilent(input: $0, output: o) }
            guard let reference = feeding.first else { notes.append("No signal reaches \(names[o]); it is left out."); continue }
            if !options.convolutionOnly, feeding == [o], let chain = laneChain(spec: spec, lane: o) {
                parametric[o] = chain
                continue
            }
            // Same-shape check: every other input path must be a scaled copy of the reference path.
            let href = set.impulses[reference][o]
            let refEnergy = href.reduce(0.0) { $0 + Double($1) * Double($1) }
            var weights: [(Int, Double)] = [(reference, 1)]
            var mismatched: [String] = []
            for j in feeding.dropFirst() {
                let h = set.impulses[j][o]
                var dot = 0.0, energy = 0.0
                for n in 0..<h.count { dot += Double(h[n]) * Double(href[n]); energy += Double(h[n]) * Double(h[n]) }
                let k = refEnergy > 0 ? dot / refEnergy : 0
                var residual = 0.0
                for n in 0..<h.count { let d = Double(h[n]) - k * Double(href[n]); residual += d * d }
                if energy > 0, residual / energy > 1e-6 { mismatched.append(inNames[j]) } else { weights.append((j, k)) }
            }
            if !mismatched.isEmpty {
                refusals.append("\(names[o]) receives \(inNames[reference]) and \(mismatched.joined(separator: ", ")) through different filters; Equalizer APO cannot express that. Use the WAV set.")
                continue
            }
            convolution[o] = (reference, href)
            if weights.count > 1 || reference != o { copies[o] = weights.map { (input: $0.0, weight: $0.1) } }
        }
        guard refusals.isEmpty else { throw ExportError.refused(refusals) }
        guard !parametric.isEmpty || !convolution.isEmpty else { throw ExportError.nothingToWrite }

        var files = ExportFileSet()
        var lines = ["# Notch Sixty filter export (\(options.appVersion)). Add: Include: NotchSixty.txt to Equalizer APO's config.txt."]
        lines.append(String(format: "# Made at %.1f kHz. Parametric filters are redesigned by Equalizer APO at the playback rate.", set.sampleRate / 1_000))
        if abs(headroom.gainDB) > 0.005 { lines.append(String(format: "Preamp: %.4f dB", headroom.gainDB)) }

        // Routing, bass-management sums and polarity: one simultaneous Copy line.
        var assignments: [String] = []
        for o in 0..<set.outputCount {
            if let sources = copies[o] {
                assignments.append("\(names[o])=" + sources.map { String(format: "%.6g*%@", $0.weight, inNames[$0.input]) }.joined(separator: "+"))
            } else if let chain = parametric[o], chain.inverted {
                assignments.append("\(names[o])=-1*\(names[o])")
            }
        }
        if !assignments.isEmpty { lines.append("Copy: " + assignments.joined(separator: " ")) }

        let ratesNote = abs(options.rate - set.sampleRate) > 0.5
        for o in 0..<set.outputCount {
            if let chain = parametric[o] {
                lines.append("")
                lines.append("Channel: \(names[o])")
                if abs(chain.gainDB) > 0.005 { lines.append(String(format: "Preamp: %.4f dB", chain.gainDB)) }
                let written = EqualizerAPOCodec.write(bands: chain.bands)
                notes += written.issues
                lines += written.text.split(separator: "\n").map(String.init)
                if chain.delayFrames > 0 { lines.append(String(format: "Delay: %.5f ms", Double(chain.delayFrames) / set.sampleRate * 1_000)) }
            } else if let conv = convolution[o] {
                lines.append("")
                lines.append("Channel: \(names[o])")
                // The render removed the leading latency from every path alike; restore it here so relative delays survive.
                var single = ExportImpulseSet(sampleRate: set.sampleRate, inputCount: 1, outputCount: 1, frames: set.frames,
                                              impulses: [[conv.h]], trimmedLatencyFrames: set.trimmedLatencyFrames,
                                              silentPaths: [], warnings: [], ranOnMainThread: false)
                if ratesNote {
                    guard let converted = ExportRateConverter.convert(single, to: options.rate) else { throw ExportError.resampleFailed(options.rate) }
                    single = converted
                }
                // After a rate change the files carry lead-in frames, so the delay to add back can be smaller (never negative).
                if single.trimmedLatencyFrames > 0 {
                    lines.append(String(format: "Delay: %.5f ms", Double(single.trimmedLatencyFrames) / options.rate * 1_000))
                }
                let path = "ir/\(names[o]).wav"
                files.files[path] = try WAVFileWriter.data(channels: [single.impulses[0][0]], sampleRate: Int(options.rate.rounded()), format: options.format)
                lines.append("Convolution: ir/\(names[o]).wav")
            }
        }
        if ratesNote, let note = ExportRateConverter.emptyAboveNote(from: set.sampleRate, to: options.rate) { notes.append(note) }
        if !convolution.isEmpty {
            notes.append("Convolution files are \(Int(options.rate.rounded())) Hz; Equalizer APO resamples them to the playback rate.")
        }
        for n in notes where !n.isEmpty { lines.append("# " + n) }
        files.files[mainFile] = Data((lines.joined(separator: "\n") + "\n").utf8)
        return Result(
            files: files, parametricChannels: parametric.keys.sorted().map { names[$0] },
            convolutionChannels: convolution.keys.sorted().map { names[$0] }, notes: notes)
    }

    // MARK: Parametric lane model

    /// The lane's chain when every rendered stage touching it is gain, parametric EQ or delay; nil otherwise.
    static func laneChain(spec: UnifiedGraphSpec, lane: Int) -> LaneChain? {
        var chain = LaneChain()
        var linearGain = 1.0
        for stage in spec.stages {
            let touches = applies(stage, lane: lane)
            switch stage.kind {
            case N60_STAGE_GAIN.rawValue, N60_STAGE_OUTPUT_GAIN.rawValue:
                guard touches else { continue }
                guard let g = stage.params.first else { return nil }
                linearGain *= Double(g)
            case N60_STAGE_PEQ.rawValue:
                guard touches else { continue }
                guard stage.params.count % 4 == 0 else { return nil }
                for s in stride(from: 0, to: stage.params.count, by: 4) {
                    guard let band = band(type: stage.params[s], hz: stage.params[s + 1], gainDB: stage.params[s + 2], q: stage.params[s + 3]) else { return nil }
                    chain.bands.append(band)
                }
            case N60_STAGE_DELAY.rawValue, N60_STAGE_LANE_DELAY.rawValue:
                guard touches else { continue }
                chain.delayFrames += Int(stage.params.first ?? 0)
            default:
                // Any other stage that can reach this lane, or that mixes lanes, takes the lane out of the parametric form.
                let mixing: Set<UInt32> = [N60_STAGE_BASS_MGMT.rawValue, N60_STAGE_STEREO_CROSSOVER.rawValue, N60_STAGE_ROUTE.rawValue,
                                           N60_STAGE_MS_ENCODE.rawValue, N60_STAGE_MS_DECODE.rawValue]
                if touches || mixing.contains(stage.kind) || stage.laneB == UInt32(lane) { return nil }
            }
        }
        guard linearGain != 0, linearGain.isFinite else { return nil }
        chain.inverted = linearGain < 0
        chain.gainDB = 20 * log10(abs(linearGain))
        return chain
    }

    static func applies(_ stage: UnifiedGraphStageSpec, lane: Int) -> Bool {
        if stage.laneMask != 0 { return lane < 64 && (stage.laneMask >> UInt64(lane)) & 1 == 1 }
        return stage.laneA == N60_LANE_ALL || stage.laneA == UInt32(lane)
    }

    /// The core's PEQ section types 0 to 7 as an `EQBand`; the prepared and constant-Q types are not parametric.
    static func band(type: Float, hz: Float, gainDB: Float, q: Float) -> EQBand? {
        let filter: EQFilterType
        switch Int(type) {
        case 0: filter = .peaking
        case 1: filter = .lowShelf
        case 2: filter = .highShelf
        case 3: filter = .lowPass
        case 4: filter = .highPass
        case 5: filter = .notch
        case 6: filter = .allPass
        case 7: filter = .bandPass
        default: return nil
        }
        guard Float(Int(type)) == type else { return nil }
        let gains: Set<EQFilterType> = [.peaking, .lowShelf, .highShelf]
        return EQBand(enabled: true, type: filter, frequencyHz: Double(hz), gainDB: gains.contains(filter) ? Double(gainDB) : 0, q: Double(q))
    }
}
