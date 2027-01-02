import Foundation

// E8 S13: per-driver protection on the routing model (behind `e8.active-commissioning`). Pure value logic, no engine
// access: the role-based default limiter, the cumulative boost guard and the power-limit checks. The compiler turns the
// result into PROTECTION and THERMAL_LIMIT stages on the way's output lane.

extension RoutedWay {
    /// The limiter a way with no choice of its own starts with: the role's default ceiling, 1 ms look-ahead.
    static func defaultLimiter(role: DriverRole) -> RoutingLimiter {
        RoutingLimiter(ceilingDB: role.defaultLimiterCeilingDB)
    }
}

extension SpeakerRoutingConfiguration {
    /// E8 S13: puts the role's default limiter on every way that has none, unless the user switched it off. A way with
    /// no role gets the role inferred from its position and corners, the same rule the migration uses.
    func applyingProtectionDefaults() -> SpeakerRoutingConfiguration {
        var next = self
        let inferred = inferredRoles()
        for s in next.speakers.indices {
            for w in next.speakers[s].ways.indices {
                let way = next.speakers[s].ways[w]
                guard way.limiter == nil, way.limiterDeclined != true else { continue }
                let role = way.role ?? inferred[way.id] ?? .fullRange
                next.speakers[s].ways[w].limiter = RoutedWay.defaultLimiter(role: role)
            }
        }
        return next
    }
}

/// The cumulative gain a way adds inside its passband: trim plus driver EQ, on a grid.
enum RoutingBoostGuard {
    static let warnDB = 12.0
    static let errorDB = 18.0
    /// Boost allowed below the lowest safe frequency, in dB (the grid and the float coefficients are good to this).
    static let belowSafeToleranceDB = 0.1

    struct Peak: Equatable {
        var gainDB: Double
        var hz: Double
    }

    /// E21 S15 part 3g (G107): the driver EQ as core bands. Only the kinds that boost (peaking, low shelf, high shelf and
    /// the constant-Q peaking) carry gain; the filters and the notch only cut or pass, so they count as 0 dB here.
    static func guardBands(_ eq: [RoutingEQSection]) -> [n60_eq_band_spec] {
        eq.map { RoutingResponseCore.band($0, skip: ![0, 1, 2, 8].contains($0.type) || $0.gainDB == 0) }
    }

    /// 1/24-octave grid from 20 Hz to the lower of 20 kHz and 0.45 of the rate (the core's octave grid).
    static func grid(sampleRate: Double) -> [Double] {
        RoutingResponseCore.octaveGrid(sampleRate: sampleRate, perOctave: 24)
    }

    /// Magnitude (dB) of a Linkwitz transform at `hz`: the core's pre-warped analog evaluation (Linkwitz 1980; exactly
    /// the response of the bilinear design `N60BiquadDesignLinkwitzTransform`). 0 for an invalid transform or a
    /// frequency outside (0, fs / 2).
    static func linkwitzDB(_ lt: RoutingLinkwitz, atHz hz: Double, sampleRate: Double) -> Double {
        guard lt.isValid(sampleRate: sampleRate) else { return 0 }
        return RoutingResponseCore.linkwitz(lt, sampleRate: sampleRate, frequencies: [hz])?.db.first ?? 0
    }

    /// E8 S16 (G15): the most a linearised way's correction can add. The design caps boost at this figure
    /// (`CrossoverCore.DriverLinearisation.maximumBoostDB`), so the guard counts it as a bound; the compile-time design
    /// is not run during validation.
    static let linearisationBoundDB = CrossoverCore.DriverLinearisation.maximumBoostDB

    /// Driver EQ plus Linkwitz transform (dB) at each of `frequencies`, from the core.
    private static func eqDB(_ way: RoutedWay, frequencies: [Double], sampleRate: Double) -> [Double] {
        let linkwitz = way.linkwitz.flatMap { $0.isValid(sampleRate: sampleRate) ? $0 : nil }
        let core = RoutingResponseCore.Way(bands: guardBands(way.eq), linkwitz: linkwitz)
        guard let sum = RoutingResponseCore.ways([core], sampleRate: sampleRate, frequencies: frequencies) else {
            return [Double](repeating: 0, count: frequencies.count)
        }
        return RoutingResponseCore.magnitudeDB(re: sum.re, im: sum.im, floor: 1e-12)
    }

    private static func linearisationGainDB(_ way: RoutedWay) -> Double {
        way.linearisation != nil ? linearisationBoundDB : 0
    }

    /// An imported FIR's response on `grid` (E8 S16 part 3, G9); zeros when the way has none.
    private static func importedFIRDB(_ way: RoutedWay, count: Int) -> [Double] {
        guard let fir = way.importedFIR else { return [Double](repeating: 0, count: count) }
        return (0..<count).map { fir.guardDB(index: $0, count: count) }
    }

    /// The highest trim-plus-EQ gain inside the way's passband (its high-pass corner to its low-pass corner) and where.
    /// An imported FIR's measured response counts too.
    static func passbandPeak(_ way: RoutedWay, sampleRate: Double) -> Peak {
        let low = way.highPass?.cornerHz ?? 0
        let high = way.lowPass?.cornerHz ?? .infinity
        let fixed = way.trimDB + linearisationGainDB(way)
        let points = grid(sampleRate: sampleRate)
        let eq = eqDB(way, frequencies: points, sampleRate: sampleRate)
        let fir = importedFIRDB(way, count: points.count)
        var peak = 0.0
        let index = n60_eq_grid_peak(points, eq, fir, UInt32(points.count), low, high, 1, &peak)
        if index >= 0 { return Peak(gainDB: fixed + peak, hz: points[Int(index)]) }
        // A passband narrower than the grid step falls back to its lower edge.
        let hz = min(max(low, 20), 20_000)
        let atEdge = eqDB(way, frequencies: [hz], sampleRate: sampleRate)[0]
        return Peak(gainDB: fixed + atEdge + (way.importedFIR?.peakGainDB ?? 0), hz: hz)
    }

    /// The largest EQ (and imported FIR) boost (trim excluded: it is not frequency selective) below `safeHz`, and where.
    /// nil when none.
    static func boostBelowSafe(_ way: RoutedWay, safeHz: Double, sampleRate: Double) -> Peak? {
        let points = grid(sampleRate: sampleRate)
        let eq = eqDB(way, frequencies: points, sampleRate: sampleRate)
        let fir = importedFIRDB(way, count: points.count)
        var peak = 0.0
        let index = n60_eq_grid_peak(points, eq, fir, UInt32(points.count), -.infinity, safeHz, 0, &peak)
        guard index >= 0, peak > belowSafeToleranceDB else { return nil }
        return Peak(gainDB: peak, hz: points[Int(index)])
    }
}

extension SpeakerRoutingConfiguration {
    /// E8 S13: boost-guard errors (above +18 dB in the passband, or any boost below the lowest safe frequency).
    func boostErrors(sampleRate: Double) -> [SpeakerRoutingError] {
        var out: [SpeakerRoutingError] = []
        for speaker in speakers {
            for way in speaker.ways {
                let name = way.name.isEmpty ? way.id.uuidString : way.name
                let peak = RoutingBoostGuard.passbandPeak(way, sampleRate: sampleRate)
                if peak.gainDB > RoutingBoostGuard.errorDB {
                    out.append(.boostTooHigh(way: name, gainDB: peak.gainDB, atHz: peak.hz))
                }
                if way.role != nil, let safe = way.effectiveLowestSafeHz,
                   let below = RoutingBoostGuard.boostBelowSafe(way, safeHz: safe, sampleRate: sampleRate) {
                    out.append(.boostBelowSafe(way: name, gainDB: below.gainDB, atHz: below.hz, safeHz: safe))
                }
            }
        }
        return out
    }

    /// E36 S14 (G86): while a converted driver's type is unconfirmed, validation holds it only to the old crossover's
    /// corner. An edit may not add a boost below the type's normal limit; one the way already had keeps playing.
    func newBoostsBelowNormalLimit(over old: SpeakerRoutingConfiguration, sampleRate: Double) -> [SpeakerRoutingError] {
        let before = Dictionary(old.speakers.flatMap(\.ways).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return speakers.flatMap(\.ways).compactMap { way in
            guard way.roleInferred == true, way.inheritedLowestSafeHz != nil, let safe = way.declaredLowestSafeHz,
                  let earlier = before[way.id],
                  way.eq != earlier.eq || way.linkwitz != earlier.linkwitz || way.importedFIR != earlier.importedFIR
            else { return nil }
            func boost(_ way: RoutedWay) -> (gainDB: Double, hz: Double)? {
                RoutingBoostGuard.boostBelowSafe(way, safeHz: safe, sampleRate: sampleRate).map { ($0.gainDB, $0.hz) }
            }
            // Each added band alone, so a second boost cannot hide under a larger one the way already has.
            let added = way.eq.enumerated().filter { !earlier.eq.contains($0.element) }.compactMap {
                index, section -> (gainDB: Double, hz: Double)? in
                var alone = way
                (alone.eq, alone.linkwitz) = ([section], nil)
                var replaced = alone
                // With no band added or removed, the one in the same place is what this one was edited from.
                replaced.eq = way.eq.count == earlier.eq.count && earlier.eq[index].type == section.type
                    ? [earlier.eq[index]]
                    : earlier.eq.filter { $0.type == section.type && $0.frequencyHz == section.frequencyHz }
                guard let now = boost(alone), now.gainDB > (boost(replaced)?.gainDB ?? 0) else { return nil }
                return now
            }.first
            let whole = boost(way).flatMap { now in now.gainDB > (boost(earlier)?.gainDB ?? 0) + 0.01 ? now : nil }
            guard let found = added ?? whole else { return nil }
            return .boostBelowSafe(
                way: way.name.isEmpty ? way.id.uuidString : way.name, gainDB: found.gainDB, atHz: found.hz, safeHz: safe)
        }
    }

    /// E8 S13: boost warnings (above +12 dB in the passband, not yet an error).
    func boostWarnings(sampleRate: Double) -> [SpeakerRoutingWarning] {
        var out: [SpeakerRoutingWarning] = []
        for speaker in speakers {
            for way in speaker.ways {
                let peak = RoutingBoostGuard.passbandPeak(way, sampleRate: sampleRate)
                if peak.gainDB > RoutingBoostGuard.warnDB, peak.gainDB <= RoutingBoostGuard.errorDB {
                    out.append(.boostHigh(way: way.name.isEmpty ? way.id.uuidString : way.name, gainDB: peak.gainDB, atHz: peak.hz))
                }
            }
        }
        return out
    }
}
