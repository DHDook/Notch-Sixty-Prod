import Foundation

// E27 S3a: how far the EQ can raise a full-scale sine, the badge that says whether the preamp
// covers it, and the auto-preamp rule. Plain value types so they can be tested without a view.
// Swift only; nothing here runs on the audio thread.

/// The predicted worst-case steady-state sine gain of the EQ.
struct EQHeadroomPrediction: Equatable, Sendable {
    /// The largest gain, in dB, over the grid. Negative when the EQ only cuts.
    var peakGainDB: Double
    /// Where that gain occurs.
    var frequencyHz: Double
    /// True when an enabled imported-FIR band exists: its magnitude is not in the prediction.
    var omitsFIRBands: Bool

    /// The boost the preamp has to absorb: never negative.
    var boostDB: Double { max(0, peakGainDB) }

    static let none = EQHeadroomPrediction(peakGainDB: 0, frequencyHz: 0, omitsFIRBands: false)
}

enum EQHeadroomPredictor {
    /// Grid density: 1/48 octave, plus every enabled band centre.
    static let pointsPerOctave = N60_EQ_HEADROOM_POINTS_PER_OCTAVE
    static let lowestFrequency = N60_EQ_HEADROOM_LOWEST_HZ

    /// Steady-state worst-case sine gain per output over a 1/48-octave grid plus band centres.
    ///
    /// - Linked and Independent: the lane's |H|, largest of the lanes in use.
    /// - Mid/Side with M = (L + R) / 2 and S = (L - R) / 2: each output is
    ///   `(H_M + H_S) / 2 * a + (H_M - H_S) / 2 * b` for input sines a and b of at most unit
    ///   amplitude and any phase, so its worst case is `(|H_M + H_S| + |H_M - H_S|) / 2`.
    /// - Dynamic peaking bands are taken at their upward limit: the static gain plus the maximum
    ///   boost when the direction allows boosting (an assumption that the boost adds to the
    ///   static gain), the static gain otherwise.
    /// - Phase mode does not change the magnitude, so the minimum-phase cascade stands for all
    ///   three; the linear-phase FIR is a finite approximation of the same target.
    /// - A sine prediction, not an inter-sample-peak bound.
    ///
    /// `programFor` compiles one lane's bands; the auto-preamp passes the page's `EQResponseCache`
    /// so a set the graph already compiled is not compiled again (E32 S2, G3). The bands handed to
    /// it are already at their upward limit, so a lane with no dynamic boost shares the page's entry.
    static func predict(
        configuration: StereoEQConfiguration,
        sampleRate: Double,
        roleCodes: [UInt32] = [],
        programFor: (([EQBand], Double) -> [EQResponseSection])? = nil
    ) -> EQHeadroomPrediction {
        guard sampleRate.isFinite, sampleRate > 0, !configuration.bypassed else { return .none }

        let lanes: [[EQBand]]
        switch configuration.channelMode {
        case .linked: lanes = [configuration.linkedBands]
        case .independent: lanes = [configuration.leftBands, configuration.rightBands]
        case .midSide: lanes = [configuration.midBands, configuration.sideBands]
        }
        let omitsFIR = lanes.contains { $0.contains { $0.enabled && $0.type == .fir } }
        let compiled = lanes.map { sections(for: $0, sampleRate: sampleRate, programFor: programFor) }
        // E33 S20 (G76): a group's list adds to the session curve on its own lanes, so its worst case is the session's
        // worst case at each frequency times the group's. The session term is the largest over every lane (a bound:
        // the group lanes may sit on a lighter lane), and the preamp is one number for the whole session.
        let groupLists = EQChannelGroup.available(roleCodes: roleCodes).map { configuration.groupBands($0, roleCodes: roleCodes).filter(\.enabled) }.filter { !$0.isEmpty }
        let groupSections = groupLists.map { sections(for: $0, sampleRate: sampleRate, programFor: programFor) }
        let centres = lanes.flatMap { $0.filter { $0.enabled && $0.type != .fir }.map(\.frequencyHz) }
            + groupLists.flatMap { $0.map(\.frequencyHz) }

        let mode: UInt32
        switch configuration.channelMode {
        case .linked: mode = N60_EQ_HEADROOM_LINKED
        case .independent: mode = N60_EQ_HEADROOM_INDEPENDENT
        case .midSide: mode = N60_EQ_HEADROOM_MID_SIDE
        }
        // E21 S15 part 3b (G95): the grid walk and the per-mode worst case run in the core. Every lane and group goes
        // in one flat array of sections; each core lane points at its slice.
        let lists = compiled + groupSections
        var flat: [Double] = []
        var offsets: [Int] = []
        for list in lists {
            offsets.append(flat.count)
            for section in list { flat.append(contentsOf: [section.b0, section.b1, section.b2, section.a1, section.a2]) }
        }
        var result = n60_eq_headroom_result()
        result.structSize = UInt32(MemoryLayout<n60_eq_headroom_result>.size)
        flat.withUnsafeBufferPointer { sections in
            func lane(_ index: Int) -> n60_eq_headroom_lane {
                n60_eq_headroom_lane(
                    sections: sections.baseAddress.map { $0 + offsets[index] },
                    sectionCount: UInt32(lists[index].count), reserved: 0
                )
            }
            let groups = (compiled.count..<lists.count).map(lane)
            groups.withUnsafeBufferPointer { groupBuffer in
                centres.withUnsafeBufferPointer { centreBuffer in
                    var problem = n60_eq_headroom_problem()
                    problem.structSize = UInt32(MemoryLayout<n60_eq_headroom_problem>.size)
                    problem.channelMode = mode
                    problem.sampleRate = sampleRate
                    problem.lanes.0 = lane(0)
                    problem.lanes.1 = compiled.count > 1 ? lane(1) : n60_eq_headroom_lane()
                    problem.groups = groupBuffer.baseAddress
                    problem.groupCount = UInt32(groupBuffer.count)
                    problem.bandCentreCount = UInt32(centreBuffer.count)
                    problem.bandCentres = centreBuffer.baseAddress
                    _ = n60_eq_headroom_predict(&problem, &result)
                }
            }
        }
        return EQHeadroomPrediction(
            peakGainDB: result.peakGainDb,
            frequencyHz: result.frequencyHz,
            omitsFIRBands: omitsFIR
        )
    }

    /// The band as the engine could drive it at its upward limit.
    static func upwardLimit(of band: EQBand) -> EQBand {
        guard band.dynamic.enabled, band.type == .peaking, band.dynamic.direction != .cutOnly else { return band }
        var limit = band
        limit.gainDB = min(
            max(band.gainDB + band.dynamic.maxBoostDB, StereoEQConfiguration.bandGainRange.lowerBound),
            StereoEQConfiguration.bandGainRange.upperBound
        )
        return limit
    }

    static func grid(sampleRate: Double, bandCentres: [Double]) -> [Double] {
        let total = n60_eq_headroom_grid(sampleRate, bandCentres, UInt32(bandCentres.count), nil, 0)
        guard total > 0 else { return [] }
        var frequencies = [Double](repeating: 0, count: Int(total))
        _ = n60_eq_headroom_grid(sampleRate, bandCentres, UInt32(bandCentres.count), &frequencies, total)
        return frequencies
    }

    /// The peak of one cascade over the headroom grid, in dB (E21 S15 part 3c, G102): the core's linked-mode walk
    /// (`n60_eq_headroom_predict`, one lane, no groups), so the group readout and the session badge share one grid rule.
    /// 0 dB for an invalid rate (no session yet); a refused problem otherwise is a programming error (debug assert).
    static func peakGainDB(_ sections: [EQResponseSection], sampleRate: Double, bandCentres: [Double]) -> Double {
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }
        var status: Int32 = 0
        var result = n60_eq_headroom_result()
        result.structSize = UInt32(MemoryLayout<n60_eq_headroom_result>.size)
        sections.withCoreSections { pointer, count in
            bandCentres.withUnsafeBufferPointer { centres in
                var problem = n60_eq_headroom_problem()
                problem.structSize = UInt32(MemoryLayout<n60_eq_headroom_problem>.size)
                problem.channelMode = N60_EQ_HEADROOM_LINKED
                problem.sampleRate = sampleRate
                problem.lanes.0 = n60_eq_headroom_lane(sections: pointer, sectionCount: count, reserved: 0)
                problem.bandCentreCount = UInt32(centres.count)
                problem.bandCentres = centres.baseAddress
                status = n60_eq_headroom_predict(&problem, &result)
            }
        }
        assert(status == 1, "n60_eq_headroom_predict refused the group peak problem")
        return result.peakGainDb
    }

    static func sections(
        for bands: [EQBand], sampleRate: Double,
        programFor: (([EQBand], Double) -> [EQResponseSection])? = nil
    ) -> [EQResponseSection] {
        let limited = bands.map(upwardLimit(of:))
        return programFor?(limited, sampleRate) ?? ProductionEQResponseMath.compile(bands: limited, sampleRate: sampleRate)
    }
}

/// The post-EQ meter evidence that turns the badge red: the over-range count rose, or a peak
/// reached -0.1 dBFS, within the last two seconds.
struct EQClipMonitor: Equatable, Sendable {
    static let holdSeconds = 2.0
    static let peakThresholdDB = -0.1

    private var lastOverRange: UInt64?
    private var lastEventTime: Double?
    private var lastDeltaTime: Double?

    /// - Parameter overRangeIsDelta: the unified graph reports over-range samples since the
    ///   previous read; the frozen legacy kernel reports a running total. A graph reading only counts when the previous one
    ///   was within `holdSeconds`: the first after a pause covers an unknown time (E38 S48).
    mutating func ingest(
        peakLinear: Float,
        overRangeSamples: UInt64,
        overRangeIsDelta: Bool,
        at time: Double
    ) {
        // E21 S15 part 3c (G102): the core's level conversion (clamped to -80...0 dB, the floor for silence or NaN),
        // which keeps the -0.1 dBFS comparison exact.
        var amplitude = Double(peakLinear)
        var peakLevel: Float = 0
        n60_measure_analyser_amplitude_to_db(&amplitude, 1, &peakLevel)
        let peakDB = Double(peakLevel)
        let overRangeRose = overRangeIsDelta
            ? overRangeSamples > 0
            : overRangeSamples > (lastOverRange ?? overRangeSamples)
        lastOverRange = overRangeSamples
        if overRangeIsDelta {
            defer { lastDeltaTime = time }
            guard let lastDeltaTime, time - lastDeltaTime <= Self.holdSeconds else { return }
        }
        if overRangeRose || peakDB >= Self.peakThresholdDB {
            lastEventTime = time
        }
    }

    func isTripped(at time: Double) -> Bool {
        guard let lastEventTime else { return false }
        return time - lastEventTime <= Self.holdSeconds
    }

    mutating func reset() {
        lastOverRange = nil
        lastEventTime = nil
        lastDeltaTime = nil
    }
}

enum EQHeadroomBadge: Equatable, Sendable {
    /// The preamp plus headroom attenuation covers the predicted boost.
    case covered(boostDB: Double, marginDB: Double)
    /// It does not: `shortfallDB` more cut would.
    case uncovered(boostDB: Double, shortfallDB: Double)
    /// It does not, but a downstream stage will catch overs: a limiter (a hard guarantee) or a soft
    /// clipper, compressor or gain rider (these reduce overs but promise nothing).
    case uncoveredProtected(boostDB: Double, shortfallDB: Double, protection: EQClipProtection)
    /// The post-EQ meter clipped in the last two seconds.
    case clipped

    static let tolerance = 0.05

    static func evaluate(
        boostDB: Double,
        preampDB: Double,
        headroomAttenuationDB: Double,
        clipTripped: Bool,
        protection: EQClipProtection = .none
    ) -> EQHeadroomBadge {
        let margin = -(boostDB + preampDB + headroomAttenuationDB)
        if margin >= -tolerance {
            return clipTripped ? .clipped : .covered(boostDB: boostDB, marginDB: max(0, margin))
        }
        // The post-EQ meter sits before the limiter, so with a brickwall guard its "clip" is the
        // limiter's work, not output clipping.
        if protection.hasLimiter { return .uncoveredProtected(boostDB: boostDB, shortfallDB: -margin, protection: protection) }
        if clipTripped { return .clipped }
        if protection.isActive { return .uncoveredProtected(boostDB: boostDB, shortfallDB: -margin, protection: protection) }
        return .uncovered(boostDB: boostDB, shortfallDB: -margin)
    }
}

/// Which stages after the EQ can stop an over from reaching the output as hard clipping.
struct EQClipProtection: Equatable, Sendable {
    /// The Dynamics limiter is on (ceiling in dBFS).
    var limiterCeilingDB: Double?
    /// The always-on output hard limit (flag `e9.output-protection`), in dBFS.
    var outputHardLimitDB: Double?
    var softClipper = false
    var compressor = false
    var multiband = false
    var gainRider = false

    static let none = EQClipProtection()

    var hasLimiter: Bool { limiterCeilingDB != nil || outputHardLimitDB != nil }
    var isActive: Bool { hasLimiter || softClipper || compressor || multiband || gainRider }

    /// Short name of the strongest stage, for the badge.
    var primaryName: String {
        if limiterCeilingDB != nil { return "limiter" }
        if outputHardLimitDB != nil { return "output limit" }
        if softClipper { return "soft clipper" }
        if gainRider { return "gain rider" }
        if compressor { return "compressor" }
        return "multiband compressor"
    }

    init(limiterCeilingDB: Double? = nil, outputHardLimitDB: Double? = nil, softClipper: Bool = false,
         compressor: Bool = false, multiband: Bool = false, gainRider: Bool = false) {
        self.limiterCeilingDB = limiterCeilingDB
        self.outputHardLimitDB = outputHardLimitDB
        self.softClipper = softClipper
        self.compressor = compressor
        self.multiband = multiband
        self.gainRider = gainRider
    }

    init(dynamics: DynamicsConfiguration, outputProtection: UnifiedGraphOutputProtection?) {
        self.init(
            limiterCeilingDB: dynamics.limiter.enabled ? dynamics.limiter.ceilingDB : nil,
            outputHardLimitDB: outputProtection == nil ? nil : Double(UnifiedGraphOutputProtection.hardLimitCeilingDB),
            softClipper: dynamics.softClipper.enabled,
            compressor: dynamics.compressor.enabled,
            multiband: dynamics.multibandCompressor.enabled,
            gainRider: dynamics.gainRider.enabled
        )
    }
}

/// The auto-preamp rule: preamp = trim - boost, the boost rounded up to 0.1 dB.
enum EQAutoPreamp {
    static let quantisationDB = 0.1

    static func attenuationDB(forBoost boostDB: Double) -> Double {
        let boost = max(0, boostDB)
        guard boost.isFinite else { return 0 }
        return (boost / quantisationDB - 1e-9).rounded(.up) * quantisationDB
    }

    static func preampDB(trimDB: Double, boostDB: Double) -> Double {
        let range = DSPGainConfiguration.inputPreampRange
        let raw = trimDB - attenuationDB(forBoost: boostDB)
        return min(max(raw, range.lowerBound), range.upperBound)
    }
}
