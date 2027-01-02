import Foundation

// E39 S6h (G45, Q15): what choosing an output does while the output is a group of devices. The group used to play on while
// only the selected output changed. Now a device of the group changes nothing, and another device asks "Leave the group and
// play on it?"; the answer is one checked setup change. The Dashboard's pickers and the Clock Doctor use this; Follow macOS
// output does not act on a group (`OutputFollowBlock.outputGroup`). Without a group nothing here changes anything.
//
// Control plane, main actor.

struct OutputGroupLeave: Equatable, Identifiable {
    var deviceUID: String
    var deviceName: String
    var id: String { deviceUID }

    var title: String { "Leave the group and play on \(deviceName)?" }
    /// The group has subwoofer outputs; one device chosen here plays left and right only.
    var losesSubwoofer = false
    var message: String {
        "The other devices of the group stop playing. "
            + (losesSubwoofer ? "The subwoofer stops too, and the left and right speakers play the full range. " : "")
            + "The speakers keep their levels. If music is playing, it fades out and starts again on that device."
    }
}

enum OutputGroupChoiceError: LocalizedError, Equatable {
    case noOutput
    case notInGroup(String)

    var errorDescription: String? {
        switch self {
        case .noOutput: return "The output is a group of devices. Choose the device to play on instead."
        case .notInGroup(let name): return "\(name) is not in the output group, so it cannot be its clock leader."
        }
    }
}

extension ProductProfileController {
    /// An output picker's choice. Returns the question to ask first, or nil when it is done.
    func chooseOutput(_ uid: String?) throws -> OutputGroupLeave? {
        guard let group = engine.activeOutputGroup else {
            try engine.selectOutput(uid: uid)
            return nil
        }
        guard let uid else { throw OutputGroupChoiceError.noOutput }
        guard group.member(uid) == nil else { return nil }
        return OutputGroupLeave(
            deviceUID: uid, deviceName: engine.outputDevices.first { $0.uid == uid }?.name ?? uid,
            losesSubwoofer: SpeakerSetupState.subLaneCount(engine.speakerRoutingConfiguration) > 0)
    }

    /// E36 S14 (G81): what `chosen` leaves out of the playing speakers.
    func driverCoverageWarning(chosen: Set<String>) -> String? {
        DriverCoverage.warning(routing: engine.speakerRoutingConfiguration, chosen: chosen) { uid in
            engine.outputDevices.first { $0.uid == uid }?.name ?? uid
        }
    }

    /// The confirmed choice: the same speakers on one device, with the levels they play with now. Refused when a speaker plays
    /// through a crossover or a high-pass: the pair on the new device has none, whatever is connected there (Q15).
    /// Returns the note about speakers that lose their delay and polarity on the new device, when one does.
    @discardableResult
    func leaveOutputGroup(playingOn uid: String) throws -> String? {
        guard engine.activeOutputGroup != nil else {
            try engine.selectOutput(uid: uid)
            return nil
        }
        guard let device = engine.outputDevices.first(where: { $0.uid == uid }) else {
            throw SpeakerSetupRefusal.deviceNotConnected(uid)
        }
        if let routing = engine.speakerRoutingConfiguration, routing.enabled,
           let driver = SpeakerSetupPlanner.filteredDriver(in: routing) {
            throw SpeakerSetupRefusal.crossoverLost(speaker: driver)
        }
        guard let stored = selectedSystemProfile?.state.systemArrangement else {
            let live = SpeakerSetupState.capture(engine: engine, profiles: self)
            let pair = try stereoPair(on: uid)
            try changeSetup(pair)
            return PlayedLevels(now: live, before: nil).resetNote(in: pair)
        }
        let base = captureSystemState()
        let arrangement = SystemSetupArrangementPlanner.arrangement(
            deviceUID: uid, detectedChannelCount: Int(device.outputChannelCount), channelsInUse: 2,
            choices: SystemSetupArrangementPlanner.choices(from: stored), keeping: stored)
        let speakers = try SpeakerSetupTargets.speakers(
            arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base), chosenOutput: uid,
            followsSpeakers: false, engine: engine, profiles: self)
        try changeSetup(speakers.target)
        return speakers.resetNote
    }

    /// A system whose group is only in its routing has no arrangement to move: the new device plays a stereo pair, with the
    /// lowest level of each side's outputs and the strictest of their limiters.
    private func stereoPair(on uid: String) throws -> SpeakerSetupState {
        let live = SpeakerSetupState.capture(engine: engine, profiles: self)
        let names = Dictionary(engine.outputDevices.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first })
        let plain = SpeakerSetupTargets.pair(on: uid)
        let routing = try PlayedLevels(now: live, before: nil, deviceNames: names).keeping(in: plain, .stereo)
        var target = SpeakerSetupState()
        target.group = .captured(nil)
        target.selectedOutputUID = .captured(uid)
        target.associatedOutputUID = .captured(uid)
        target.routing = .captured(routing == plain ? nil : routing)
        if var bass = live.bass.value {
            bass.enabled = false  // the pair has no subwoofer lane
            target.bass = .captured(bass)
        }
        if var profile = live.outputDeviceProfile.value ?? nil, profile.enabled {
            profile.enabled = false  // it names the group's outputs
            target.outputDeviceProfile = .captured(profile)
        }
        return target
    }

    /// The Clock Doctor's "use as master" during a group: the group keeps its devices and gets another leader.
    func makeGroupLeader(_ uid: String) throws {
        guard var document = selectedOutputSetupDocument() else { throw OutputSetupDocumentError.unavailable }
        guard document.group.member(uid) != nil else {
            throw OutputGroupChoiceError.notInGroup(engine.outputDevices.first { $0.uid == uid }?.name ?? uid)
        }
        guard document.group.leaderUID != uid else { return }
        document.group.leaderUID = uid
        try replaceSelectedOutputSetupDocument(document)
    }

    /// The routing editor's edit of a group that moves an output or switches the routing on or off: one setup change, because
    /// the session has to be built again. Every other edit stays live. Returns false when the caller writes it as before,
    /// also when a driver would lose its crossover: only the routing editor may take one away, and asks (G105).
    func changeGroupWiring(_ configuration: SpeakerRoutingConfiguration, lowersHighPass: Bool) throws -> Bool {
        let current = engine.speakerRoutingConfiguration
        guard engine.activeOutputGroup != nil, storedCrossoverBlock == nil,
              OutputSetupDocument.liveEndpoints(of: configuration) != OutputSetupDocument.liveEndpoints(of: current)
        else { return false }
        var target = SpeakerSetupState()
        target.routing = .captured(configuration)
        do { try changeSetup(target, lowersHighPass: lowersHighPass) } catch SpeakerSetupRefusal.crossoverLost { return false }
        return true
    }
}
