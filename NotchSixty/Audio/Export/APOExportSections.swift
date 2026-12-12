import Foundation

/// E17 S2c (G11): the stereo crossover stage, the per-way XOVER stage and the ROUTE stage that feeds the ways, described as
/// Equalizer APO sections (`HPQ`/`LPQ`/`AP` plus `Copy:`) instead of a convolution of the rendered path.
///
/// What is described (everything else stays a convolution, and the writer records why in the notes):
/// - **XOVER** on a lane: high-pass and low-pass of Butterworth (even order) or Linkwitz-Riley (4, 8) as 2nd-order sections,
///   EQ sections, trim and polarity. Bessel, odd orders, a Linkwitz transform and a driver FIR are not described.
/// - **ROUTE**: each destination is `Copy: dest=g1*src1+g2*src2` (simultaneous, as the stage reads the lanes on entry); a
///   source lane that is not a destination is cleared. Stages ahead of it must cover every source of a destination alike
///   (they then act after the sum, which is the same by linearity).
/// - **STEREO_CROSSOVER**: mains only is a high-pass per lane; sub only is `Copy` of the half-sum, the low-pass (and the
///   alignment all-pass), gain and polarity; recombined is described only for a matched Linkwitz-Riley split of order 4 or 8
///   with sub gain 1, normal polarity and no alignment, where the two paths add to an all-pass of the mid signal:
///   `HP(A) + LP((A+B)/2) = AP(M) + HP(S)` with M = (A+B)/2, S = (A-B)/2. It is written as an M/S `Copy`, an all-pass on the
///   mid lane, the high-pass on the side lane and the inverse `Copy`.
struct APOMergePlan: Equatable {
    var stageIndex: Int
    /// Lane to the lanes whose signal it is built from (the group a stage ahead of the merge must treat alike).
    var groups: [Int: [Int]]
    var sources: [Int: [(input: Int, weight: Double)]]
    var bands: [Int: [EQBand]]
    /// Recombined stereo crossover: lanes `pair` carry mid and side between the encode and the decode `Copy`.
    var midSidePair: (Int, Int)?
    /// Source lanes that a ROUTE empties.
    var cleared: Set<Int>

    static func == (a: APOMergePlan, b: APOMergePlan) -> Bool {
        a.stageIndex == b.stageIndex && a.groups == b.groups && a.bands == b.bands && a.cleared == b.cleared
            && a.midSidePair?.0 == b.midSidePair?.0 && a.midSidePair?.1 == b.midSidePair?.1
            && a.sources.mapValues { $0.map { [Double($0.input), $0.weight] } } == b.sources.mapValues { $0.map { [Double($0.input), $0.weight] } }
    }

    /// One ROUTE stage or one STEREO_CROSSOVER stage and no other mixing stage; nil otherwise.
    static func parse(_ spec: UnifiedGraphSpec) -> APOMergePlan? {
        let routes = spec.stages.indices.filter { spec.stages[$0].kind == N60_STAGE_ROUTE.rawValue }
        let stereo = spec.stages.indices.filter { spec.stages[$0].kind == N60_STAGE_STEREO_CROSSOVER.rawValue }
        if routes.count == 1, stereo.isEmpty { return parseRoute(spec, index: routes[0]) }
        if stereo.count == 1, routes.isEmpty { return parseStereo(spec, index: stereo[0]) }
        return nil
    }

    private static func parseRoute(_ spec: UnifiedGraphSpec, index: Int) -> APOMergePlan? {
        let stage = spec.stages[index]
        let p = stage.params
        guard stage.laneMask != 0 else { return nil }
        let dests = (0..<64).filter { (stage.laneMask >> UInt64($0)) & 1 == 1 }
        guard !dests.isEmpty, p.count == Int(N60_ROUTE_PARAMS_PER_DEST) * dests.count else { return nil }
        var plan = APOMergePlan(stageIndex: index, groups: [:], sources: [:], bands: [:], midSidePair: nil, cleared: [])
        var allSources = Set<Int>()
        for (k, dest) in dests.enumerated() {
            var entries: [(input: Int, weight: Double)] = []
            for e in 0..<Int(N60_ROUTE_MAX_ENTRIES) {
                let o = Int(N60_ROUTE_PARAMS_PER_DEST) * k + 2 * e
                let src = p[o], gain = Double(p[o + 1])
                guard Float(Int(src)) == src, src >= -1 else { return nil }
                if src < 0 || gain == 0 { continue }
                entries.append((Int(src), gain))
            }
            guard !entries.isEmpty else { return nil }
            plan.sources[dest] = entries
            plan.groups[dest] = Array(Set(entries.map(\.input))).sorted()
            allSources.formUnion(entries.map(\.input))
        }
        plan.cleared = allSources.subtracting(dests)
        return plan
    }

    private static func parseStereo(_ spec: UnifiedGraphSpec, index: Int) -> APOMergePlan? {
        let stage = spec.stages[index]
        let p = stage.params
        guard p.count == 8 || p.count == 12, p[0] > 0 else { return nil }
        let a = Int(stage.laneA), b = Int(stage.laneB)
        guard a != b, a < 64, b < 64 else { return nil }
        let hz = Double(p[0])
        let mode = Int(p[2]), gain = Double(p[3]), inverted = p[4] != 0, align = p[5] != 0
        let hpFamily: Int, hpOrder: Int, lpFamily: Int, lpOrder: Int
        let lr = Int(N60_GRAPH_FILTER_LINKWITZ_RILEY)
        if p.count == 12 {
            hpFamily = Int(p[8]); hpOrder = Int(p[9]); lpFamily = Int(p[10]); lpOrder = Int(p[11])
        } else {
            hpFamily = lr; lpFamily = lr; hpOrder = p[1] != 0 ? 8 : 4; lpOrder = hpOrder
        }
        var plan = APOMergePlan(stageIndex: index, groups: [:], sources: [:], bands: [:], midSidePair: nil, cleared: [])
        func alignBand() -> EQBand? {
            align ? EQBand(enabled: true, type: .allPass, frequencyHz: Double(p[6]), gainDB: 0, q: Double(p[7])) : nil
        }
        switch mode {
        case 1:
            guard let hp = APOExportWriter.BassPlan.sections(family: hpFamily, order: hpOrder, type: .highPass, hz: hz) else { return nil }
            plan.bands = [a: hp, b: hp]
        case 2:
            guard gain >= 0, gain.isFinite,
                  let lp = APOExportWriter.BassPlan.sections(family: lpFamily, order: lpOrder, type: .lowPass, hz: hz) else { return nil }
            let weight = 0.5 * gain * (inverted ? -1 : 1)
            for lane in [a, b] {
                plan.groups[lane] = [a, b].sorted()
                plan.sources[lane] = [a, b].sorted().map { (input: $0, weight: weight) }
                plan.bands[lane] = lp + (alignBand().map { [$0] } ?? [])
            }
        case 0:
            guard abs(gain - 1) < 1e-6, !inverted, !align, hpFamily == lr, lpFamily == lr, hpOrder == lpOrder,
                  hpOrder == 4 || hpOrder == 8,
                  let hp = APOExportWriter.BassPlan.sections(family: hpFamily, order: hpOrder, type: .highPass, hz: hz) else { return nil }
            // LP + HP of Linkwitz-Riley 2n (n even) is the all-pass B_n(-s) / B_n(s): Butterworth-n pole pairs as all-pass sections.
            let n = hpOrder / 2
            guard let allPassQs = APOExportWriter.BassPlan.sectionQs(family: Int(N60_GRAPH_FILTER_BUTTERWORTH), order: n) else { return nil }
            let allPass = allPassQs.map { EQBand(enabled: true, type: .allPass, frequencyHz: hz, gainDB: 0, q: $0) }
            plan.midSidePair = (a, b)
            plan.groups[a] = [a, b].sorted()
            plan.groups[b] = [a, b].sorted()
            plan.bands = [a: allPass, b: hp]
        default:
            return nil
        }
        return plan
    }
}

extension APOExportWriter {
    /// The XOVER stage's chain on one lane as bands, a linear gain (trim and polarity); nil when it is not described as sections.
    static func xoverChain(_ p: [Float]) -> (bands: [EQBand], gain: Double)? {
        guard p.count >= Int(N60_XOVER_FIXED_PARAMS), p[8] == 0, p[13].isFinite, p[13] >= 0, p[13] < 1_000, Float(Int(p[13])) == p[13],
              p.count == Int(N60_XOVER_FIXED_PARAMS) + 4 * Int(p[13]) else { return nil }
        let off = Int(N60_GRAPH_FILTER_OFF)
        var bands: [EQBand] = []
        if Int(p[0]) != off {
            guard let hp = BassPlan.sections(family: Int(p[0]), order: Int(p[1]), type: .highPass, hz: Double(p[2])) else { return nil }
            bands += hp
        }
        if Int(p[3]) != off {
            guard let lp = BassPlan.sections(family: Int(p[3]), order: Int(p[4]), type: .lowPass, hz: Double(p[5])) else { return nil }
            bands += lp
        }
        for k in 0..<Int(p[13]) {
            let o = Int(N60_XOVER_FIXED_PARAMS) + 4 * k
            guard let b = band(type: p[o], hz: p[o + 1], gainDB: p[o + 2], q: p[o + 3]) else { return nil }
            bands.append(b)
        }
        return (bands, n60_export_db_to_gain(Double(p[6])) * (p[7] != 0 ? -1 : 1))
    }
}
