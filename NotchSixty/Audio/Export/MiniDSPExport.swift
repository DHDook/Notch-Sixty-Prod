import Foundation

/// E17 S3 (design note 9, Q2, Q3): what a miniDSP model can hold. Static data; the writer never guesses a limit.
///
/// Figures come from miniDSP's manuals as found through public search (the miniDSP site itself refused automated reads,
/// G15); `unverified` lists what no source confirmed for that model. The sheet and `settings.txt` print it, and
/// `limitsChecked` is true only when the list is empty. The coefficient range is unverified for every model (no manual
/// states one; manual examples have a1 near +/-2 and a2 near +/-1), so the check uses a generous limit of 8.
struct MiniDSPDeviceProfile: Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    /// The processing rate the files are designed at (every Q2 model's default is 96 kHz).
    var sampleRate: Double
    /// Biquads available on each output channel (the file import loads at most the first 10).
    var biquadsPerChannel: Int
    /// FIR taps on each output channel; 0 when the model has no output FIR (Flex Eight's FIR is on its inputs).
    var firTaps: Int
    /// A biquad coefficient must satisfy |c| < this (unverified, see above).
    var coefficientLimit: Double
    /// What no public source confirmed for this model.
    var unverified: [String]
    var limitsChecked: Bool { unverified.isEmpty }

    static let coefficientRangeNote = "the coefficient range (no manual states one)"

    static let all: [MiniDSPDeviceProfile] = [
        // 2x4 HD: 96 kHz; 10 biquads per input and 18 per output (one third-party source); 4096 FIR taps in total, 6 to 2048 per output.
        MiniDSPDeviceProfile(id: "2x4hd", name: "miniDSP 2x4 HD", sampleRate: 96_000, biquadsPerChannel: 18, firTaps: 2_048,
                             coefficientLimit: 8,
                             unverified: [coefficientRangeNote, "the 18 biquads per output (one third-party source)", "the FIR text layout"]),
        // Flex: not covered by the sources found; the 2x4 family's figures are not assumed.
        MiniDSPDeviceProfile(id: "flex", name: "miniDSP Flex", sampleRate: 96_000, biquadsPerChannel: 10, firTaps: 0,
                             coefficientLimit: 8,
                             unverified: [coefficientRangeNote, "the biquad count and FIR support of the Flex"]),
        // Flex Eight: 96 kHz (48 kHz with Dirac Live only); 8 biquads per output in the crossover block; FIR 2 x 2048 on the inputs only.
        MiniDSPDeviceProfile(id: "flexeight", name: "miniDSP Flex Eight", sampleRate: 96_000, biquadsPerChannel: 8, firTaps: 0,
                             coefficientLimit: 8,
                             unverified: [coefficientRangeNote, "the input biquad count", "the FIR file format (its FIR is on the inputs and is not written)"]),
        MiniDSPDeviceProfile(id: "shd", name: "miniDSP SHD", sampleRate: 96_000, biquadsPerChannel: 10, firTaps: 0,
                             coefficientLimit: 8,
                             unverified: [coefficientRangeNote, "the SHD's advanced biquad count", "its FIR taps and file format"]),
    ]

    var cautionText: String? {
        unverified.isEmpty ? nil : "Not confirmed for \(name): " + unverified.joined(separator: "; ") + "."
    }
}

/// E17 S3: the miniDSP writer. Per output channel, either a biquad file (the chain is gain, parametric EQ, crossovers and
/// delay) or a FIR file (anything else that one input feeds), at the device's rate. Coefficients come from the core's
/// `n60_export_peq_biquad`, so they are the ones the live PEQ stage runs at that rate. Gain, polarity, delay and routing are
/// hand entries in `settings.txt`.
///
/// miniDSP's "advanced biquad" text carries a1 and a2 with the opposite sign to the graph's convention
/// (y = b.x - a1 y1 - a2 y2); the writer flips them. Blocks are `biquadN,` then `b0=` to `a2=`, each line ending in a
/// comma except the last line of the file (a trailing comma counts as an extra biquad); import always starts at EQ1 and
/// loads at most 10. Unused biquads are written as unity sections so a file always fills the channel.
enum MiniDSPWriter {
    /// miniDSP's file import loads only the first 10 biquads of a file (owner, 29 Nov 2026: warn, never refuse).
    static let importBiquadLimit = 10

    struct Options: Equatable, Sendable {
        var profile: MiniDSPDeviceProfile
        var appVersion = "unknown"
    }

    enum ExportError: Error, Equatable {
        /// Each entry names the channel and why it does not fit.
        case refused([String])
        case nothingToWrite
    }

    struct Result: Equatable, Sendable {
        var files: ExportFileSet
        var biquadChannels: [String]
        var firChannels: [String]
        var notes: [String]
    }

    /// A designed section in the graph's convention (a0 = 1).
    struct Section: Equatable, Sendable {
        var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    }

    static func graphType(_ type: EQFilterType) -> UInt32? {
        switch type {
        case .peaking: return 0
        case .lowShelf: return 1
        case .highShelf: return 2
        case .lowPass: return 3
        case .highPass: return 4
        case .notch: return 5
        case .allPass: return 6
        case .bandPass: return 7
        default: return nil
        }
    }

    /// One band designed at `rate` by the core, or nil when the stage's design refuses it.
    static func design(_ band: EQBand, rate: Double) -> Section? {
        guard var type = graphType(band.type) else { return nil }
        if band.type.supportsSlope && band.slope == .db6 { type += UInt32(N60_PEQ_SECTION_FIRST_ORDER_BASE) }
        var c = [Double](repeating: 0, count: 5)
        guard n60_export_peq_biquad(type, rate, band.frequencyHz, band.gainDB, band.q, &c) == 1 else { return nil }
        return Section(b0: c[0], b1: c[1], b2: c[2], a1: c[3], a2: c[4])
    }

    /// Strictly stable: both poles inside the unit circle (the triangle |a2| < 1, |a1| < 1 + a2).
    static func isStable(_ s: Section) -> Bool { abs(s.a2) < 1 && abs(s.a1) < 1 + s.a2 }

    /// The text of one channel's biquad file; `sections` are in the graph's convention and are padded with unity to `count`.
    static func biquadText(sections: [Section], count: Int) -> String {
        var lines: [String] = []
        let unity = Section(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)
        for i in 0..<count {
            let s = i < sections.count ? sections[i] : unity
            lines.append("biquad\(i + 1),")
            lines.append(String(format: "b0=%.15f,", s.b0))
            lines.append(String(format: "b1=%.15f,", s.b1))
            lines.append(String(format: "b2=%.15f,", s.b2))
            lines.append(String(format: "a1=%.15f,", -s.a1 + 0))
            lines.append(String(format: "a2=%.15f,", -s.a2 + 0))
        }
        // The last line carries no comma: a trailing comma would count as one more biquad.
        if let last = lines.popLast() { lines.append(String(last.dropLast())) }
        return lines.joined(separator: "\n") + "\n"
    }

    static func build(set: ExportImpulseSet, plan: FilterExportPlan, headroom: ExportHeadroom, options: Options) throws -> Result {
        if let refusal = plan.miniDSPRefusal { throw ExportError.refused([refusal]) }
        let profile = options.profile
        let rate = profile.sampleRate
        let spec = plan.renderSpec
        let names = ExportChannelNames.names(count: set.outputCount)
        let inNames = plan.staticContext.names(inputs: set.inputCount)
        var refusals: [String] = []
        var notes: [String] = []
        for stage in spec.stages where stage.kind == N60_STAGE_PEQ.rawValue {
            for s in stride(from: 0, to: stage.params.count - 3, by: 4) where stage.params[s] > 7.5 && !(11...14).contains(Int(stage.params[s])) {
                refusals.append("Parametric EQ has a prepared or Linkwitz-transform section (type \(Int(stage.params[s]))); miniDSP files carry only types 0 to 7 and the first-order types.")
                break
            }
        }
        guard refusals.isEmpty else { throw ExportError.refused(refusals) }

        let bass = APOExportWriter.BassPlan.parse(spec)
        var files = ExportFileSet()
        var biquadChannels: [String] = [], firChannels: [String] = []
        var settings: [String] = []

        for o in 0..<set.outputCount {
            let feeding = (0..<set.inputCount).filter { !set.isSilent(input: $0, output: o) }
            guard let reference = feeding.first else {
                notes.append("No signal reaches \(names[o]); it is left out.")
                continue
            }
            let expected = (bass?.sub == o) ? (bass?.mains.filter { !set.isSilent(input: $0, output: o) } ?? [o]) : [o]
            if feeding == expected, let chain = APOExportWriter.laneChain(spec: spec, lane: o, bass: bass) {
                guard chain.bands.count <= profile.biquadsPerChannel else {
                    refusals.append("\(names[o]) needs \(chain.bands.count) biquads, \(profile.name) has \(profile.biquadsPerChannel).")
                    continue
                }
                var sections: [Section] = []
                var bad = false
                for band in chain.bands {
                    guard let s = design(band, rate: rate) else {
                        refusals.append("\(names[o]): the \(band.type.rawValue) section at \(band.frequencyHz) Hz cannot be designed at \(Int(rate)) Hz.")
                        bad = true; continue
                    }
                    guard isStable(s) else {
                        refusals.append("\(names[o]): the \(band.type.rawValue) section at \(band.frequencyHz) Hz is unstable at \(Int(rate)) Hz.")
                        bad = true; continue
                    }
                    if [s.b0, s.b1, s.b2, s.a1, s.a2].contains(where: { abs($0) >= profile.coefficientLimit }) {
                        refusals.append("\(names[o]): the \(band.type.rawValue) section at \(band.frequencyHz) Hz has a coefficient outside \u{00B1}\(profile.coefficientLimit) at \(Int(rate)) Hz.")
                        bad = true; continue
                    }
                    sections.append(s)
                }
                if bad { continue }
                if chain.bands.count > importBiquadLimit {
                    notes.append("\(names[o]) has \(chain.bands.count) biquads; miniDSP's file import loads only the first \(importBiquadLimit), so enter the remaining \(chain.bands.count - importBiquadLimit) by hand.")
                }
                files.files["\(names[o])_biquads.txt"] = Data(biquadText(sections: sections, count: profile.biquadsPerChannel).utf8)
                biquadChannels.append(names[o])
                var line = String(format: "%@: gain %.3f dB, polarity %@", names[o], chain.gainDB + headroom.gainDB, chain.inverted ? "inverted" : "normal")
                if chain.delayFrames > 0 { line += String(format: ", delay %.4f ms", Double(chain.delayFrames) / set.sampleRate * 1_000) }
                if let sources = chain.sources {
                    line += ", input mix " + sources.map { String(format: "%.4g x %@", $0.weight, inNames[$0.input]) }.joined(separator: " + ")
                }
                settings.append(line)
                continue
            }
            // FIR path: one input feeds this output through a filter that is not a short biquad chain.
            guard feeding.count == 1 else {
                refusals.append("\(names[o]) receives \(feeding.map { inNames[$0] }.joined(separator: ", ")) through different filters; miniDSP cannot express that. Use the WAV set.")
                continue
            }
            guard profile.firTaps > 0 else {
                refusals.append("\(names[o]) needs a FIR (the chain has a convolution or a crossover \(profile.name) cannot take as biquads), and \(profile.name) has no output FIR file we write.")
                continue
            }
            var single = ExportImpulseSet(sampleRate: set.sampleRate, inputCount: 1, outputCount: 1, frames: set.frames,
                                          impulses: [[set.impulses[reference][o]]], trimmedLatencyFrames: set.trimmedLatencyFrames,
                                          silentPaths: [], warnings: [], ranOnMainThread: false)
            if abs(rate - set.sampleRate) > 0.5 {
                guard let converted = ExportRateConverter.convert(single, to: rate) else {
                    refusals.append("\(names[o]): resampling to \(Int(rate)) Hz failed.")
                    continue
                }
                single = converted
            }
            let h = single.impulses[0][0]
            let peak = h.reduce(Float(0)) { max($0, abs($1)) }
            let floor = peak * 1e-4 // -80 dB
            let needed = (h.lastIndex { abs($0) > floor } ?? -1) + 1
            guard needed <= profile.firTaps else {
                refusals.append("\(names[o]) needs \(needed) taps, \(profile.name) has \(profile.firTaps).")
                continue
            }
            var taps = Array(h.prefix(needed))
            taps += [Float](repeating: 0, count: profile.firTaps - taps.count)
            files.files["\(names[o])_fir.txt"] = Data((taps.map { String(format: "%.12e", Double($0)) }.joined(separator: "\n") + "\n").utf8)
            firChannels.append(names[o])
            let latency = max(0, single.trimmedLatencyFrames)
            settings.append(String(format: "%@: gain %.3f dB, delay %.4f ms (FIR; the file is the whole path)", names[o], headroom.gainDB, Double(latency) / rate * 1_000))
        }
        guard refusals.isEmpty else { throw ExportError.refused(refusals) }
        guard !biquadChannels.isEmpty || !firChannels.isEmpty else { throw ExportError.nothingToWrite }

        var text = ["# Notch Sixty miniDSP export (\(options.appVersion)) for \(profile.name), designed at \(Int(rate)) Hz.",
                    "# Import each file into the matching channel of the miniDSP plug-in (advanced biquad / FIR import).",
                    "# Set these by hand in the plug-in; the files hold only filters.",
                    String(format: "# Headroom: the chain's peak is brought to %.1f dB with %.3f dB of input gain, included below.", ExportHeadroom.targetPeakDB, headroom.gainDB)]
        if let caution = profile.cautionText { text.append("# CAUTION: \(caution)") }
        text += settings
        for n in notes { text.append("# " + n) }
        files.files["settings.txt"] = Data((text.joined(separator: "\n") + "\n").utf8)
        return Result(files: files, biquadChannels: biquadChannels, firChannels: firChannels, notes: notes)
    }
}
