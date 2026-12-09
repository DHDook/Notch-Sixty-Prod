import Foundation

/// What the routing is validated against: the program layout's lanes, the bass-managed subwoofers and the device rate.
struct SpeakerRoutingContext: Equatable, Sendable {
    var programLanes: Int
    var subwoofers: Int
    var sampleRate: Double
    /// E8 S12: hold ways that have a role to their lowest safe frequency. Swift sets it from `e8.active-commissioning`;
    /// off, the role rules do not run and validation is exactly as before.
    var enforceDriverRoles = false
    /// E8 S16 (G11): low-latency (video) mode is on, so linear-phase ways render as IIR. Only reported when
    /// `enforceDriverRoles` is on (the `e8.active-commissioning` checks).
    var lowLatency = false
}

enum SpeakerRoutingError: Equatable, Sendable {
    case noSpeakers
    case speakerWayCount(speaker: String, count: Int)
    case sourceOutOfRange(RoutingSource)
    /// The same physical output is claimed by two ways.
    case endpointReused(PhysicalOutputEndpoint)
    case channelCap(lanes: Int)
    case invalidFilter(way: String, reason: String)
    case invalidTrim(way: String)
    case invalidDelay(way: String)
    case invalidEQ(way: String)
    case invalidLimiter(way: String)
    /// The way's linearisation capture is malformed (lengths differ, too few points, not ascending, not finite).
    case invalidLinearisation(way: String)
    case matrixGainOutOfRange
    /// A destination would need more than the 8 entries a ROUTE destination holds.
    case tooManyEntries(PhysicalOutputEndpoint)
    case invalidSampleRate
    /// E8 S12: a way with a lowest safe frequency has no high-pass.
    case driverHighPassMissing(way: String, role: DriverRole, safeHz: Double)
    /// E8 S12: the high-pass corner sits below the way's lowest safe frequency.
    case driverHighPassBelowSafe(way: String, cornerHz: Double, safeHz: Double)
    /// E8 S12: a first-order high-pass is too gentle unless its corner is at least twice the lowest safe frequency.
    case driverHighPassTooGentle(way: String, cornerHz: Double, safeHz: Double)
    /// E8 S13: trim plus EQ add more than +18 dB inside the way's passband.
    case boostTooHigh(way: String, gainDB: Double, atHz: Double)
    /// E8 S13: the driver EQ boosts below the way's lowest safe frequency.
    case boostBelowSafe(way: String, gainDB: Double, atHz: Double, safeHz: Double)
    /// E8 S13: the long-term power limit's level or time constant is out of range.
    case invalidPowerLimit(way: String)
    /// E8 S16: the way's Linkwitz transform has a frequency or Q outside the stage's range.
    case invalidLinkwitz(way: String)
    /// E8 S16: the way's imported FIR is empty, too long, not finite or at another rate than the session.
    case invalidImportedFIR(way: String, reason: String)
    /// E8 S16: an imported FIR cannot share a way with a linear-phase crossover or a linearisation (one FIR stage per way).
    case importedFIRConflict(way: String)
    /// E8 S16: the imported FIR would add more latency than `RoutingImportedFIR.maxLatencyMilliseconds` to every output.
    case importedFIRLatency(way: String, milliseconds: Double)
}

enum SpeakerRoutingWarning: Equatable, Sendable {
    /// Adjacent ways of one speaker leave a band that neither covers.
    case bandGap(speaker: String, lowerHz: Double, upperHz: Double)
    /// Adjacent ways overlap by more than the corners' tolerance.
    case bandOverlap(speaker: String, lowerHz: Double, upperHz: Double)
    /// Linear-phase ways compile as their IIR equivalent until E8 S7.
    case firRealisedAsIIR(way: String)
    case unroutedSource(RoutingSource)
    /// The way's linearisation was left out of the compiled graph.
    case linearisationSkipped(way: String, reason: LinearisationSkipReason)
    /// E8 S13: trim plus EQ add more than +12 dB inside the way's passband.
    case boostHigh(way: String, gainDB: Double, atHz: Double)
    /// E8 S16 (G10): the ways of one speaker sit on outputs of more than one device (`devices` in order of first use),
    /// so their crossover phase depends on the transport's drift compensation unless the clocks are shared.
    case speakerAcrossDevices(speaker: String, devices: [String])
    /// E8 S16: low-latency mode leaves the way's imported FIR out of the compiled graph.
    case importedFIRSkipped(way: String)
    /// E38 S10 (I4): the speaker's phase-compensated ways play minimum phase (its crossovers stay IIR, without C).
    case phaseCompensationSkipped(speaker: String, reason: PhaseCompensationSkipReason)
}

enum LinearisationSkipReason: Equatable, Sendable {
    /// Low-latency (video) mode compiles without driver FIRs.
    case lowLatencyMode
    /// The correction would add more latency than `SpeakerRoutingCompiler.maxLinearisationLatencyMilliseconds`.
    case latencyCap(milliseconds: Double)
    /// The core could not design it, or the realised FIR missed the design by more than the verifier tolerance.
    case designFailed
}

struct SpeakerRoutingValidation: Equatable, Sendable {
    var errors: [SpeakerRoutingError] = []
    var warnings: [SpeakerRoutingWarning] = []
    var isValid: Bool { errors.isEmpty }
}

extension SpeakerRoutingConfiguration {
    /// The output lanes in order: every way's endpoint, then each matrix-only endpoint at first appearance.
    var outputEndpoints: [PhysicalOutputEndpoint] {
        var result: [PhysicalOutputEndpoint] = []
        for way in speakers.flatMap(\.ways) where !result.contains(way.endpoint) { result.append(way.endpoint) }
        for entry in matrix where !result.contains(entry.output) { result.append(entry.output) }
        return result
    }

    func validate(in context: SpeakerRoutingContext) -> SpeakerRoutingValidation {
        var v = SpeakerRoutingValidation()
        guard context.sampleRate.isFinite, context.sampleRate >= 8_000 else {
            v.errors.append(.invalidSampleRate)
            return v
        }
        if speakers.isEmpty { v.errors.append(.noSpeakers) }
        func label(_ speaker: RoutedSpeaker) -> String { speaker.name.isEmpty ? speaker.id.uuidString : speaker.name }
        func label(_ way: RoutedWay) -> String { way.name.isEmpty ? way.id.uuidString : way.name }
        func sourceOK(_ s: RoutingSource) -> Bool {
            s.index >= 0 && s.index < (s.kind == .program ? context.programLanes : context.subwoofers)
        }

        var seen: Set<PhysicalOutputEndpoint> = []
        var reported: Set<PhysicalOutputEndpoint> = []
        var used: Set<RoutingSource> = []
        let nyquistLimit = 0.49 * context.sampleRate
        for speaker in speakers {
            if !sourceOK(speaker.source) { v.errors.append(.sourceOutOfRange(speaker.source)) }
            used.insert(speaker.source)
            if !(1...RoutedSpeaker.maxWays).contains(speaker.ways.count) {
                v.errors.append(.speakerWayCount(speaker: label(speaker), count: speaker.ways.count))
            }
            for way in speaker.ways {
                let name = label(way)
                if !seen.insert(way.endpoint).inserted, reported.insert(way.endpoint).inserted {
                    v.errors.append(.endpointReused(way.endpoint))
                }
                if let lin = way.linearisation, !Self.captureOK(lin.nearField)
                    || !(lin.farField.map(Self.captureOK) ?? true) || !lin.mergeHz.isFinite || lin.mergeHz < 0 {
                    v.errors.append(.invalidLinearisation(way: name))
                }
                for spec in [way.highPass, way.lowPass].compactMap({ $0 }) {
                    if !spec.family.orders.contains(spec.order) {
                        v.errors.append(.invalidFilter(way: name, reason: "order"))
                    } else if !spec.cornerHz.isFinite || spec.cornerHz < 1 || spec.cornerHz > nyquistLimit {
                        v.errors.append(.invalidFilter(way: name, reason: "corner"))
                    }
                }
                if !(-60.0...24.0).contains(way.trimDB) { v.errors.append(.invalidTrim(way: name)) }
                if !way.delayMilliseconds.isFinite || way.delayMilliseconds < 0 { v.errors.append(.invalidDelay(way: name)) }
                if way.eq.count > Int(N60_PEQ_MAX_SECTIONS)
                    || way.eq.contains(where: { !(0...7).contains($0.type) || !(-24.0...24.0).contains($0.gainDB) }) {
                    v.errors.append(.invalidEQ(way: name))
                }
                if let l = way.limiter,
                   !(-20.0...0.0).contains(l.ceilingDB) || ![1, 2, 4].contains(l.oversampling)
                    || !(0.1...50.0).contains(l.attackMilliseconds) || !(5.0...500.0).contains(l.releaseMilliseconds)
                    || !(0.0...20.0).contains(l.lookAheadMilliseconds) {
                    v.errors.append(.invalidLimiter(way: name))
                }
                if let p = way.powerLimit, !p.isValid { v.errors.append(.invalidPowerLimit(way: name)) }
                if let lt = way.linkwitz, !lt.isValid(sampleRate: context.sampleRate) { v.errors.append(.invalidLinkwitz(way: name)) }
                if let fir = way.importedFIR {
                    if let reason = fir.problem(graphRate: context.sampleRate) {
                        v.errors.append(.invalidImportedFIR(way: name, reason: reason))
                    } else if way.linearisation != nil
                                || (way.realisation != .iir && (way.highPass != nil || way.lowPass != nil)) {
                        v.errors.append(.importedFIRConflict(way: name))
                    } else if fir.latencyMilliseconds > RoutingImportedFIR.maxLatencyMilliseconds {
                        v.errors.append(.importedFIRLatency(way: name, milliseconds: fir.latencyMilliseconds))
                    }
                }
            }
            v.warnings += Self.bandWarnings(speaker: label(speaker), ways: speaker.ways)
            if context.enforceDriverRoles { v.errors += Self.driverRoleErrors(speaker.ways, label: label) }
        }
        if context.enforceDriverRoles {
            v.errors += boostErrors(sampleRate: context.sampleRate)
            v.warnings += boostWarnings(sampleRate: context.sampleRate)
        }
        var entriesPerOutput: [PhysicalOutputEndpoint: Int] = [:]
        for speaker in speakers { for way in speaker.ways { entriesPerOutput[way.endpoint, default: 0] += 1 } }
        for entry in matrix {
            if !sourceOK(entry.source) { v.errors.append(.sourceOutOfRange(entry.source)) }
            used.insert(entry.source)
            if !entry.gain.isFinite || abs(entry.gain) > 100 { v.errors.append(.matrixGainOutOfRange) }
            entriesPerOutput[entry.output, default: 0] += 1
        }
        for (endpoint, count) in entriesPerOutput where count > Int(N60_ROUTE_MAX_ENTRIES) {
            v.errors.append(.tooManyEntries(endpoint))
        }
        let lanes = context.programLanes + context.subwoofers + outputEndpoints.count
        if lanes > Self.maxGraphLanes { v.errors.append(.channelCap(lanes: lanes)) }
        if context.enforceDriverRoles {
            for speaker in speakers {
                let devices = Self.deviceUIDs(of: speaker)
                if devices.count > 1 {
                    v.warnings.append(.speakerAcrossDevices(speaker: label(speaker), devices: devices))
                }
                if context.lowLatency {
                    for way in speaker.ways where way.importedFIR != nil { v.warnings.append(.importedFIRSkipped(way: label(way))) }
                    for way in speaker.ways where way.realisation == .fir && (way.highPass != nil || way.lowPass != nil) {
                        v.warnings.append(.firRealisedAsIIR(way: label(way)))
                    }
                }
            }
        }
        // Every sub lane should feed something; unused program lanes are normal (the LFE lane, for one).
        for index in 0..<max(0, context.subwoofers) where !used.contains(.sub(index)) {
            v.warnings.append(.unroutedSource(.sub(index)))
        }
        return v
    }

    /// The device UIDs a speaker's ways output to, in order of first use.
    static func deviceUIDs(of speaker: RoutedSpeaker) -> [String] {
        var result: [String] = []
        for way in speaker.ways where !result.contains(way.endpoint.deviceUID) { result.append(way.endpoint.deviceUID) }
        return result
    }

    /// E8 S12: the role rules for one speaker's ways. A way with no role, or a role with no lowest safe frequency, is exempt.
    static func driverRoleErrors(_ ways: [RoutedWay], label: (RoutedWay) -> String) -> [SpeakerRoutingError] {
        var errors: [SpeakerRoutingError] = []
        for way in ways {
            guard let role = way.role, let safe = way.effectiveLowestSafeHz else { continue }
            guard let hp = way.highPass else {
                errors.append(.driverHighPassMissing(way: label(way), role: role, safeHz: safe))
                continue
            }
            // A driver EQ high-pass section (type 4) also cuts: a migrated tri-amp tweeter gets its upper corner that way.
            let eqCorner = way.eq.filter { $0.type == 4 }.map(\.frequencyHz).max()
            let corner = max(hp.cornerHz, eqCorner ?? 0)
            if corner < safe {
                errors.append(.driverHighPassBelowSafe(way: label(way), cornerHz: corner, safeHz: safe))
            } else if hp.order == 1 && eqCorner == nil && corner < 2 * safe {
                errors.append(.driverHighPassTooGentle(way: label(way), cornerHz: corner, safeHz: safe))
            }
        }
        return errors
    }

    /// E8 S12: the role errors of the whole configuration, used to tell whether an edit introduces a new one.
    var driverRoleErrors: [SpeakerRoutingError] {
        speakers.flatMap { speaker in
            Self.driverRoleErrors(speaker.ways) { $0.name.isEmpty ? $0.id.uuidString : $0.name }
        }
    }

    /// E8 S12: a role for each way from its position and corners, for stored profiles that have none. A speaker with one
    /// way is a subwoofer (sub source) or full range; with several, the way without a high-pass is the woofer, the one
    /// without a low-pass the tweeter and those between midranges. Ways with no filters stay full range.
    func inferredRoles() -> [UUID: DriverRole] {
        var result: [UUID: DriverRole] = [:]
        for speaker in speakers {
            if speaker.ways.count == 1 {
                result[speaker.ways[0].id] = speaker.source.kind == .sub ? .subwoofer : .fullRange
                continue
            }
            for way in speaker.ways {
                switch (way.highPass, way.lowPass) {
                case (nil, nil): result[way.id] = .fullRange
                case (nil, _): result[way.id] = .woofer
                case (_, nil): result[way.id] = .tweeter
                default: result[way.id] = .midrange
                }
            }
        }
        return result
    }

    private static func captureOK(_ c: CrossoverCore.ResponseCapture) -> Bool {
        guard c.frequenciesHz.count == c.levelsDB.count, c.frequenciesHz.count >= 8,
              c.frequenciesHz.allSatisfy({ $0.isFinite && $0 > 0 }), c.levelsDB.allSatisfy(\.isFinite) else { return false }
        return zip(c.frequenciesHz, c.frequenciesHz.dropFirst()).allSatisfy { $0 < $1 }
    }

    /// Adjacent ways sorted by band: the lower way's low-pass corner against the upper way's high-pass corner.
    private static func bandWarnings(speaker: String, ways: [RoutedWay]) -> [SpeakerRoutingWarning] {
        let banded = ways.filter { $0.highPass != nil || $0.lowPass != nil }
        guard banded.count == ways.count, ways.count > 1 else { return [] }
        // Order by the band's lower edge (no high-pass means it starts at the bottom).
        let ordered = ways.sorted { ($0.highPass?.cornerHz ?? 0) < ($1.highPass?.cornerHz ?? 0) }
        var result: [SpeakerRoutingWarning] = []
        for index in 0..<(ordered.count - 1) {
            let lower = ordered[index], upper = ordered[index + 1]
            guard let lp = lower.lowPass?.cornerHz, let hp = upper.highPass?.cornerHz else {
                // An open edge facing a neighbour is an overlap of the whole band.
                result.append(.bandOverlap(speaker: speaker, lowerHz: lower.lowPass?.cornerHz ?? 0,
                                           upperHz: upper.highPass?.cornerHz ?? 0))
                continue
            }
            if hp > lp * 1.001 {
                result.append(.bandGap(speaker: speaker, lowerHz: lp, upperHz: hp))
            } else if hp < lp * 0.999 {
                result.append(.bandOverlap(speaker: speaker, lowerHz: lp, upperHz: hp))
            }
        }
        return result
    }
}
