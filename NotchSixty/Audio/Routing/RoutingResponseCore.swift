import Foundation

// E21 S15 part 3g (G107): one shell entry point for the routing editor, boost guard, crossover alignment and headphone
// responses. The maths (section designs, cascade, Linkwitz transform, FIR response, way sums, the headphone PEQ fit)
// runs in the core (`n60_eq_bands_response`, `n60_eq_ways_response`, `n60_eq_fit_peq` and friends in n60/graph.h);
// this only gathers inputs and unpacks results. Control plane only: never called from an audio callback.

enum RoutingResponseCore {
    /// A routing driver-EQ section as a core band. `skip` makes it contribute nothing.
    static func band(_ section: RoutingEQSection, skip: Bool = false) -> n60_eq_band_spec {
        n60_eq_band_spec(type: UInt32(clamping: max(0, section.type)), flags: skip ? N60_EQ_BAND_SKIP : 0,
                         frequencyHz: section.frequencyHz, gainDb: section.gainDB, q: section.q)
    }

    /// A headphone correction band as a core band (a disabled band is skipped).
    static func band(_ band: HeadphoneCorrectionEQBand) -> n60_eq_band_spec {
        n60_eq_band_spec(type: band.type.realtimeCType.rawValue, flags: band.enabled ? 0 : N60_EQ_BAND_SKIP,
                         frequencyHz: band.frequencyHz, gainDb: band.gainDB, q: band.q)
    }

    /// The cascade's dB at each frequency (`N60_EQ_BANDS_*` options); nil on a STRICT failure.
    static func bandsDB(_ bands: [n60_eq_band_spec], sampleRate: Double, frequencies: [Double],
                        options: UInt32 = 0) -> [Double]? {
        var out = [Double](repeating: 0, count: frequencies.count)
        let ok = bands.withUnsafeBufferPointer { b in
            n60_eq_bands_response(b.baseAddress, UInt32(b.count), sampleRate, options, frequencies,
                                  UInt32(frequencies.count), nil, nil, &out)
        }
        return ok == 1 ? out : nil
    }

    /// The Linkwitz transform's complex response; nil for an invalid transform.
    static func linkwitz(_ lt: RoutingLinkwitz, sampleRate: Double,
                         frequencies: [Double]) -> (re: [Double], im: [Double], db: [Double])? {
        let n = frequencies.count
        var re = [Double](repeating: 0, count: n), im = re, db = re
        guard n60_eq_linkwitz_response(sampleRate, lt.f0Hz, lt.q0, lt.fpHz, lt.qp, frequencies, UInt32(n),
                                       &re, &im, &db) == 1 else { return nil }
        return (re, im, db)
    }

    /// 20 Hz to min(20 kHz, 0.45 fs), `perOctave` points an octave (the core's octave grid).
    static func octaveGrid(sampleRate: Double, perOctave: Double) -> [Double] {
        let top = min(20_000, 0.45 * sampleRate)
        let count = Int(n60_measure_octave_grid(20, top, perOctave, nil, 0))
        var out = [Double](repeating: 0, count: count)
        out.withUnsafeMutableBufferPointer { _ = n60_measure_octave_grid(20, top, perOctave, $0.baseAddress, UInt64($0.count)) }
        return out
    }

    /// Log-spaced points from 20 Hz to min(20 kHz, 0.45 fs) (the core's display grid).
    static func logGrid(sampleRate: Double, points: Int) -> [Double] {
        let top = min(20_000, 0.45 * sampleRate)
        guard points > 1, top > 20 else { return [20] }
        var out = [Double](repeating: 0, count: points)
        guard n60_eq_display_log_grid(20, top, UInt32(points), &out) == UInt32(points) else { return [20] }
        return out
    }

    /// One way's inputs for `ways(_:sampleRate:frequencies:)`.
    struct Way {
        /// Crossover sections, five a section (b0, b1, b2, a1, a2).
        var sections: [Double] = []
        var bands: [n60_eq_band_spec] = []
        var linkwitz: RoutingLinkwitz?
        /// The imported FIR's response at each frequency, or nil.
        var fir: (re: [Double], im: [Double])?
        var gainDB = 0.0
        var inverted = false
        var zeroPhaseFilters = false
    }

    /// The crossover filters of a way as core sections; nil when a design fails.
    static func filterSections(highPass: CrossoverCore.FilterSpec?, lowPass: CrossoverCore.FilterSpec?, sampleRate: Double) -> [Double]? {
        var out: [Double] = []
        for (spec, high) in [(highPass, true), (lowPass, false)] {
            guard let spec else { continue }
            guard let cascade = try? CrossoverCore.design(spec, highPass: high, sampleRate: sampleRate) else { return nil }
            for s in cascade.sections { out += [s.b0, s.b1, s.b2, s.a1, s.a2] }
        }
        return out
    }

    /// The complex sum of `ways` at each frequency; nil when the core refuses the input.
    static func ways(_ ways: [Way], sampleRate: Double, frequencies: [Double]) -> (re: [Double], im: [Double])? {
        let n = frequencies.count
        var re = [Double](repeating: 0, count: n), im = re
        // The pointers in each spec stay valid for the call: the storage is copied into buffers freed afterwards.
        var owned: [UnsafeMutableBufferPointer<Double>] = []
        var ownedBands: [UnsafeMutableBufferPointer<n60_eq_band_spec>] = []
        defer {
            owned.forEach { $0.deallocate() }
            ownedBands.forEach { $0.deallocate() }
        }
        func copy(_ values: [Double]) -> UnsafePointer<Double>? {
            guard !values.isEmpty else { return nil }
            let buffer = UnsafeMutableBufferPointer<Double>.allocate(capacity: values.count)
            _ = buffer.initialize(from: values)
            owned.append(buffer)
            return UnsafePointer(buffer.baseAddress)
        }
        var specs: [n60_eq_way_spec] = []
        for way in ways {
            guard way.sections.count % 5 == 0, way.fir.map({ $0.re.count == n && $0.im.count == n }) ?? true else {
                return nil
            }
            var spec = n60_eq_way_spec()
            spec.structSize = UInt32(MemoryLayout<n60_eq_way_spec>.size)
            spec.flags = (way.zeroPhaseFilters ? N60_EQ_WAY_FILTERS_ZERO_PHASE : 0) | (way.inverted ? N60_EQ_WAY_INVERT : 0)
            spec.filterSections = copy(way.sections)
            spec.filterSectionCount = UInt32(way.sections.count / 5)
            if !way.bands.isEmpty {
                let buffer = UnsafeMutableBufferPointer<n60_eq_band_spec>.allocate(capacity: way.bands.count)
                _ = buffer.initialize(from: way.bands)
                ownedBands.append(buffer)
                spec.bands = UnsafePointer(buffer.baseAddress)
                spec.bandCount = UInt32(way.bands.count)
            }
            if let lt = way.linkwitz {
                spec.flags |= N60_EQ_WAY_LINKWITZ
                spec.linkwitz = (lt.f0Hz, lt.q0, lt.fpHz, lt.qp)
            }
            if let fir = way.fir, n > 0 {
                spec.firRe = copy(fir.re)
                spec.firIm = copy(fir.im)
            }
            spec.gainDb = way.gainDB
            specs.append(spec)
        }
        let ok = specs.withUnsafeBufferPointer {
            n60_eq_ways_response($0.baseAddress, UInt32($0.count), sampleRate, frequencies, UInt32(n), &re, &im)
        }
        return ok == 1 ? (re, im) : nil
    }

    /// 20 log10 of |re + j im|, floored at `floor`.
    static func magnitudeDB(re: [Double], im: [Double], floor: Double) -> [Double] {
        var out = [Double](repeating: 0, count: min(re.count, im.count))
        _ = n60_eq_complex_db(re, im, UInt32(out.count), floor, &out)
        return out
    }

    /// An FIR's complex response with `delayFrames` removed.
    static func firDelayedResponse(taps: [Float], sampleRate: Double, delayFrames: Int,
                                   frequencies: [Double]) -> (re: [Double], im: [Double]) {
        let n = frequencies.count
        var re = [Double](repeating: 1, count: n), im = [Double](repeating: 0, count: n)
        guard !taps.isEmpty, n > 0 else { return (re, im) }
        if n60_eq_fir_delayed_response(taps, UInt32(taps.count), sampleRate, Double(delayFrames), frequencies, UInt32(n),
                                       &re, &im) != 1 {
            re = [Double](repeating: 1, count: n)
            im = [Double](repeating: 0, count: n)
        }
        return (re, im)
    }

    /// The greedy PEQ fit (`n60_eq_fit_peq`); nil when the core refuses the input.
    static func fitPEQ(frequencies: [Double], response: [Double], target: [Double], sampleRate: Double,
                       options: n60_eq_fit_options) -> n60_eq_fit_result? {
        guard frequencies.count == response.count, frequencies.count == target.count else { return nil }
        var opts = options
        opts.structSize = UInt32(MemoryLayout<n60_eq_fit_options>.size)
        var result = n60_eq_fit_result()
        result.structSize = UInt32(MemoryLayout<n60_eq_fit_result>.size)
        guard n60_eq_fit_peq(frequencies, response, target, UInt32(frequencies.count), sampleRate, &opts, &result) == 1
        else { return nil }
        return result
    }

    /// The fitted bands of `result`, in the order chosen.
    static func bands(of result: n60_eq_fit_result) -> [n60_eq_band_spec] {
        var copy = result
        let count = Int(min(result.bandCount, N60_EQ_FIT_MAX_BANDS))
        return withUnsafePointer(to: &copy.bands) { tuple in
            tuple.withMemoryRebound(to: n60_eq_band_spec.self, capacity: Int(N60_EQ_FIT_MAX_BANDS)) {
                Array(UnsafeBufferPointer(start: $0, count: count))
            }
        }
    }

    /// A core band as a headphone correction band (peaking, low shelf or high shelf).
    static func headphoneBand(_ spec: n60_eq_band_spec, id: UUID) -> HeadphoneCorrectionEQBand {
        let type: HeadphoneCorrectionFilterType
        switch spec.type {
        case N60BiquadFilterTypeLowShelf.rawValue: type = .lowShelf
        case N60BiquadFilterTypeHighShelf.rawValue: type = .highShelf
        default: type = .peaking
        }
        var band = HeadphoneCorrectionEQBand(enabled: true, type: type, frequencyHz: spec.frequencyHz,
                                             gainDB: spec.gainDb, q: spec.q)
        band.id = id
        return band
    }
}
