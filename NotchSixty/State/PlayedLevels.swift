import Foundation

/// The trim, delay and polarity every output plays with, now and before a Full setup run, in whichever form the setup holds
/// them: the ways of a speaker routing, the calibration of a device profile, or the feeds of a stereo pair (E39 S6g).
///
/// New speakers are compiled without trims, or with those from before the run. `keeping` gives them the ones in use, so that
/// Next never makes an output louder; the Alignment step then replaces them:
/// - A speaker that stays on its output keeps everything it plays with.
/// - One that goes back to its output from before the run has its earlier values, but not a higher trim than now.
/// - Any other gets the lowest trim of the speaker and of the output, and never a boost. One of the two that does not play
///   now counts with its trim from before the run. In a stored arrangement (`followsSpeakers`, G170) it keeps the
///   speaker's own delay and polarity, never those of another speaker's output, and `resetNote` names one that could not.
///
/// A subwoofer's number is only its place in the list, so a subwoofer is told by its output (`subwoofer(at:)`).
///
/// The limiter and the power limit that protect a driver go the same way, the strictest one winning (E39 S6h, G110). A
/// speaker with one output that stays where it is keeps that whole way: its filters, EQ and FIR as well. One that moves
/// takes its EQ, Linkwitz transform, linearisation, FIR and filters along (S6i, G110), when it has as many ways there. A
/// device profile and a stereo pair hold none of these, so a speaker that would go on playing without its own is refused.
///
/// Control plane only: values are copied and compared, nothing is computed from audio.
struct PlayedLevels {
    private enum Source: Equatable {
        case speaker(OutputProgramRole)
        case lane(Int)
        case sub(Int)

        /// `roles`: the speaker each program lane plays.
        init(_ source: RoutingSource, _ roles: [OutputProgramRole]) {
            switch source.kind {
            case .sub: self = .sub(source.index)
            case .program:
                // The same lane is another speaker in another layout.
                self = roles.indices.contains(source.index) ? .speaker(roles[source.index]) : .lane(source.index)
            }
        }
    }

    private struct Level {
        var trimDB = 0.0
        var delayMilliseconds = 0.0
        var polarityInverted = false
    }

    private struct Output {
        var source: Source
        var endpoint: PhysicalOutputEndpoint
        var level: Level
        /// The routing's way, for an output that a routing plays.
        var way: RoutedWay?
        /// The way's speaker, its place in it, whether it is the only one, and the speaker's phase compensation.
        var speaker: UUID?
        var index = 0
        var isWholeSpeaker = false
        var phaseCompensation: CrossoverPhaseCompensation?
    }

    /// A level, and the output from before the run its cut comes from when nothing plays there now.
    private struct Kept {
        var level: Level
        var idle: Output?
    }

    private let now: [Output]
    private let before: [Output]
    private let deviceNames: [String: String]
    private let followsSpeakers: Bool
    /// An edit that knows which speaker it moved: the new output to the one the speaker played on.
    private let moved: [PhysicalOutputEndpoint: PhysicalOutputEndpoint]

    /// `played`: what this run played before, newest first. A speaker that was aligned in the run and switched off since
    /// counts with its aligned level, not with the one from before the run (G110). `followsSpeakers`: the speakers are
    /// compiled from an arrangement on a device that plays now, so a moved one is the same physical speaker.
    init(
        now: SpeakerSetupState, before: SpeakerSetupState?, played: [SpeakerSetupState] = [],
        deviceNames: [String: String] = [:], followsSpeakers: Bool = false,
        moved: [PhysicalOutputEndpoint: PhysicalOutputEndpoint] = [:]
    ) {
        self.now = Self.outputs(of: now)
        var earlier: [Output] = []
        for setup in played + [before].compactMap({ $0 }) {
            let older = Self.outputs(of: setup)
            earlier += older.filter { output in
                !earlier.contains { $0.source == output.source || $0.endpoint == output.endpoint }
            }
        }
        self.before = earlier
        self.deviceNames = deviceNames
        self.followsSpeakers = followsSpeakers
        self.moved = moved
    }

    /// The speaker each lane of a routing plays: its own layout's, or an enabled profile's, as the graph numbers them (S6c,
    /// G23). An earlier routing with neither left the LFE out. It says nothing about its layout when no arrangement does,
    /// so a lane past the known one widens it to the smallest that has the lane (G111).
    private static func roles(
        of routing: SpeakerRoutingConfiguration, profile: OutputDeviceProfileConfiguration?, arranged: OutputProgramLayout?
    ) -> [OutputProgramRole] {
        if let own = routing.programLayout ?? profile?.programLayout { return own.roles }
        return earlierLayout(of: routing, known: arranged ?? .stereo).roles.filter { $0 != .lowFrequencyEffects }
    }

    private static func earlierLayout(
        of routing: SpeakerRoutingConfiguration, known: OutputProgramLayout
    ) -> OutputProgramLayout {
        func lanes(_ layout: OutputProgramLayout) -> Int { layout.roles.filter { $0 != .lowFrequencyEffects }.count }
        let used = (routing.speakers.filter { $0.source.kind == .program }.map(\.source.index).max() ?? 0) + 1
        guard used > lanes(known) else { return known }
        return OutputProgramLayout.allCases.filter { lanes($0) >= used }.min { lanes($0) < lanes($1) } ?? known
    }

    private static func outputs(of setup: SpeakerSetupState) -> [Output] {
        let profile = (setup.outputDeviceProfile.value ?? nil).flatMap { $0.enabled ? $0 : nil }
        if let routing = setup.routing.value ?? nil, routing.enabled {
            let roles = roles(of: routing, profile: profile, arranged: (setup.arrangement.value ?? nil)?.layout)
            return routing.speakers.flatMap { speaker in
                speaker.ways.enumerated().map { index, way in
                    Output(source: Source(speaker.source, roles), endpoint: way.endpoint, level: Level(
                        trimDB: way.trimDB, delayMilliseconds: way.delayMilliseconds, polarityInverted: way.polarityInverted),
                        way: way, speaker: speaker.id, index: index, isWholeSpeaker: speaker.ways.count == 1, phaseCompensation: speaker.phaseCompensation)
                }
            }
        }
        if let profile {
            return profile.speakerAssignments.map { main in
                let own = main.calibration ?? SemanticSpeakerCalibration()
                return Output(source: .speaker(main.role), endpoint: main.destination, level: Level(
                    trimDB: own.trimDB, delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted))
            } + profile.subwooferAssignments.map { sub in
                let own = sub.calibration ?? PhysicalSubwooferCalibration()
                return Output(source: .sub(Int(sub.index)), endpoint: sub.destination, level: Level(
                    trimDB: own.gainDB, delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted))
            }
        }
        guard let uid = setup.selectedOutputUID.value ?? nil else { return [] }
        let feeds = (setup.stereoAlignment.value ?? nil) ?? StereoBassAlignment()
        return [(OutputProgramRole.frontLeft, feeds.left), (.frontRight, feeds.right)].enumerated().map { channel, feed in
            Output(source: .speaker(feed.0), endpoint: PhysicalOutputEndpoint(deviceUID: uid, channelIndex: UInt32(channel)),
                   level: Level(trimDB: feed.1.trimDB, delayMilliseconds: feed.1.delayMs, polarityInverted: feed.1.polarityInverted))
        }
    }

    /// The outputs from before the run that count because their speaker or their output does not play now, for example after
    /// a step without the subwoofer.
    private func idle(_ source: Source, _ endpoint: PhysicalOutputEndpoint) -> [Output] {
        let speakerPlays = now.contains { $0.source == source }, outputPlays = now.contains { $0.endpoint == endpoint }
        return before.filter { (!speakerPlays && $0.source == source) || (!outputPlays && $0.endpoint == endpoint) }
    }

    /// What can be at a subwoofer output of the new setup. `output` is the subwoofer that is there, nil when that cannot be
    /// told; `involved` are those whose levels count, `candidates` all it can be, also ones switched off during the run.
    private struct Sub {
        var output: Output?
        var involved: [Output] = []
        var candidates: [Output] = []
        /// The one whose driver settings go to the output: `output`, or any of `involved` when they all have the same ones and
        /// none of the new outputs is an added subwoofer.
        var settings: Output?
        /// Driver settings are at stake and it cannot be told where they go.
        var isUntold = false
    }

    private static func hasSameSettings(_ one: Output, _ other: Output) -> Bool {
        let a = one.way, b = other.way
        return (a?.eq ?? []) == (b?.eq ?? []) && a?.linkwitz == b?.linkwitz && a?.linearisation == b?.linearisation
            && a?.importedFIR == b?.importedFIR && a?.highPass == b?.highPass && a?.lowPass == b?.lowPass
    }

    /// The subwoofer at `endpoint`: the one an edit moved there, else the one that plays there, else the one of this number
    /// that played there before the run, else the only one that left its output when this is the only new one.
    /// `compiled`: the subwoofer outputs of the new setup. nil for a main speaker, which its role names.
    private func subwoofer(at endpoint: PhysicalOutputEndpoint, _ source: Source, compiled: [PhysicalOutputEndpoint]) -> Sub? {
        guard Self.subNumber(source) != nil else { return nil }
        let playing = (now.contains { Self.subNumber($0.source) != nil } ? now : before)
            .filter { Self.subNumber($0.source) != nil }
        let known = moved[endpoint].flatMap { from in playing.first { $0.endpoint == from } }
            ?? playing.first { $0.endpoint == endpoint }
            ?? before.first { $0.source == source && $0.endpoint == endpoint }
        if let known { return Sub(output: known, involved: [known], candidates: [known], settings: known) }
        let vacated = playing.filter { !compiled.contains($0.endpoint) }
        // With them, one that was switched off during the run while another played on: it can be the one on a new output.
        let candidates = vacated + before.filter { old in
            Self.subNumber(old.source) != nil && !compiled.contains(old.endpoint)
                && !playing.contains { $0.source == old.source || $0.endpoint == old.endpoint }
        }
        let fresh = compiled.filter { new in !playing.contains { $0.endpoint == new } }
        if candidates.count == 1, fresh.count == 1 {
            return Sub(output: candidates[0], involved: candidates, candidates: candidates, settings: candidates[0])
        }
        let shared = candidates.first.flatMap { first in
            fresh.count <= candidates.count && candidates.allSatisfy { Self.hasSameSettings($0, first) } ? first : nil
        }
        let isSet = candidates.contains {
            $0.way.map { Self.voicing(of: $0) != nil || $0.highPass != nil || $0.lowPass != nil } ?? false
        }
        // Their levels count by number and output already (`idle`), so only those that played on are `involved`.
        return Sub(
            output: nil, involved: vacated, candidates: candidates, settings: shared, isUntold: shared == nil && isSet)
    }

    /// An edit moved a speaker onto this output, so a match by number says nothing about it.
    private func isMovedSub(_ endpoint: PhysicalOutputEndpoint, _ sub: Sub?) -> Bool { sub != nil && moved[endpoint] != nil }

    /// The delay and polarity a speaker takes to another output: those of its way `index` of `count`, as it plays now or,
    /// when it is off, played last. nil when it is new, has other ways, or is a subwoofer that cannot be told.
    private func carried(_ source: Source, sub: Sub?, index: Int, count: Int) -> Level? {
        guard followsSpeakers else { return nil }
        if let sub { return count == 1 ? sub.output?.level : nil }
        var own = now.filter { $0.source == source }
        if own.isEmpty { own = before.filter { $0.source == source } }
        own.sort { $0.index < $1.index }
        return own.count == count ? own[index].level : nil
    }

    private static func subNumber(_ source: Source) -> Int? {
        if case .sub(let number) = source { return number }
        return nil
    }

    private func kept(
        _ source: Source, at endpoint: PhysicalOutputEndpoint, compiled: Level, carried: Level?, sub: Sub?
    ) -> Kept {
        let isMoved = isMovedSub(endpoint, sub)
        if !isMoved, let same = now.first(where: { $0.source == source && $0.endpoint == endpoint }) {
            return Kept(level: same.level)
        }
        let involved = (sub?.involved ?? []).map(\.level.trimDB)
        // The subwoofer output plays on, under another number.
        let stays = !isMoved && sub != nil && now.contains { $0.endpoint == endpoint && Self.subNumber($0.source) != nil }
        let playing = now.filter { $0.source == source || $0.endpoint == endpoint }.map(\.level.trimDB)
        if !isMoved, !stays, let same = before.first(where: { $0.source == source && $0.endpoint == endpoint }) {
            var level = same.level
            level.trimDB = ([level.trimDB] + playing + involved).min() ?? level.trimDB
            return Kept(level: level, idle: same)
        }
        var level = compiled
        if let carried {
            level.delayMilliseconds = carried.delayMilliseconds
            level.polarityInverted = carried.polarityInverted
        }
        let quietest = idle(source, endpoint).min { $0.level.trimDB < $1.level.trimDB }
        if let lowest = (playing + involved + [quietest?.level.trimDB].compactMap { $0 }).min() {
            level.trimDB = min(compiled.trimDB, lowest, 0)
        }
        return Kept(level: level, idle: quietest?.level.trimDB == level.trimDB && !playing.contains(level.trimDB) ? quietest : nil)
    }

    /// The outputs whose protection the speaker `source` takes to `endpoint`: the same one, else those of the speaker and of
    /// the output, now and before the run.
    private func compared(
        _ source: Source, at endpoint: PhysicalOutputEndpoint, sub: Sub?
    ) -> (now: [Output], before: [Output]) {
        if !isMovedSub(endpoint, sub), let same = now.first(where: { $0.source == source && $0.endpoint == endpoint }) {
            return ([same], [])
        }
        let candidates = sub?.candidates ?? []
        // A main speaker on a subwoofer's old output is not that subwoofer.
        let playingSubs = now.filter { Self.subNumber($0.source) != nil }.map(\.endpoint)
        func isInvolved(_ output: Output) -> Bool {
            Self.subNumber(output.source) != nil && candidates.contains { $0.endpoint == output.endpoint }
        }
        return (now.filter { $0.source == source || $0.endpoint == endpoint || isInvolved($0) },
                idle(source, endpoint) + before.filter { $0.source == source && $0.endpoint == endpoint }
                    + candidates.filter { !playingSubs.contains($0.endpoint) })
    }

    /// The strictest protection of everything `compared` names, and of the new way itself: the lowest ceiling, with the
    /// true-peak guard when any of them has it.
    private func protection(
        _ source: Source, _ way: RoutedWay, sub: Sub?
    ) -> (limiter: RoutingLimiter?, power: RoutingPowerLimit?, isDeclined: Bool?) {
        let others = compared(source, at: way.endpoint, sub: sub)
        let ways = [way] + (others.now + others.before).compactMap(\.way)
        let limiters = ways.compactMap(\.limiter)
        var limiter = limiters.min { $0.ceilingDB < $1.ceilingDB }
        if limiters.contains(where: \.truePeakGuard) { limiter?.truePeakGuard = true }
        let limits = ways.compactMap(\.powerLimit)
        var power = limits.min { $0.levelDB < $1.levelDB }
        if let shortest = limits.map(\.timeConstantMilliseconds).min() { power?.timeConstantMilliseconds = shortest }
        return (limiter, power, limiter == nil ? ways.contains { $0.limiterDeclined == true } ? true : way.limiterDeclined : nil)
    }

    /// The ways the speaker `source` plays with now, or played with last when it is off; the one that has an output of
    /// `endpoints` when several play the same source. Empty when no routing plays it.
    private func ways(_ source: Source, near endpoints: [PhysicalOutputEndpoint]) -> [Output] {
        let own = now.contains { $0.source == source } ? now : before
        let outputs = own.filter { $0.source == source && $0.way != nil }
        guard let speaker = (outputs.first { endpoints.contains($0.endpoint) } ?? outputs.first)?.speaker else { return [] }
        return outputs.filter { $0.speaker == speaker }.sorted { $0.index < $1.index }
    }

    /// The settings that belong to a driver go with its speaker. Filters go along only for a speaker with one way, and only
    /// where the new way has none: between the ways of a crossover they are the crossover's own.
    private static func moveVoicing(of way: RoutedWay, to moved: inout RoutedWay, isWholeSpeaker: Bool) {
        moved.eq = way.eq
        moved.linkwitz = way.linkwitz
        moved.linearisation = way.linearisation
        moved.importedFIR = way.importedFIR
        // E36 S14 (G92): a rebuilt driver nobody named stays unnamed, whatever type the new layout gives its way.
        if isWholeSpeaker, way.rebuiltFromOutput != nil {
            (moved.rebuiltFromOutput, moved.roleInferred) = (way.rebuiltFromOutput, true)
        }
        guard isWholeSpeaker, moved.highPass == nil, moved.lowPass == nil else { return }
        moved.highPass = way.highPass
        moved.lowPass = way.lowPass
        moved.realisation = way.realisation
        if moved.role == nil {
            (moved.role, moved.roleInferred, moved.lowestSafeHz, moved.inheritedLowestSafeHz)
                = (way.role, way.roleInferred, way.lowestSafeHz, way.inheritedLowestSafeHz)
            moved.ownsLowestSafeHz = way.ownsLowestSafeHz
        }
    }

    /// What a way plays with that only a routing can hold, in words; nil for a plain way.
    static func voicing(of way: RoutedWay) -> String? {
        if !way.eq.isEmpty { return "driver EQ" }
        if way.linkwitz != nil { return "Linkwitz transform" }
        if way.linearisation != nil { return "driver linearization" }
        if way.importedFIR != nil { return "imported FIR filter" }
        return nil
    }

    // MARK: What was lost

    /// The speakers `target` plays without the delay and polarity they had, as a note for the user; nil when none does. A
    /// speaker that was removed is not named.
    func resetNote(in target: SpeakerSetupState) -> String? {
        let outputs = Self.outputs(of: target)
        let subs = outputs.filter { Self.subNumber($0.source) != nil }.map(\.endpoint)
        func isSet(_ level: Level) -> Bool { level.delayMilliseconds != 0 || level.polarityInverted }
        var names: [String] = []
        for output in outputs where !isSet(output.level) {
            var had = subwoofer(at: output.endpoint, output.source, compiled: subs)?.involved
                ?? now.filter { $0.source == output.source }
            // Way by way where a main speaker has as many as before; else any of them counts.
            if Self.subNumber(output.source) == nil, had.count == outputs.filter({ $0.source == output.source }).count {
                had = had.filter { $0.index == output.index }
            }
            let name: String
            switch output.source {
            case .speaker(let role): name = role.displayName
            case .sub(let number): name = "Subwoofer \(number + 1)"
            case .lane(let lane): name = "Speaker \(lane + 1)"
            }
            if had.contains(where: { isSet($0.level) }), !names.contains(name) { names.append(name) }
        }
        guard !names.isEmpty else { return nil }
        return "The delay and polarity of \(names.formatted(.list(type: .and))) were reset. Set them or measure again."
    }

    // MARK: The three forms

    func keeping(in compiled: SpeakerRoutingConfiguration?, _ layout: OutputProgramLayout) throws -> SpeakerRoutingConfiguration? {
        guard var routing = compiled, routing.enabled else { return compiled }
        let roles = (routing.programLayout ?? layout).roles
        let subs = routing.speakers.filter { $0.source.kind == .sub }.flatMap { $0.ways.map(\.endpoint) }
        for s in routing.speakers.indices {
            let source = Source(routing.speakers[s].source, roles)
            let first = routing.speakers[s].ways.first?.endpoint
            if routing.speakers[s].ways.count == 1, let first, moved[first] == nil, let same = now.first(where: {
                $0.source == source && $0.endpoint == routing.speakers[s].ways[0].endpoint && $0.isWholeSpeaker
            }), let way = same.way {
                routing.speakers[s].ways[0] = way
                routing.speakers[s].phaseCompensation = same.phaseCompensation
                continue
            }
            // A subwoofer's settings go by its output; when they differ and it cannot be told which is there, nothing is changed.
            let own: [Output]
            if let first, let sub = subwoofer(at: first, source, compiled: subs) {
                if sub.isUntold { throw untoldSettings(sub.candidates) }
                own = sub.settings.flatMap { $0.way != nil && $0.isWholeSpeaker ? $0 : nil }.map { [$0] } ?? []
            } else {
                own = ways(source, near: routing.speakers[s].ways.map(\.endpoint))
            }
            let moves = own.count == routing.speakers[s].ways.count
            if moves, own.count == 1 { routing.speakers[s].phaseCompensation = own.first?.phaseCompensation }
            for w in routing.speakers[s].ways.indices {
                var way = routing.speakers[s].ways[w]
                let sub = subwoofer(at: way.endpoint, source, compiled: subs)
                let level = kept(source, at: way.endpoint, compiled: Level(
                    trimDB: way.trimDB, delayMilliseconds: way.delayMilliseconds, polarityInverted: way.polarityInverted),
                    carried: carried(source, sub: sub, index: w, count: routing.speakers[s].ways.count), sub: sub).level
                way.trimDB = level.trimDB
                way.delayMilliseconds = level.delayMilliseconds
                way.polarityInverted = level.polarityInverted
                (way.limiter, way.powerLimit, way.limiterDeclined) = protection(source, routing.speakers[s].ways[w], sub: sub)
                if moves, let played = own[w].way {
                    Self.moveVoicing(of: played, to: &way, isWholeSpeaker: own.count == 1)
                }
                routing.speakers[s].ways[w] = way
            }
        }
        return routing
    }

    func keeping(in compiled: OutputDeviceProfileConfiguration?) throws -> OutputDeviceProfileConfiguration? {
        guard var profile = compiled, profile.enabled else { return compiled }
        let subs = profile.subwooferAssignments.map(\.destination)
        for i in profile.speakerAssignments.indices {
            let main = profile.speakerAssignments[i]
            var own = main.calibration ?? SemanticSpeakerCalibration()
            let level = try fitting(
                kept(.speaker(main.role), at: main.destination, compiled: Level(
                    trimDB: own.trimDB, delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted),
                    carried: carried(.speaker(main.role), sub: nil, index: 0, count: 1), sub: nil),
                SemanticSpeakerCalibration.trimRangeDB, SemanticSpeakerCalibration.delayRangeMilliseconds, main.role.displayName,
                .speaker(main.role), main.destination, sub: nil)
            own.trimDB = level.trimDB
            own.delayMilliseconds = level.delayMilliseconds
            own.polarityInverted = level.polarityInverted
            if main.calibration != nil || own != SemanticSpeakerCalibration() { profile.speakerAssignments[i].calibration = own }
        }
        for i in profile.subwooferAssignments.indices {
            let sub = profile.subwooferAssignments[i]
            var own = sub.calibration ?? PhysicalSubwooferCalibration()
            let there = subwoofer(at: sub.destination, .sub(Int(sub.index)), compiled: subs)
            let level = try fitting(
                kept(.sub(Int(sub.index)), at: sub.destination, compiled: Level(
                    trimDB: own.gainDB, delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted),
                    carried: carried(.sub(Int(sub.index)), sub: there, index: 0, count: 1), sub: there),
                PhysicalSubwooferCalibration.gainRangeDB, PhysicalSubwooferCalibration.delayRangeMilliseconds,
                "Subwoofer \(sub.index + 1)", .sub(Int(sub.index)), sub.destination, sub: there)
            own.gainDB = level.trimDB
            own.delayMilliseconds = level.delayMilliseconds
            own.polarityInverted = level.polarityInverted
            if sub.calibration != nil || own != PhysicalSubwooferCalibration() { profile.subwooferAssignments[i].calibration = own }
        }
        return profile
    }

    func keeping(in stored: StereoBassAlignment?, on uid: String) throws -> StereoBassAlignment? {
        var alignment = stored ?? StereoBassAlignment()
        func feed(_ role: OutputProgramRole, _ channel: UInt32, _ own: SpeakerFeedCalibration) throws -> SpeakerFeedCalibration {
            let endpoint = PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
            let level = try fitting(
                kept(.speaker(role), at: endpoint, compiled: Level(
                    trimDB: own.trimDB, delayMilliseconds: own.delayMs, polarityInverted: own.polarityInverted),
                    carried: carried(.speaker(role), sub: nil, index: 0, count: 1), sub: nil),
                SpeakerFeedCalibration.trimRangeDB, SpeakerFeedCalibration.delayRangeMs, role.displayName, .speaker(role),
                endpoint, sub: nil)
            return SpeakerFeedCalibration(
                trimDB: level.trimDB, delayMs: level.delayMilliseconds, polarityInverted: level.polarityInverted)
        }
        alignment.left = try feed(.frontLeft, 0, alignment.left)
        alignment.right = try feed(.frontRight, 1, alignment.right)
        return stored == nil && alignment.left.isIdentity && alignment.right.isIdentity ? nil : alignment
    }

    /// The forms hold different ranges. A boost that does not fit is reduced; raising a cut or shortening one delay would
    /// change the sound for the worse, so it is refused. So is a speaker or an output that would lose its limiter or its
    /// power limit, on another device as well.
    private func fitting(
        _ kept: Kept, _ trims: ClosedRange<Double>, _ delays: ClosedRange<Double>, _ name: String, _ source: Source,
        _ endpoint: PhysicalOutputEndpoint, sub: Sub?
    ) throws -> Level {
        var level = kept.level
        func protected(_ output: Output) -> Bool { output.way?.limiter != nil || output.way?.powerLimit != nil }
        /// EQ and the rest go with the speaker, so what another speaker played on this output does not count (G110).
        let there = sub?.candidates ?? []
        func voiced(_ output: Output) -> Bool {
            (output.source == source || there.contains { $0.endpoint == output.endpoint })
                && output.isWholeSpeaker && output.way.flatMap(Self.voicing) != nil
        }
        let others = compared(source, at: endpoint, sub: sub)
        let isPlaying = now.contains { $0.source == source }
        if let output = (others.now + others.before).first(where: protected)
            ?? (isPlaying ? others.now : others.before).first(where: voiced) {
            let kind = output.way?.limiter != nil ? "limiter" : output.way?.powerLimit != nil ? "power limit"
                : output.way.flatMap(Self.voicing) ?? "settings"
            let held = "its own \(kind), which the chosen speakers cannot hold, "
                + "so nothing was changed. "
            throw SystemSetupFlowModel.SystemSetupApplyError(others.now.contains { protected($0) || voiced($0) }
                ? "\(outputName(output.endpoint)) plays with \(held)If its driver does not need it, switch it off in the "
                    + "routing matrix on the Speakers page first."
                : "\(outputName(output.endpoint)) played with \(held)Cancel the setup to get it back. If its driver does not "
                    + "need it, switch it off in the routing matrix on the Speakers page and start again.")
        }
        guard level.trimDB >= trims.lowerBound, delays.contains(level.delayMilliseconds) else {
            let held = "a level of \(level.trimDB.formatted()) dB and a delay of \(level.delayMilliseconds.formatted()) ms"
            let limits = "The chosen speakers can hold at least \(trims.lowerBound.formatted()) dB and at most "
                + "\(delays.upperBound.formatted()) ms, so nothing was changed. "
            guard let idle = kept.idle else {
                throw SystemSetupFlowModel.SystemSetupApplyError(
                    "\(name) plays with \(held). \(limits)Change them on the Output Routing page first.")
            }
            // Nothing plays there now: the level is the one from before this setup, and Cancel brings it back.
            throw SystemSetupFlowModel.SystemSetupApplyError(
                "\(outputName(idle.endpoint)) played with \(held) before this setup, and \(name) would use that level. "
                    + "\(limits)Cancel the setup and change them on the Output Routing page first.")
        }
        level.trimDB = min(level.trimDB, trims.upperBound)
        return level
    }

    private func untoldSettings(_ candidates: [Output]) -> SystemSetupFlowModel.SystemSetupApplyError {
        let outputs = candidates.map { outputName($0.endpoint) }.formatted(.list(type: .and))
        return SystemSetupFlowModel.SystemSetupApplyError(
            "The subwoofer settings on \(outputs) cannot all be kept, because which subwoofer moves where cannot be told, "
                + "so nothing was changed. " + (candidates.allSatisfy { one in
                    now.contains { $0.endpoint == one.endpoint && Self.subNumber($0.source) != nil }
                }
                    ? "Move each subwoofer on the Output Routing page, or switch its EQ and filters off in the routing "
                        + "matrix on the Speakers page first."
                    : "Cancel the setup to get the earlier subwoofers back, then move each one on the Output Routing page."))
    }

    private func outputName(_ endpoint: PhysicalOutputEndpoint) -> String {
        "Output \(endpoint.channelIndex + 1) of \(deviceNames[endpoint.deviceUID] ?? "the output device")"
    }
}
