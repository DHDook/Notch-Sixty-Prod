import Foundation

/// E17 S8 (behind `e17.export`): a correction as a CamillaDSP configuration, or as biquad lists plus FIR impulse files.
/// Pure: it builds an `ExportFileSet` from the same impulse set the other exporters read (design note 1), so a lane is
/// described the way `APOExportWriter` describes it (`laneChain`, `scaledCopyWeights`; this writer is an extension of that
/// model, not a second one):
/// - **Parametric** when the chain on a lane is only gain, polarity, parametric EQ and delay and the output has just its
///   own input: biquads (designed at the file rate by the core, `MiniDSPWriter.design`) plus gain and delay.
/// - **FIR** otherwise (crossovers, bass management, routing, mid/side, FIR, room correction): the rendered path as one
///   mono WAV, and a mixer (CamillaDSP) or a weights line (biquad list) when an output is fed by several inputs.
///   An output whose input paths are filtered differently is refused, with a pointer to the WAV set.
/// Bass management and mid/side are never written as sections here (they would need routing the target formats do not have
/// for the biquad list), so they take the FIR form, which is exact.
enum CorrectionInterchangeWriter {
    enum Kind: Equatable, Sendable {
        /// `camilladsp.yml`, `ir/<channel>.wav` for FIR lanes.
        case camillaDSP
        /// `biquads/<channel>.txt` for parametric lanes, `fir/<channel>.wav` for FIR lanes, `NotchSixty-correction.txt`.
        case biquadsAndFIR
    }

    struct Options: Equatable, Sendable {
        var kind: Kind
        var rate: Double
        var format: WAVFileWriter.SampleFormat = .float32
        var appVersion = "unknown"
    }

    enum ExportError: Error, Equatable {
        case refused([String])
        case resampleFailed(Double)
        case nothingToWrite
        case licenceRefused(String)
        /// A band the core cannot design at this rate (frequency at or above Nyquist, for example).
        case designFailed(String)
    }

    struct Result: Equatable, Sendable {
        var files: ExportFileSet
        var parametricChannels: [String]
        var firChannels: [String]
        var notes: [String]
    }

    static let camillaFile = "camilladsp.yml"
    static let summaryFile = "NotchSixty-correction.txt"

    /// One FIR lane: the mono path at the file rate and the frames of delay to add back ahead of it.
    private struct FIRLane {
        var samples: [Float]
        var delayFrames: Int
    }

    static func build(set: ExportImpulseSet, plan: FilterExportPlan, headroom: ExportHeadroom, options: Options) throws -> Result {
        if let refusal = plan.licenceRefusal { throw ExportError.licenceRefused(refusal) }
        let names = ExportChannelNames.names(count: set.outputCount)
        let inNames = plan.staticContext.names(inputs: set.inputCount)
        let spec = plan.renderSpec
        var notes: [String] = []
        var refusals: [String] = []
        var parametric: [Int: APOExportWriter.LaneChain] = [:]
        var fir: [Int: FIRLane] = [:]
        /// Output -> weighted inputs, for every output fed other than by itself alone.
        var mix: [Int: [(input: Int, weight: Double)]] = [:]
        let ratesNote = abs(options.rate - set.sampleRate) > 0.5

        for o in 0..<set.outputCount {
            let feeding = (0..<set.inputCount).filter { !set.isSilent(input: $0, output: o) }
            guard let reference = feeding.first else {
                notes.append("No signal reaches \(names[o]); it is left out.")
                continue
            }
            if feeding == [o], let chain = APOExportWriter.laneChain(spec: spec, lane: o) {
                parametric[o] = chain
                continue
            }
            let (weights, mismatched) = APOExportWriter.scaledCopyWeights(set: set, output: o, feeding: feeding, inputNames: inNames)
            if !mismatched.isEmpty {
                refusals.append("\(names[o]) receives \(inNames[reference]) and \(mismatched.joined(separator: ", ")) through different filters; this target cannot express that. Use the WAV set.")
                continue
            }
            var single = ExportImpulseSet(sampleRate: set.sampleRate, inputCount: 1, outputCount: 1, frames: set.frames,
                                          impulses: [[set.impulses[reference][o]]], trimmedLatencyFrames: set.trimmedLatencyFrames,
                                          silentPaths: [], warnings: [], ranOnMainThread: false)
            if ratesNote {
                guard let converted = ExportRateConverter.convert(single, to: options.rate) else { throw ExportError.resampleFailed(options.rate) }
                single = converted
            }
            fir[o] = FIRLane(samples: single.impulses[0][0], delayFrames: max(0, single.trimmedLatencyFrames))
            if weights.count > 1 || reference != o { mix[o] = weights.map { (input: $0.0, weight: $0.1) } }
        }
        guard refusals.isEmpty else { throw ExportError.refused(refusals) }
        guard !parametric.isEmpty || !fir.isEmpty else { throw ExportError.nothingToWrite }

        // Designed sections per parametric lane, at the file rate.
        var sections: [Int: [MiniDSPWriter.Section]] = [:]
        for (o, chain) in parametric {
            var list: [MiniDSPWriter.Section] = []
            for band in chain.bands {
                guard let s = MiniDSPWriter.design(band, rate: options.rate) else {
                    throw ExportError.designFailed("\(names[o]): \(band.type) at \(Int(band.frequencyHz.rounded())) Hz cannot be designed at \(Int(options.rate.rounded())) Hz.")
                }
                list.append(s)
            }
            sections[o] = list
        }
        if ratesNote, let note = ExportRateConverter.emptyAboveNote(from: set.sampleRate, to: options.rate), !fir.isEmpty { notes.append(note) }

        var files = ExportFileSet()
        let firFolder = options.kind == .camillaDSP ? "ir" : "fir"
        for o in fir.keys.sorted() {
            files.files["\(firFolder)/\(names[o]).wav"] = try WAVFileWriter.data(
                channels: [fir[o]!.samples], sampleRate: Int(options.rate.rounded()), format: options.format)
        }
        let context = Context(set: set, names: names, inNames: inNames, parametric: parametric, sections: sections, fir: fir,
                              mix: mix, headroom: headroom, options: options, firFolder: firFolder)
        switch options.kind {
        case .camillaDSP:
            files.files[camillaFile] = Data(camilla(context, notes: &notes).utf8)
        case .biquadsAndFIR:
            for o in parametric.keys.sorted() {
                files.files["biquads/\(names[o]).txt"] = Data(biquadFile(context, output: o).utf8)
            }
            files.files[summaryFile] = Data(summary(context, notes: &notes).utf8)
        }
        return Result(files: files, parametricChannels: parametric.keys.sorted().map { names[$0] },
                      firChannels: fir.keys.sorted().map { names[$0] }, notes: notes)
    }

    private struct Context {
        var set: ExportImpulseSet
        var names: [String]
        var inNames: [String]
        var parametric: [Int: APOExportWriter.LaneChain]
        var sections: [Int: [MiniDSPWriter.Section]]
        var fir: [Int: FIRLane]
        var mix: [Int: [(input: Int, weight: Double)]]
        var headroom: ExportHeadroom
        var options: Options
        var firFolder: String
        /// A delay in frames at the render rate, in frames at the file rate.
        func delay(_ frames: Int) -> Int { Int((Double(frames) * options.rate / set.sampleRate).rounded()) }
    }

    private static func num(_ v: Double) -> String { String(format: "%.9g", v) }

    // MARK: CamillaDSP

    /// CamillaDSP's filter names for the core's section types (public CamillaDSP documentation, Biquad filters).
    static func camillaType(_ type: EQFilterType) -> String? {
        switch type {
        case .peaking: return "Peaking"
        case .lowShelf: return "Lowshelf"
        case .highShelf: return "Highshelf"
        case .lowPass: return "Lowpass"
        case .highPass: return "Highpass"
        case .notch: return "Notch"
        case .allPass: return "Allpass"
        case .bandPass: return "Bandpass"
        default: return nil
        }
    }

    private static func camilla(_ c: Context, notes: inout [String]) -> String {
        let rate = Int(c.options.rate.rounded())
        var lines = [
            "---",
            "title: \"Notch Sixty correction export\"",
            "description: \"Made by Notch Sixty \(c.options.appVersion) at \(String(format: "%.1f", c.set.sampleRate / 1_000)) kHz. Set the capture and playback devices before use.\"",
            "devices:",
            "  samplerate: \(rate)",
            "  chunksize: 1024",
            "  capture:",
            "    type: CoreAudio",
            "    channels: \(c.set.inputCount)",
            "    device: \"CHANGE_ME_CAPTURE\"",
            "  playback:",
            "    type: CoreAudio",
            "    channels: \(c.set.outputCount)",
            "    device: \"CHANGE_ME_PLAYBACK\"",
        ]
        let needsMixer = !c.mix.isEmpty || c.set.inputCount != c.set.outputCount
        if needsMixer {
            lines += ["mixers:", "  route:", "    channels:", "      in: \(c.set.inputCount)", "      out: \(c.set.outputCount)", "    mapping:"]
            for o in 0..<c.set.outputCount {
                lines.append("      - dest: \(o)")
                lines.append("        sources:")
                let sources: [(input: Int, weight: Double)]
                if let m = c.mix[o] { sources = m } else if c.parametric[o] != nil || c.fir[o] != nil, o < c.set.inputCount { sources = [(o, 1)] } else { sources = [] }
                if sources.isEmpty {
                    lines += ["          - channel: 0", "            gain: 0", "            mute: true"]
                }
                for s in sources {
                    lines += ["          - channel: \(s.input)", "            gain: \(num(abs(s.weight)))", "            scale: linear"]
                    if s.weight < 0 { lines.append("            inverted: true") }
                }
            }
        }
        var filterLines: [String] = []
        var pipeline: [String] = []
        if needsMixer { pipeline += ["  - type: Mixer", "    name: route"] }
        for o in 0..<c.set.outputCount {
            var chainNames: [String] = []
            let tag = c.names[o].lowercased()
            func gain(_ db: Double, inverted: Bool) {
                guard abs(db) > 0.005 || inverted else { return }
                let name = "\(tag)_gain"
                filterLines += ["  \(name):", "    type: Gain", "    parameters:", "      gain: \(num(db))", "      scale: dB", "      inverted: \(inverted)"]
                chainNames.append(name)
            }
            func delay(_ frames: Int) {
                guard frames > 0 else { return }
                let name = "\(tag)_delay"
                filterLines += ["  \(name):", "    type: Delay", "    parameters:", "      delay: \(frames)", "      unit: samples"]
                chainNames.append(name)
            }
            if let chain = c.parametric[o] {
                gain(chain.gainDB + c.headroom.gainDB, inverted: chain.inverted)
                delay(c.delay(chain.delayFrames))
                for (k, band) in chain.bands.enumerated() {
                    guard var type = camillaType(band.type) else { continue }
                    // E33 G119: CamillaDSP names its first-order filters with an "FO" suffix; they take no Q.
                    let firstOrder = band.type.supportsSlope && band.slope == .db6
                    if firstOrder { type += "FO" }
                    let name = "\(tag)_eq\(k + 1)"
                    filterLines += ["  \(name):", "    type: Biquad", "    parameters:", "      type: \(type)", "      freq: \(num(band.frequencyHz))"]
                    if [.peaking, .lowShelf, .highShelf].contains(band.type) { filterLines.append("      gain: \(num(band.gainDB))") }
                    if !firstOrder { filterLines.append("      q: \(num(band.q))") }
                    chainNames.append(name)
                }
            } else if let lane = c.fir[o] {
                gain(c.headroom.gainDB, inverted: false)
                delay(lane.delayFrames)
                let name = "\(tag)_fir"
                filterLines += ["  \(name):", "    type: Conv", "    parameters:", "      type: Wav", "      filename: \"\(c.firFolder)/\(c.names[o]).wav\"", "      channel: 0"]
                chainNames.append(name)
            }
            guard !chainNames.isEmpty else { continue }
            pipeline += ["  - type: Filter", "    channels: [\(o)]", "    names:"] + chainNames.map { "      - \($0)" }
        }
        lines.append("filters:")
        lines += filterLines.isEmpty ? ["  {}"] : filterLines
        lines.append("pipeline:")
        lines += pipeline
        if !c.fir.isEmpty {
            notes.append("FIR files are \(rate) Hz and CamillaDSP does not resample them; run the configuration at \(rate) Hz.")
        }
        notes.append("The capture and playback devices are written as CHANGE_ME_CAPTURE and CHANGE_ME_PLAYBACK; Notch Sixty's capture route is not a CamillaDSP device name.")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Biquad list and FIR files

    /// One channel's biquads, a section per line: `b0 b1 b2 a1 a2` with a0 = 1 and
    /// y[n] = b0 x[n] + b1 x[n-1] + b2 x[n-2] - a1 y[n-1] - a2 y[n-2]. Gain, polarity and delay come first as comments.
    private static func biquadFile(_ c: Context, output o: Int) -> String {
        let chain = c.parametric[o]!
        let rate = c.options.rate
        var lines = [
            "# Notch Sixty biquad list, channel \(c.names[o]), designed for \(Int(rate.rounded())) Hz.",
            "# Columns: b0 b1 b2 a1 a2 (a0 = 1). y[n] = b0 x[n] + b1 x[n-1] + b2 x[n-2] - a1 y[n-1] - a2 y[n-2].",
            String(format: "# Gain: %.4f dB%@", chain.gainDB + c.headroom.gainDB, chain.inverted ? ", polarity inverted" : ""),
            "# Delay: \(c.delay(chain.delayFrames)) samples",
        ]
        for (band, s) in zip(chain.bands, c.sections[o] ?? []) {
            lines.append("# \(band.type) Fc \(num(band.frequencyHz)) Hz Gain \(num(band.gainDB)) dB Q \(num(band.q))")
            lines.append([s.b0, s.b1, s.b2, s.a1, s.a2].map { String(format: "%.15g", $0) }.joined(separator: " "))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func summary(_ c: Context, notes: inout [String]) -> String {
        let rate = Int(c.options.rate.rounded())
        var lines = ["# Notch Sixty correction export (\(c.options.appVersion)), \(rate) Hz.",
                     String(format: "# Common headroom gain: %.4f dB (FIR files are not scaled by it; apply it once).", c.headroom.gainDB)]
        for o in 0..<c.set.outputCount {
            var line = "\(c.names[o]):"
            if let m = c.mix[o] {
                line += " input = " + m.map { String(format: "%.6g*%@", $0.weight, c.inNames[$0.input]) }.joined(separator: " + ") + ";"
            }
            if c.parametric[o] != nil { line += " biquads/\(c.names[o]).txt" }
            if let lane = c.fir[o] {
                line += " \(c.firFolder)/\(c.names[o]).wav"
                if lane.delayFrames > 0 { line += ", delay \(lane.delayFrames) samples before the file" }
            }
            if c.parametric[o] == nil, c.fir[o] == nil { line += " no signal" }
            lines.append(line)
        }
        if !c.fir.isEmpty { notes.append("FIR files are \(rate) Hz; use them at that rate.") }
        return lines.joined(separator: "\n") + "\n"
    }
}
