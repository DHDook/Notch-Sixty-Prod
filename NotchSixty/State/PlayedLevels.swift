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
    }

    private let now: [Output]
    private let before: [Output]

    init(now: SpeakerSetupState, before: SpeakerSetupState?) {
        self.now = Self.outputs(of: now)
        self.before = before.map(Self.outputs) ?? []
    }

    private static func outputs(of setup: SpeakerSetupState) -> [Output] {
        let profile = (setup.outputDeviceProfile.value ?? nil).flatMap { $0.enabled ? $0 : nil }
        if let routing = setup.routing.value ?? nil, routing.enabled {
            let layout = profile?.programLayout ?? (setup.arrangement.value ?? nil)?.layout ?? .stereo
            return routing.speakers.flatMap { speaker in
                speaker.ways.map { way in
                    Output(source: Source(speaker.source, layout), endpoint: way.endpoint, level: Level(
                        trimDB: way.trimDB, delayMilliseconds: way.delayMilliseconds, polarityInverted: way.polarityInverted))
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

    private func kept(_ source: Source, at endpoint: PhysicalOutputEndpoint, compiled: Level) -> Level {
        if let same = now.first(where: { $0.source == source && $0.endpoint == endpoint }) { return same.level }
        let playing = now.filter { $0.source == source || $0.endpoint == endpoint }.map(\.level.trimDB)
        if var same = before.first(where: { $0.source == source && $0.endpoint == endpoint })?.level {
            same.trimDB = ([same.trimDB] + playing).min() ?? same.trimDB
            return same
        }
        var level = compiled
        // A speaker or an output that does not play now, for example after a step without the subwoofer, had its level before
        // the run.
        let speakerPlays = now.contains { $0.source == source }, outputPlays = now.contains { $0.endpoint == endpoint }
        let idle = before.filter { (!speakerPlays && $0.source == source) || (!outputPlays && $0.endpoint == endpoint) }
            .map(\.level.trimDB)
        if let lowest = (playing + idle).min() { level.trimDB = min(compiled.trimDB, lowest, 0) }
        return level
    }

    // MARK: The three forms

    func keeping(in compiled: SpeakerRoutingConfiguration?, _ layout: OutputProgramLayout) throws -> SpeakerRoutingConfiguration? {
        guard var routing = compiled, routing.enabled else { return compiled }
        for s in routing.speakers.indices {
            let source = Source(routing.speakers[s].source, layout)
            for w in routing.speakers[s].ways.indices {
                let way = routing.speakers[s].ways[w]
                let level = kept(source, at: way.endpoint, compiled: Level(
                    trimDB: way.trimDB, delayMilliseconds: way.delayMilliseconds, polarityInverted: way.polarityInverted))
                routing.speakers[s].ways[w].trimDB = level.trimDB
                routing.speakers[s].ways[w].delayMilliseconds = level.delayMilliseconds
                routing.speakers[s].ways[w].polarityInverted = level.polarityInverted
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
                SemanticSpeakerCalibration.trimRangeDB, SemanticSpeakerCalibration.delayRangeMilliseconds, main.role.displayName)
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
                "Subwoofer \(sub.index + 1)")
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
            let level = try fitting(
                kept(.speaker(role), at: PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel), compiled: Level(
                    trimDB: own.trimDB, delayMilliseconds: own.delayMs, polarityInverted: own.polarityInverted)),
                SpeakerFeedCalibration.trimRangeDB, SpeakerFeedCalibration.delayRangeMs, role.displayName)
            return SpeakerFeedCalibration(
                trimDB: level.trimDB, delayMs: level.delayMilliseconds, polarityInverted: level.polarityInverted)
        }
        alignment.left = try feed(.frontLeft, 0, alignment.left)
        alignment.right = try feed(.frontRight, 1, alignment.right)
        return stored == nil && alignment.left.isIdentity && alignment.right.isIdentity ? nil : alignment
    }

    /// The forms hold different ranges. A boost that does not fit is reduced; raising a cut or shortening one delay would
    /// change the sound for the worse, so it is refused.
    private func fitting(
        _ level: Level, _ trims: ClosedRange<Double>, _ delays: ClosedRange<Double>, _ name: String
    ) throws -> Level {
        guard level.trimDB >= trims.lowerBound, delays.contains(level.delayMilliseconds) else {
            throw SystemSetupFlowModel.SystemSetupApplyError(
                "\(name) plays with a level of \(level.trimDB.formatted()) dB and a delay of \(level.delayMilliseconds.formatted()) ms. "
                    + "The chosen speakers can hold at least \(trims.lowerBound.formatted()) dB and at most "
                    + "\(delays.upperBound.formatted()) ms, so nothing was changed. Change them on the Output Routing page first.")
        }
        var level = level
        level.trimDB = min(level.trimDB, trims.upperBound)
        return level
    }
}
