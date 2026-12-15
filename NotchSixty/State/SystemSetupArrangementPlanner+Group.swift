import Foundation

// E39 S4: the Speakers and Outputs steps for an output of more than one device. Pure value logic: no engine, no Core
// Audio, rate-free, never on an audio thread. The arrangement it builds is compiled by `SystemArrangementCompiler`
// (`compileGroup`), which refuses what cannot play.

extension SystemSetupArrangementPlanner {
    /// Every output a group offers, leader first then the other members in the user's order.
    static func groupEndpoints(_ group: OutputGroup) -> [PhysicalOutputEndpoint] {
        group.orderedForTransport.flatMap { member in
            (0..<max(member.channelsInUse, 0)).map { PhysicalOutputEndpoint(deviceUID: member.deviceUID, channelIndex: UInt32($0)) }
        }
    }

    /// Builds the arrangement across `group`: the program speakers take the first outputs in transport order (the
    /// leader's channels first), then DSP subs take the next free outputs, so a two-channel leader sends its subs to
    /// the second device. Subs the user already placed (`previous.subOutputs`) stay where they are while they are still
    /// free and in the group. Mono bass on the pair is a one-device feature; the compiler refuses it here with its reason.
    static func groupArrangement(
        group: OutputGroup, choices: SystemSetupSpeakerChoices, keeping previous: SystemArrangement?
    ) -> SystemArrangement {
        var free = groupEndpoints(group)
        let roles = choices.layout.roles.filter { $0 != .lowFrequencyEffects }
        var speakers: [ArrangedSpeaker] = []
        for role in roles {
            guard !free.isEmpty else { break }
            speakers.append(ArrangedSpeaker(role: role, feed: .direct(free.removeFirst())))
        }
        var subOutputs: [PhysicalOutputEndpoint] = []
        var subCount = choices.subwooferCount
        if choices.bass == .dspToSubOutputs {
            subCount = min(max(subCount, 1), SystemArrangement.maxSubwoofers)
            var kept = (previous?.subOutputs ?? []).filter { free.contains($0) }
            kept = Array(kept.prefix(subCount))
            for endpoint in kept { free.removeAll { $0 == endpoint } }
            subOutputs = kept
            while subOutputs.count < subCount, !free.isEmpty { subOutputs.append(free.removeFirst()) }
        } else {
            subCount = choices.bass == .fullRange ? 0 : subCount
        }
        return SystemArrangement(
            outputs: SystemOutputs(group: group), layout: choices.layout, bass: choices.bass, subwooferCount: subCount,
            subOutputs: subOutputs, speakers: speakers, realisation: previous?.realisation ?? .profile,
            stereoAlignment: nil,
            receiverBass: choices.bass.isDownstream && choices.receiverBass.isValid ? choices.receiverBass : .undeclared)
    }

    /// Channel-picker choices for one sub output: every group output that is not a program speaker's or another sub's,
    /// labelled "Device · channel N".
    static func subOutputChoices(
        arrangement: SystemArrangement, subIndex: Int, deviceNames: [String: String]
    ) -> [(endpoint: PhysicalOutputEndpoint, label: String)] {
        let taken = Set(arrangement.speakers.compactMap(\.directEndpoint))
            .union(arrangement.subOutputs.enumerated().filter { $0.offset != subIndex }.map(\.element))
        return groupEndpoints(arrangement.outputs.group).filter { !taken.contains($0) }.map {
            ($0, channelLabel($0, deviceNames: deviceNames))
        }
    }

    /// "Device · channel N" (channels count from 1 for the user).
    static func channelLabel(_ endpoint: PhysicalOutputEndpoint, deviceNames: [String: String]) -> String {
        "\(deviceNames[endpoint.deviceUID] ?? endpoint.deviceUID) · channel \(endpoint.channelIndex + 1)"
    }
}
