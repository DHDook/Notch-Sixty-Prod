import Foundation

// E39 S4 (design note 8): Full setup's Outputs and Speakers steps for an output built from up to eight devices. Swift
// only gathers the choices and shows results: the group value type, the common-rate resolver and the compiler decide.
// Behind `e39.multi-dac` (`outputGroupsEnabled`); with it off nothing here shows and one output device works as before.
// Main actor, control plane only; nothing runs on an audio thread and nothing is armed.

extension SystemSetupFlowModel {
    /// One row of the Outputs step's device list.
    struct OutputGroupDeviceRow: Identifiable, Equatable {
        var id: String { uid }
        var uid: String
        var name: String
        var isLeader: Bool
        var connected: Bool
        var detectedChannels: Int
        var channelsInUse: Int
        var ratesText: String
    }

    var outputGroup: OutputGroup? { arrangement?.outputs.group }

    /// True when the flag is on and the output has more than one device.
    var outputGroupIsMulti: Bool { outputGroupsEnabled && outputGroup?.isSingleDevice == false }

    /// The group to build the arrangement across: the stored one when it has several devices and the selected output
    /// leads it; nil otherwise (one device builds as it always did).
    func groupForRebuild(previous: SystemArrangement?, channelsInUse: Int?) -> OutputGroup? {
        guard outputGroupsEnabled, var group = previous?.outputs.group, !group.isSingleDevice,
              group.leaderUID == chosenOutputDevice?.uid ?? flow.choices.outputUID else { return nil }
        if chosenOutputDevice != nil, let channelsInUse, let index = group.members.firstIndex(where: { $0.deviceUID == group.leaderUID }) {
            group.members[index].channelsInUse = channelsInUse
            group.members[index].detectedChannelCount = detectedChannelCount
        }
        return group
    }

    /// The output this setup is being edited for. While a group plays, the engine reports the playing group's leader until
    /// the speakers are applied, so an output chosen since then comes from the setup's own choices (S6b, G28).
    var chosenOutputDevice: AudioOutputDevice? {
        guard outputGroupsEnabled, let uid = flow.choices.outputUID else { return engine.selectedOutputDevice }
        let device = engine.outputDevices.first { $0.uid == uid }
        // A chosen group keeps its leader, also while that device is not connected (S6b, G32).
        if outputGroupIsMulti { return device }
        return engine.outputGroupReferenceUID == nil ? engine.selectedOutputDevice : device ?? engine.selectedOutputDevice
    }

    // MARK: Resuming (S6b, G32)

    /// Points a resumed flow at the output it was made for and selects it again: the leader of the group that was chosen,
    /// or the one device when closing the setup is what selected the earlier output. Anything else follows the engine's
    /// output, as before E39.
    func resumeOutput(_ saved: inout SystemSetupFlow) {
        let current = engine.selectedOutputDevice
        let group = outputGroupsEnabled ? saved.choices.arrangement?.outputs.group : nil
        let isGroup = group?.isSingleDevice == false
        let selectionWasPutBack = saved.settingsPutBack == true
            && saved.wiring?.selectedOutputUID == engine.routeConfiguration.selectedOutputUID
        guard outputGroupsEnabled, isGroup || selectionWasPutBack,
              let uid = isGroup ? group?.leaderUID : saved.choices.outputUID else {
            saved.outputConfigurationChanged(outputUID: current?.uid, sampleRate: current?.nominalSampleRate)
            return
        }
        guard let device = engine.outputDevices.first(where: { $0.uid == uid }) else {
            guard isGroup else {
                saved.outputConfigurationChanged(outputUID: current?.uid, sampleRate: current?.nominalSampleRate)
                return
            }
            saved.outputMissing(uid)
            saved.choices.outputUID = uid
            return
        }
        if engine.routeConfiguration.selectedOutputUID != uid { try? engine.selectOutput(uid: uid) }
        // A running engine keeps its output: a group does not need the selection, one device does.
        let taken = isGroup || engine.routeConfiguration.selectedOutputUID == uid
        saved.outputConfigurationChanged(
            outputUID: taken ? uid : current?.uid, sampleRate: taken ? device.nominalSampleRate : current?.nominalSampleRate)
    }

    // MARK: Leaving (S6b, G30 and G31)

    /// Runs `body`, which puts earlier settings back, on an engine that can take them. A playing engine keeps its output,
    /// its bass switch and its profile, so when one of those differs processing goes off first. Returns what to tell the
    /// user, or nil. An earlier output that is not connected is named and never replaced by another.
    func restoringWiring(_ wiring: SpeakerWiringRecord, _ snapshot: PlaybackSystemState, _ body: () throws -> Void) throws -> String? {
        var notes: [String] = []
        let movesOutput = engine.routeConfiguration.selectedOutputUID != wiring.selectedOutputUID
        if !engine.canSelectOutput, movesOutput || snapshot.bassManagement.enabled != engine.bassManagementConfiguration.enabled
            || snapshot.outputDeviceProfile != engine.outputDeviceProfileConfiguration {
            engine.switchProcessingOff()
            restoredWithStop = true
            notes.append("Processing was stopped to put your earlier speakers back. Start it again when you are ready.")
        }
        try engine.withoutSilentSession {
            if movesOutput {
                do { try engine.selectOutput(uid: wiring.selectedOutputUID) } catch {
                    restoredWithStop = false
                    notes.append("Your earlier output (\(wiring.selectedOutputUID ?? "")) is not connected, so it could not be selected again.")
                }
            }
            try body()
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    /// The device `engine.selectOutput(uid:)` settled on: `uid` when it was taken (a running engine keeps its output).
    func outputDevice(afterSelecting uid: String) -> AudioOutputDevice? {
        guard outputGroupsEnabled, engine.routeConfiguration.selectedOutputUID == uid else { return engine.selectedOutputDevice }
        return engine.outputDevices.first { $0.uid == uid } ?? engine.selectedOutputDevice
    }

    var outputGroupRows: [OutputGroupDeviceRow] {
        guard let group = outputGroup else { return [] }
        return group.members.map { member in
            let device = engine.outputDevices.first { $0.uid == member.deviceUID }
            return OutputGroupDeviceRow(
                uid: member.deviceUID, name: device?.name ?? member.deviceUID,
                isLeader: member.deviceUID == group.leaderUID, connected: device != nil,
                detectedChannels: device.map { Int($0.outputChannelCount) } ?? member.detectedChannelCount,
                channelsInUse: member.channelsInUse,
                ratesText: device.map { OutputGroupRateCandidate($0).ratesText } ?? "not connected")
        }
    }

    /// Connected output devices that can still join the group (never past eight).
    var addableOutputDevices: [AudioOutputDevice] {
        guard outputGroupsEnabled, let group = outputGroup, group.members.count < OutputGroup.maxMembers else { return [] }
        return engine.outputDevices.filter { group.member($0.uid) == nil }
    }

    /// The common rate every device of a multi-device group runs at, or the refusal naming each device and its rates.
    /// nil for a single device (it runs at its own rate).
    var outputGroupRate: Result<Double, OutputGroupRateIssue>? {
        guard outputGroupIsMulti, let group = outputGroup else { return nil }
        return OutputGroupRateResolver.resolve(group: group, devices: engine.outputDevices)
    }

    /// Why the Outputs step cannot continue with this group, or nil.
    var groupBlockedReason: String? {
        guard outputGroupIsMulti else { return nil }
        if case .failure(let issue)? = outputGroupRate { return issue.errorDescription }
        return nil
    }

    /// The line under the device list: "All devices run at 96 kHz." or the refusal.
    var outputGroupRateText: String? {
        switch outputGroupRate {
        case .success(let rate)?: return "All devices run at \(String(format: "%g", rate / 1_000)) kHz, a rate they share."
        case .failure(let issue)?: return issue.errorDescription
        case nil: return nil
        }
    }

    /// Simple setup (design note 8): one output device only. When the stored output has several, it points to Full setup.
    var simpleGroupPointer: String? {
        outputGroupIsMulti ? "Use Full setup for more than one output device" : nil
    }

    // MARK: Editing

    func addOutputDevice(uid: String) {
        guard outputGroupsEnabled, let group = outputGroup, let device = engine.outputDevices.first(where: { $0.uid == uid }) else { return }
        do {
            let member = OutputGroupMember(
                deviceUID: uid, detectedChannelCount: Int(device.outputChannelCount),
                channelsInUse: max(1, Int(device.outputChannelCount)))
            setArrangementGroup(try group.adding(member))
            message = nil
        } catch { message = error.localizedDescription }
    }

    func removeOutputDevice(uid: String) {
        guard outputGroupsEnabled, let group = outputGroup, group.member(uid) != nil, !group.isSingleDevice else { return }
        if group.leaderUID == uid {
            // The next leader is chosen while the group still has both devices, so what is rebuilt never names the removed one.
            let others = group.members.map(\.deviceUID).filter { $0 != uid }
            guard let next = others.first(where: { other in engine.outputDevices.contains { $0.uid == other } }) else {
                message = "Connect another device of this output before removing its leader."
                return
            }
            chooseOutput(uid: next)
            guard outputGroup?.leaderUID == next else {
                message = message ?? "Stop processing before removing the leader of this output."
                return
            }
        }
        guard let remaining = outputGroup?.removing(uid) else { return }
        setArrangementGroup(remaining)
    }

    func setOutputLeader(uid: String) {
        guard outputGroupsEnabled, let group = outputGroup, group.member(uid) != nil, group.leaderUID != uid else { return }
        chooseOutput(uid: uid)
    }

    /// Channels of a non-leader device in use (the leader's count has its own picker).
    func setOutputChannelsInUse(uid: String, count: Int) {
        guard outputGroupsEnabled, var group = outputGroup, let index = group.members.firstIndex(where: { $0.deviceUID == uid }) else { return }
        let detected = group.members[index].detectedChannelCount
        group.members[index].channelsInUse = max(1, detected > 0 ? min(count, detected) : count)
        if uid == group.leaderUID { return chooseChannelCount(group.members[index].channelsInUse) }
        setArrangementGroup(group)
    }

    // MARK: Sub outputs

    var deviceNamesByUID: [String: String] {
        Dictionary(engine.outputDevices.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    /// The group outputs a sub can use, as "Device · channel N".
    func subOutputChoices(subIndex: Int) -> [(endpoint: PhysicalOutputEndpoint, label: String)] {
        guard outputGroupIsMulti, let arrangement else { return [] }
        return SystemSetupArrangementPlanner.subOutputChoices(
            arrangement: arrangement, subIndex: subIndex, deviceNames: deviceNamesByUID)
    }

    func subOutput(index: Int) -> PhysicalOutputEndpoint? {
        guard let outputs = arrangement?.subOutputs, outputs.indices.contains(index) else { return nil }
        return outputs[index]
    }

    func chooseSubOutput(index: Int, endpoint: PhysicalOutputEndpoint) {
        guard outputGroupIsMulti, var a = flow.choices.arrangement, a.subOutputs.indices.contains(index),
              subOutputChoices(subIndex: index).contains(where: { $0.endpoint == endpoint }) else { return }
        a.subOutputs[index] = endpoint
        // The planner keeps placed subs while they are free, so rebuilding keeps this one.
        setArrangementGroup(a.outputs.group, subOutputs: a.subOutputs)
        message = nil
    }

    /// Stored text for the Speakers step when "Sub on another output device" is chosen but no second device exists yet.
    var subOnAnotherDeviceHint: String? {
        guard outputGroupsEnabled else { return nil }
        if outputGroupIsMulti { return nil }
        return "Add the other output device on the Outputs step first."
    }
}
