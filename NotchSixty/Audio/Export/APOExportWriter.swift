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
        /// G1: the HRTF set's licence does not allow the export.
        case licenceRefused(String)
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
        /// G7: a bass-managed sub is fed by the mains, `Copy: SUB=w*L+w*R`, before its low-pass sections.
        var sources: [(input: Int, weight: Double)]? = nil

        static func == (a: LaneChain, b: LaneChain) -> Bool {
            a.bands == b.bands && a.gainDB == b.gainDB && a.inverted == b.inverted && a.delayFrames == b.delayFrames
                && a.sources?.map { [Double($0.input), $0.weight] } == b.sources?.map { [Double($0.input), $0.weight] }
        }
    }

    static func build(set: ExportImpulseSet, plan: FilterExportPlan, headroom: ExportHeadroom, options: Options) throws -> Result {
        if let refusal = plan.licenceRefusal { throw ExportError.licenceRefused(refusal) }
        let names = ExportChannelNames.names(count: set.outputCount)
        let inNames = plan.staticContext.names(inputs: set.inputCount)
        var refusals: [String] = []
        var parametric: [Int: LaneChain] = [:]
        var convolution: [Int: (input: Int, h: [Float])] = [:]
        var copies: [Int: [(input: Int, weight: Double)]] = [:]
        var notes: [String] = []
        let spec = plan.renderSpec
        let bass = BassPlan.parse(spec)
        var merge = bass == nil && !options.convolutionOnly ? APOMergePlan.parse(spec) : nil
        if let pair = merge?.midSidePair {
            // Mid/side lanes only work as a pair: both must be written as sections, from the same two inputs.
            let both = [pair.0, pair.1].allSatisfy { lane in
                laneChain(spec: spec, lane: lane, merge: merge) != nil
                    && (0..<set.inputCount).filter { !set.isSilent(input: $0, output: lane) } == [pair.0, pair.1].sorted()
            }
            if !both { merge = nil }
        }
        var clearedLanes: [Int] = []

        for o in 0..<set.outputCount {
            let feeding = (0..<set.inputCount).filter { !set.isSilent(input: $0, output: o) }
            guard let reference = feeding.first else {
                if merge?.cleared.contains(o) == true { clearedLanes.append(o) }
                notes.append("No signal reaches \(names[o]); it is left out.")
                continue
            }
            var expected = (bass?.sub == o) ? (bass?.mains.filter { m in !set.isSilent(input: m, output: o) } ?? [o]) : [o]
            if let group = merge?.groups[o] { expected = group.filter { !set.isSilent(input: $0, output: o) } }
            if !options.convolutionOnly, feeding == expected, let chain = laneChain(spec: spec, lane: o, bass: bass, merge: merge) {
                parametric[o] = chain
                continue
            }
            // Same-shape check: every other input path must be a scaled copy of the reference path.
            let href = set.impulses[reference][o]
            let (weights, mismatched) = scaledCopyWeights(set: set, output: o, feeding: feeding, inputNames: inNames)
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
            if let chain = parametric[o], let sources = chain.sources {
                let sign = chain.inverted ? -1.0 : 1.0
                assignments.append("\(names[o])=" + sources.map { String(format: "%.6g*%@", sign * $0.weight, inNames[$0.input]) }.joined(separator: "+"))
            } else if let sources = copies[o] {
                assignments.append("\(names[o])=" + sources.map { String(format: "%.6g*%@", $0.weight, inNames[$0.input]) }.joined(separator: "+"))
            } else if let chain = parametric[o], chain.inverted {
                assignments.append("\(names[o])=-1*\(names[o])")
            }
        }
        for o in clearedLanes { assignments.append("\(names[o])=0*\(inNames[o])") }
        if !assignments.isEmpty { lines.append("Copy: " + assignments.joined(separator: " ")) }
        // Recombined stereo crossover: encode to mid (first lane) and side (second lane) here, decode after the sections.
        let midSide = merge?.midSidePair
        if let pair = midSide {
            let a = names[pair.0], b = names[pair.1]
            lines.append("Copy: \(a)=0.5*\(a)+0.5*\(b) \(b)=0.5*\(a)+-0.5*\(b)")
        }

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
        if let pair = midSide {
            let a = names[pair.0], b = names[pair.1]
            lines.append("")
            lines.append("Copy: \(a)=1*\(a)+1*\(b) \(b)=1*\(a)+-1*\(b)")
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

    /// Every input feeding `output` must carry a scaled copy of the first input's path (so one filter plus a weighted sum
    /// describes it). Returns the weights (first input 1) and the names of inputs whose path is filtered differently.
    /// Shared by the APO, CamillaDSP and biquad-list writers (E17 S8).
    static func scaledCopyWeights(set: ExportImpulseSet, output o: Int, feeding: [Int], inputNames: [String]) -> (weights: [(Int, Double)], mismatched: [String]) {
        guard let reference = feeding.first else { return ([], []) }
        let href = set.impulses[reference][o]
        var weights: [(Int, Double)] = [(reference, 1)]
        var mismatched: [String] = []
        for j in feeding.dropFirst() {
            // The core judges the copy (E21 S15 part 3n, G119); impulse sets hold equal-length paths.
            let h = set.impulses[j][o]
            var k = 0.0
            let matches = h.count == href.count && n60_export_scaled_copy(href, h, UInt64(h.count), &k) == 1
            if matches { weights.append((j, k)) } else { mismatched.append(inputNames[j]) }
        }
        return (weights, mismatched)
    }

    // MARK: Parametric lane model

    /// The lane's chain when every rendered stage touching it is gain, parametric EQ or delay; nil otherwise.
    static func laneChain(spec: UnifiedGraphSpec, lane: Int, bass: BassPlan? = nil, merge: APOMergePlan? = nil) -> LaneChain? {
        var chain = LaneChain()
        var linearGain = 1.0
        let isMain = bass?.mains.contains(lane) ?? false
        let isSub = bass?.sub == lane
        if isSub, let bass { chain.sources = bass.mains.map { (input: $0, weight: bass.sumWeight) } }
        let group = merge?.groups[lane]
        if group != nil { chain.sources = merge?.sources[lane] }
        for (index, stage) in spec.stages.enumerated() {
            if let merge, index == merge.stageIndex {
                chain.bands += merge.bands[lane] ?? []
                continue
            }
            if let merge, let group, index < merge.stageIndex || (merge.midSidePair != nil && index > merge.stageIndex) {
                // Ahead of a merge (and around mid/side lanes) a stage must cover every lane feeding this one alike.
                let covered = group.filter { applies(stage, lane: $0) }.count
                if covered != 0 && covered != group.count { return nil }
                if covered == 0 && !group.contains(lane) && applies(stage, lane: lane) { return nil }
                if covered == group.count, stage.kind != N60_STAGE_GAIN.rawValue, stage.kind != N60_STAGE_OUTPUT_GAIN.rawValue,
                   stage.kind != N60_STAGE_PEQ.rawValue, stage.kind != N60_STAGE_DELAY.rawValue, stage.kind != N60_STAGE_LANE_DELAY.rawValue,
                   stage.kind != N60_STAGE_SOURCE_DELAY.rawValue {
                    return nil
                }
                if covered == 0 { continue }
                switch stage.kind {
                case N60_STAGE_GAIN.rawValue, N60_STAGE_OUTPUT_GAIN.rawValue:
                    guard let g = stage.params.first else { return nil }
                    linearGain *= Double(g)
                case N60_STAGE_PEQ.rawValue:
                    guard stage.params.count % 4 == 0 else { return nil }
                    for s in stride(from: 0, to: stage.params.count, by: 4) {
                        guard let band = band(type: stage.params[s], hz: stage.params[s + 1], gainDB: stage.params[s + 2], q: stage.params[s + 3]) else { return nil }
                        chain.bands.append(band)
                    }
                default:
                    chain.delayFrames += Int(stage.params.first ?? 0)
                }
                continue
            }
            if let bass, index == bass.stageIndex {
                if isMain { chain.bands += bass.highPass }
                if isSub { chain.bands += bass.lowPass + bass.subEQ }
                continue
            }
            var touches = applies(stage, lane: lane)
            if let bass, index < bass.stageIndex, isMain || isSub {
                // Ahead of bass management a stage must cover every main lane alike; the sub then carries the same filtering.
                let covered = bass.mains.filter { applies(stage, lane: $0) }.count
                if covered != 0 && covered != bass.mains.count { return nil }
                if covered == 0 && applies(stage, lane: bass.sub) { return nil }
                touches = covered == bass.mains.count
            }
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
            case N60_STAGE_DELAY.rawValue, N60_STAGE_LANE_DELAY.rawValue, N60_STAGE_SOURCE_DELAY.rawValue:
                guard touches else { continue }
                chain.delayFrames += Int(stage.params.first ?? 0)
            case N60_STAGE_XOVER.rawValue:
                guard touches else { continue }
                guard let x = xoverChain(stage.params) else { return nil }
                chain.bands += x.bands
                linearGain *= x.gain
            default:
                // Any other stage that can reach this lane, or that mixes lanes, takes the lane out of the parametric form.
                let mixing: Set<UInt32> = [N60_STAGE_BASS_MGMT.rawValue, N60_STAGE_STEREO_CROSSOVER.rawValue, N60_STAGE_ROUTE.rawValue,
                                           N60_STAGE_MS_ENCODE.rawValue, N60_STAGE_MS_DECODE.rawValue]
                if touches || mixing.contains(stage.kind) || stage.laneB == UInt32(lane) { return nil }
            }
        }
        // E33 G119: Equalizer APO documents no first-order low or high pass, and its 6 dB shelf is not ours. A lane with a
        // first-order section is written as convolution, which is exact.
        guard !chain.bands.contains(where: { $0.type.supportsSlope && $0.slope == .db6 }) else { return nil }
        guard linearGain != 0, linearGain.isFinite else { return nil }
        chain.inverted = linearGain < 0
        chain.gainDB = n60_measure_gain_to_db(abs(linearGain))
        return chain
    }

    static func applies(_ stage: UnifiedGraphStageSpec, lane: Int) -> Bool {
        if stage.laneMask != 0 { return lane < 64 && (stage.laneMask >> UInt64(lane)) & 1 == 1 }
        return stage.laneA == N60_LANE_ALL || stage.laneA == UInt32(lane)
    }

    /// The core's PEQ section types 0 to 7 as an `EQBand`; the prepared and constant-Q types are not parametric.
    static func band(type: Float, hz: Float, gainDB: Float, q: Float) -> EQBand? {
        // E33 G119: the first-order types (11...14) are the 6 dB slope of types 1...4.
        let firstOrder = (11...14).contains(Int(type))
        let filter: EQFilterType
        switch firstOrder ? Int(type) - Int(N60_PEQ_SECTION_FIRST_ORDER_BASE) : Int(type) {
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
        return EQBand(enabled: true, type: filter, frequencyHz: Double(hz), gainDB: gains.contains(filter) ? Double(gainDB) : 0, q: Double(q),
                      slope: firstOrder ? .db6 : .db12)
    }

    // MARK: Bass management as LP/HP sections (G7)

    /// One single-sub BASS_MGMT stage with no LFE lane, described as sections: the mains get the high-pass, the sub is fed by
    /// the mains (`Copy`) and gets the low-pass and its own EQ. Anything else (several subs, an LFE lane, Bessel or odd-order
    /// filters) is not described and stays a convolution.
    struct BassPlan: Equatable {
        var stageIndex: Int
        var mains: [Int]
        var sub: Int
        /// redirect x sub gain x polarity, linear (norm is 1 for one sub).
        var sumWeight: Double
        var highPass: [EQBand]
        var lowPass: [EQBand]
        var subEQ: [EQBand]

        static func parse(_ spec: UnifiedGraphSpec) -> BassPlan? {
            let indices = spec.stages.indices.filter { spec.stages[$0].kind == N60_STAGE_BASS_MGMT.rawValue }
            guard indices.count == 1, let index = indices.first else { return nil }
            let stage = spec.stages[index]
            let p = stage.params
            guard stage.laneMask != 0, p.count >= 9, p[3] == -1, p[0] > 0 else { return nil }
            let n0 = Int(p[8])
            let afterSections = 9 + 4 * n0
            guard n0 >= 0, p.count >= afterSections else { return nil }
            var family = Int(N60_GRAPH_FILTER_LINKWITZ_RILEY), order = 4
            var lowFamily = family, lowOrder = 4
            let rest = p.count - afterSections
            if rest == 0 {
            } else if rest == 1, p[afterSections] == 0 {
            } else if rest == 5, p[afterSections] == 0 {
                family = Int(p[afterSections + 1]); order = Int(p[afterSections + 2])
                lowFamily = Int(p[afterSections + 3]); lowOrder = Int(p[afterSections + 4])
            } else { return nil }
            let hz = Double(p[0])
            guard let hp = sections(family: family, order: order, type: .highPass, hz: hz),
                  let lp = sections(family: lowFamily, order: lowOrder, type: .lowPass, hz: hz) else { return nil }
            var eq: [EQBand] = []
            for k in 0..<n0 {
                let o = 9 + 4 * k
                guard let b = APOExportWriter.band(type: p[o], hz: p[o + 1], gainDB: p[o + 2], q: p[o + 3]) else { return nil }
                eq.append(b)
            }
            let mains = (0..<64).filter { (stage.laneMask >> UInt64($0)) & 1 == 1 }
            let sub = Int(p[2])
            guard !mains.isEmpty, sub >= 0, !mains.contains(sub) else { return nil }
            let weight = n60_export_db_to_gain(Double(p[1])) * n60_export_db_to_gain(Double(p[6])) * (p[7] != 0 ? -1 : 1)
            return BassPlan(stageIndex: index, mains: mains, sub: sub, sumWeight: weight, highPass: hp, lowPass: lp, subEQ: eq)
        }

        /// A Butterworth (even order) or Linkwitz-Riley (order 4 or 8: two cascaded Butterworth of half the order) as 2nd-order
        /// sections with their own Q, the way APO redesigns them at its own rate. nil when a first-order section would be needed.
        static func sections(family: Int, order: Int, type: EQFilterType, hz: Double) -> [EQBand]? {
            guard let qs = sectionQs(family: family, order: order) else { return nil }
            return qs.map { EQBand(enabled: true, type: type, frequencyHz: hz, gainDB: 0, q: $0) }
        }

        /// The section Qs of a Butterworth or Linkwitz-Riley, from the core (`n60_export_section_qs`, E21 S15 part 3n).
        static func sectionQs(family: Int, order: Int) -> [Double]? {
            guard family >= 0, family <= Int(UInt32.max) else { return nil }
            var qs = [Double](repeating: 0, count: Int(N60_EXPORT_MAX_SECTIONS))
            let count = n60_export_section_qs(UInt32(family), Int32(clamping: order), &qs, N60_EXPORT_MAX_SECTIONS)
            return count == 0 ? nil : Array(qs.prefix(Int(count)))
        }
    }
}
