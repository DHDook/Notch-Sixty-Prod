import Foundation

/// The trim, delay and polarity every output plays with, now and before a Full setup run, in whichever form the setup holds
/// them: the ways of a speaker routing, the calibration of a device profile, or the feeds of a stereo pair (E39 S6g).
///
/// New speakers are compiled without trims, or with those from before the run. `keeping` gives them the ones in use, so that
/// Next never makes an output louder; the Alignment step then replaces them:
/// - A speaker that stays on its output keeps everything it plays with.
/// - One that goes back to its output from before the run has its earlier values, but not a higher trim than now.
/// - Any other gets the lowest trim of the speaker and of the output, and never a boost. One of the two that does not play
///   now counts with its trim from before the run.
///
/// The limiter and the power limit that protect a driver go the same way, the strictest one winning (E39 S6h, G110). A
/// speaker with one output that stays where it is keeps that whole way: its filters, EQ and FIR as well. A device profile
/// and a stereo pair hold no limiter, so a speaker or an output that would go on playing without its own is refused.
///
/// Control plane only: values are copied and compared, nothing is computed from audio.
struct PlayedLevels {
    private enum Source: Equatable {
        case speaker(OutputProgramRole)
        case lane(Int)
        case sub(Int)

        init(_ source: RoutingSource, _ layout: OutputProgramLayout) {
            switch source.kind {
            case .sub: self = .sub(source.index)
            case .program:
                // The same lane is another speaker in another layout.
                let roles = layout.roles.filter { $0 != .lowFrequencyEffects }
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
        /// Whether `way` is its speaker's only one, and that speaker's phase compensation.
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

    init(now: SpeakerSetupState, before: SpeakerSetupState?, deviceNames: [String: String] = [:]) {
        self.now = Self.outputs(of: now)
        self.before = before.map(Self.outputs) ?? []
        self.deviceNames = deviceNames
    }

    /// The layout a routing's lanes belong to. A routing alone (no profile and no arrangement) says nothing about it, so a
    /// lane past the known layout widens it to the smallest one that has the lane (G111).
    private static func layout(of routing: SpeakerRoutingConfiguration, known: OutputProgramLayout) -> OutputProgramLayout {
        func lanes(_ layout: OutputProgramLayout) -> Int { layout.roles.filter { $0 != .lowFrequencyEffects }.count }
        let used = (routing.speakers.filter { $0.source.kind == .program }.map(\.source.index).max() ?? 0) + 1
        guard used > lanes(known) else { return known }
        return OutputProgramLayout.allCases.filter { lanes($0) >= used }.min { lanes($0) < lanes($1) } ?? known
    }

    private static func outputs(of setup: SpeakerSetupState) -> [Output] {
        let profile = (setup.outputDeviceProfile.value ?? nil).flatMap { $0.enabled ? $0 : nil }
        if let routing = setup.routing.value ?? nil, routing.enabled {
            let layout = layout(
                of: routing, known: profile?.programLayout ?? (setup.arrangement.value ?? nil)?.layout ?? .stereo)
            return routing.speakers.flatMap { speaker in
                speaker.ways.map { way in
                    Output(source: Source(speaker.source, layout), endpoint: way.endpoint, level: Level(
                        trimDB: way.trimDB, delayMilliseconds: way.delayMilliseconds, polarityInverted: way.polarityInverted),
                        way: way, isWholeSpeaker: speaker.ways.count == 1, phaseCompensation: speaker.phaseCompensation)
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

    private func kept(_ source: Source, at endpoint: PhysicalOutputEndpoint, compiled: Level) -> Kept {
        if let same = now.first(where: { $0.source == source && $0.endpoint == endpoint }) { return Kept(level: same.level) }
        let playing = now.filter { $0.source == source || $0.endpoint == endpoint }.map(\.level.trimDB)
        if let same = before.first(where: { $0.source == source && $0.endpoint == endpoint }) {
            var level = same.level
            level.trimDB = ([level.trimDB] + playing).min() ?? level.trimDB
            return Kept(level: level, idle: same)
        }
        var level = compiled
        let quietest = idle(source, endpoint).min { $0.level.trimDB < $1.level.trimDB }
        if let lowest = (playing + [quietest?.level.trimDB].compactMap { $0 }).min() {
            level.trimDB = min(compiled.trimDB, lowest, 0)
        }
        return Kept(level: level, idle: quietest?.level.trimDB == level.trimDB && !playing.contains(level.trimDB) ? quietest : nil)
    }

    /// The outputs whose protection the speaker `source` takes to `endpoint`: the same one, else those of the speaker and of
    /// the output, now and before the run.
    private func compared(_ source: Source, at endpoint: PhysicalOutputEndpoint) -> (now: [Output], before: [Output]) {
        if let same = now.first(where: { $0.source == source && $0.endpoint == endpoint }) { return ([same], []) }
        return (now.filter { $0.source == source || $0.endpoint == endpoint },
                idle(source, endpoint) + before.filter { $0.source == source && $0.endpoint == endpoint })
    }

    /// The strictest protection of everything `compared` names, and of the new way itself: the lowest ceiling, with the
    /// true-peak guard when any of them has it.
    private func protection(
        _ source: Source, _ way: RoutedWay
    ) -> (limiter: RoutingLimiter?, power: RoutingPowerLimit?, isDeclined: Bool?) {
        let others = compared(source, at: way.endpoint)
        let ways = [way] + (others.now + others.before).compactMap(\.way)
        let limiters = ways.compactMap(\.limiter)
        var limiter = limiters.min { $0.ceilingDB < $1.ceilingDB }
        if limiters.contains(where: \.truePeakGuard) { limiter?.truePeakGuard = true }
        let limits = ways.compactMap(\.powerLimit)
        var power = limits.min { $0.levelDB < $1.levelDB }
        if let shortest = limits.map(\.timeConstantMilliseconds).min() { power?.timeConstantMilliseconds = shortest }
        return (limiter, power, limiter == nil ? ways.contains { $0.limiterDeclined == true } ? true : way.limiterDeclined : nil)
    }

    // MARK: The three forms

    func keeping(in compiled: SpeakerRoutingConfiguration?, _ layout: OutputProgramLayout) throws -> SpeakerRoutingConfiguration? {
        guard var routing = compiled, routing.enabled else { return compiled }
        for s in routing.speakers.indices {
            let source = Source(routing.speakers[s].source, layout)
            if routing.speakers[s].ways.count == 1, let same = now.first(where: {
                $0.source == source && $0.endpoint == routing.speakers[s].ways[0].endpoint && $0.isWholeSpeaker
            }), let way = same.way {
                routing.speakers[s].ways[0] = way
                routing.speakers[s].phaseCompensation = same.phaseCompensation
                continue
            }
            for w in routing.speakers[s].ways.indices {
                var way = routing.speakers[s].ways[w]
                let level = kept(source, at: way.endpoint, compiled: Level(
                    trimDB: way.trimDB, delayMilliseconds: way.delayMilliseconds, polarityInverted: way.polarityInverted)).level
                way.trimDB = level.trimDB
                way.delayMilliseconds = level.delayMilliseconds
                way.polarityInverted = level.polarityInverted
                (way.limiter, way.powerLimit, way.limiterDeclined) = protection(source, routing.speakers[s].ways[w])
                routing.speakers[s].ways[w] = way
            }
        }
        return routing
    }

    func keeping(in compiled: OutputDeviceProfileConfiguration?) throws -> OutputDeviceProfileConfiguration? {
        guard var profile = compiled, profile.enabled else { return compiled }
        for i in profile.speakerAssignments.indices {
            let main = profile.speakerAssignments[i]
            var own = main.calibration ?? SemanticSpeakerCalibration()
            let level = try fitting(
                kept(.speaker(main.role), at: main.destination, compiled: Level(
                    trimDB: own.trimDB, delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted)),
                SemanticSpeakerCalibration.trimRangeDB, SemanticSpeakerCalibration.delayRangeMilliseconds, main.role.displayName,
                .speaker(main.role), main.destination)
            own.trimDB = level.trimDB
            own.delayMilliseconds = level.delayMilliseconds
            own.polarityInverted = level.polarityInverted
            if main.calibration != nil || own != SemanticSpeakerCalibration() { profile.speakerAssignments[i].calibration = own }
        }
        for i in profile.subwooferAssignments.indices {
            let sub = profile.subwooferAssignments[i]
            var own = sub.calibration ?? PhysicalSubwooferCalibration()
            let level = try fitting(
                kept(.sub(Int(sub.index)), at: sub.destination, compiled: Level(
                    trimDB: own.gainDB, delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted)),
                PhysicalSubwooferCalibration.gainRangeDB, PhysicalSubwooferCalibration.delayRangeMilliseconds,
                "Subwoofer \(sub.index + 1)", .sub(Int(sub.index)), sub.destination)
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
                    trimDB: own.trimDB, delayMilliseconds: own.delayMs, polarityInverted: own.polarityInverted)),
                SpeakerFeedCalibration.trimRangeDB, SpeakerFeedCalibration.delayRangeMs, role.displayName, .speaker(role),
                endpoint)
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
        _ endpoint: PhysicalOutputEndpoint
    ) throws -> Level {
        var level = kept.level
        func protected(_ output: Output) -> Bool { output.way?.limiter != nil || output.way?.powerLimit != nil }
        let others = compared(source, at: endpoint)
        if let output = (others.now + others.before).first(where: protected) {
            let held = "its own \(output.way?.limiter != nil ? "limiter" : "power limit"), which the chosen speakers cannot hold, "
                + "so nothing was changed. "
            throw SystemSetupFlowModel.SystemSetupApplyError(others.now.contains(where: protected)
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

    private func outputName(_ endpoint: PhysicalOutputEndpoint) -> String {
        "Output \(endpoint.channelIndex + 1) of \(deviceNames[endpoint.deviceUID] ?? "the output device")"
    }
}
