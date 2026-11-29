import Foundation

/// E17 S2 (design note 7): the WAV convolution set. One folder per export:
/// `<rate>/<channel>.wav` when each output depends on one input, `<rate>/<input>_to_<output>.wav` (a matrix) when any
/// output mixes inputs, or one interleaved `<rate>/<input>.wav` per input on request; plus `README.txt` and `manifest.json`.
/// Pure: it builds an `ExportFileSet`; the headroom gain is baked in.
enum WAVSetWriter {
    enum LayoutChoice: String, CaseIterable, Sendable, Codable {
        /// Per channel when no output mixes inputs, otherwise the matrix.
        case automatic
        /// One interleaved file per input (its outputs as channels).
        case interleavedPerInput
    }

    enum ResolvedLayout: String, Sendable, Codable { case perChannel, matrix, interleavedPerInput }

    struct Options: Equatable, Sendable {
        var rates: [Double]
        var format: WAVFileWriter.SampleFormat = .float32
        var layout: LayoutChoice = .automatic
        var appVersion = "unknown"
        var extraNotes: [String] = []
    }

    struct Manifest: Codable, Equatable, Sendable {
        var app: String
        var layout: ResolvedLayout
        var format: String
        var liveRate: Double
        var rates: [Double]
        var inputs: [String]
        var outputs: [String]
        var gainDB: Double
        var latencyFramesAtLiveRate: Int
        var excludedStages: [String]
        var files: [String]
        var notes: [String]
        /// E17 S2b: present when the set renders static crossfeed, headphone or binaural stages.
        var staticRendering: ExportStaticRenderingInfo? = nil
    }

    enum WriteError: Error, Equatable {
        case noRates
        case resampleFailed(Double)
        case nothingToWrite
        /// G1: the HRTF set's licence does not allow the export (the reason names the set and the licence).
        case licenceRefused(String)
    }

    /// The layout the automatic choice picks: a matrix as soon as one output has two or more input paths.
    static func resolvedLayout(for set: ExportImpulseSet, choice: LayoutChoice) -> ResolvedLayout {
        if choice == .interleavedPerInput { return .interleavedPerInput }
        for o in 0..<set.outputCount {
            let feeding = (0..<set.inputCount).filter { !set.isSilent(input: $0, output: o) }
            if feeding.count > 1 { return .matrix }
        }
        return .perChannel
    }

    /// `set` is the live-rate render; `headroom` is baked into every file.
    static func build(set: ExportImpulseSet, plan: FilterExportPlan, headroom: ExportHeadroom, options: Options) throws -> (files: ExportFileSet, manifest: Manifest) {
        guard !options.rates.isEmpty else { throw WriteError.noRates }
        if let refusal = plan.licenceRefusal { throw WriteError.licenceRefused(refusal) }
        let scaled = headroom.applied(to: set)
        let layout = resolvedLayout(for: set, choice: options.layout)
        let inputNames = plan.staticContext.names(inputs: set.inputCount)
        let outputNames = ExportChannelNames.names(count: set.outputCount)
        var out = ExportFileSet()
        var written: [String] = []
        var notes = options.extraNotes + set.warnings
        let staticInfo = plan.staticRendering(set: set)
        if let info = staticInfo {
            notes.append("Static render at head orientation 0 degrees, no head tracking: \(info.stages.joined(separator: ", ")). \(info.filterCount) filters, \(set.inputCount) program channels to the ears.")
            if let name = info.hrtfSet { notes.append("HRTF set: \(name). Licence: \(info.hrtfLicence ?? "none recorded"). Keep the licence's attribution when you share these files.") }
        }
        let ratesSorted = options.rates

        for rate in ratesSorted {
            guard let converted = ExportRateConverter.convert(scaled, to: rate) else { throw WriteError.resampleFailed(rate) }
            if let note = ExportRateConverter.emptyAboveNote(from: set.sampleRate, to: rate) { notes.append("\(rateLabel(rate)): \(note)") }
            let folder = rateLabel(rate)
            func add(_ name: String, _ channels: [[Float]]) throws {
                let path = "\(folder)/\(name).wav"
                out.files[path] = try WAVFileWriter.data(channels: channels, sampleRate: Int(rate.rounded()), format: options.format)
                written.append(path)
            }
            switch layout {
            case .perChannel:
                for o in 0..<set.outputCount {
                    guard let i = (0..<set.inputCount).first(where: { !set.isSilent(input: $0, output: o) }) else { continue }
                    try add(outputNames[o], [converted.impulses[i][o]])
                }
            case .matrix:
                for i in 0..<set.inputCount {
                    for o in 0..<set.outputCount where !set.isSilent(input: i, output: o) {
                        try add("\(inputNames[i])_to_\(outputNames[o])", [converted.impulses[i][o]])
                    }
                }
            case .interleavedPerInput:
                for i in 0..<set.inputCount {
                    let live = (0..<set.outputCount).filter { !set.isSilent(input: i, output: $0) }
                    guard !live.isEmpty else { continue }
                    try add(inputNames[i], live.map { converted.impulses[i][$0] })
                    notes.append("\(inputNames[i]).wav channels: " + live.map { outputNames[$0] }.joined(separator: ", "))
                }
            }
        }
        guard !written.isEmpty else { throw WriteError.nothingToWrite }
        let silentOutputs = (0..<set.outputCount).filter { o in (0..<set.inputCount).allSatisfy { set.isSilent(input: $0, output: o) } }
        if !silentOutputs.isEmpty { notes.append("No signal reaches: " + silentOutputs.map { outputNames[$0] }.joined(separator: ", ") + " (no file written).") }

        let manifest = Manifest(
            app: options.appVersion, layout: layout, format: options.format == .float32 ? "float32" : "pcm24",
            liveRate: set.sampleRate, rates: ratesSorted, inputs: inputNames, outputs: outputNames, gainDB: headroom.gainDB,
            latencyFramesAtLiveRate: set.trimmedLatencyFrames, excludedStages: plan.exclusions.map { "\($0.name): \($0.reason)" },
            files: written.sorted(), notes: notes, staticRendering: staticInfo)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        out.files["manifest.json"] = try encoder.encode(manifest)
        out.files["README.txt"] = Data(readme(manifest).utf8)
        return (out, manifest)
    }

    static func rateLabel(_ rate: Double) -> String {
        rate.rounded() == rate ? String(Int(rate)) : String(format: "%.1f", rate)
    }

    private static func readme(_ m: Manifest) -> String {
        var lines = [
            "Notch Sixty filter export: WAV convolution set",
            "App: \(m.app)",
            "Layout: \(layoutText(m.layout))",
            "Format: \(m.format)",
            "Live rate: \(rateLabel(m.liveRate)) Hz. Sets written at: " + m.rates.map { rateLabel($0) }.joined(separator: ", ") + " Hz.",
            "Input order: " + m.inputs.joined(separator: ", "),
            "Output order: " + m.outputs.joined(separator: ", "),
            String(format: "Gain baked into every file: %.2f dB (peak response set to -0.5 dB).", m.gainDB),
            "Latency removed from every file alike: \(m.latencyFramesAtLiveRate) frames at the live rate (scale it to another rate; files at another rate also start with a short lead-in of band-limiting ring). Add it back to align with other paths.",
            "",
        ]
        if !m.excludedStages.isEmpty {
            lines.append("Not in this export:")
            lines += m.excludedStages.map { "  - " + $0 }
            lines.append("")
        }
        if !m.notes.isEmpty {
            lines.append("Notes:")
            lines += m.notes.map { "  - " + $0 }
            lines.append("")
        }
        lines.append("Files:")
        lines += m.files.map { "  " + $0 }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func layoutText(_ l: ResolvedLayout) -> String {
        switch l {
        case .perChannel: return "one file per output channel (<rate>/<channel>.wav)"
        case .matrix: return "matrix, one file per input-to-output path (<rate>/<input>_to_<output>.wav)"
        case .interleavedPerInput: return "one interleaved file per input (<rate>/<input>.wav, outputs as channels)"
        }
    }
}
