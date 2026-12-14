import Foundation

// E39 S1: one output built from one to eight physical devices with one clock leader. Pure value types: no Core Audio,
// no engine access, safe off the realtime thread and rate-free. A single device is a group of one, and stored
// arrangements from before E39 decode that way (`SystemOutputs`). The transport (E39 S5) plays the group with the
// leader as the reference device; until then a group of more than one device is only stored and compiled.

/// One device of an output group: what it reports and how many of its output channels the system uses.
struct OutputGroupMember: Codable, Equatable, Hashable, Sendable {
    var deviceUID: String
    /// What the device reports (0 when unknown). Editable down by the user, never up.
    var detectedChannelCount: Int
    var channelsInUse: Int
}

/// Why an output group cannot be used. Each case names the device it is about.
enum OutputGroupIssue: Error, Equatable, Sendable, LocalizedError {
    case empty
    case tooManyDevices(refused: String)
    case duplicateDevice(String)
    case emptyDeviceUID
    case leaderNotInGroup(String)
    case noChannels(String)
    case channelsExceedDevice(deviceUID: String, inUse: Int, detected: Int)
    case endpointOutsideGroup(PhysicalOutputEndpoint)
    case endpointPastChannels(PhysicalOutputEndpoint, channelsInUse: Int)

    var errorDescription: String? {
        switch self {
        case .empty:
            return "Choose at least one output device."
        case .tooManyDevices(let refused):
            return "An output can use at most \(OutputGroup.maxMembers) devices; \(refused) cannot be added."
        case .duplicateDevice(let uid):
            return "\(uid) is already in the output."
        case .emptyDeviceUID:
            return "An output device has no identifier."
        case .leaderNotInGroup(let uid):
            return "The clock leader \(uid) is not one of the output devices."
        case .noChannels(let uid):
            return "\(uid) has no output channels in use."
        case .channelsExceedDevice(let uid, let inUse, let detected):
            return "\(inUse) output channels are selected on \(uid) but it exposes \(detected)."
        case .endpointOutsideGroup(let endpoint):
            return "Output \(endpoint.channelIndex + 1) of \(endpoint.deviceUID) is not on a device in the output."
        case .endpointPastChannels(let endpoint, let inUse):
            return "Output \(endpoint.channelIndex + 1) of \(endpoint.deviceUID) is past the \(inUse) channels in use."
        }
    }
}

struct OutputGroup: Codable, Equatable, Sendable {
    /// Eight devices including the leader: inside the 8-route model and E37's eight satellite slots (E39 Q8).
    static let maxMembers = 8

    /// In the user's order. The leader need not be first; `orderedForTransport` puts it first.
    var members: [OutputGroupMember]
    var leaderUID: String

    init(members: [OutputGroupMember], leaderUID: String) {
        self.members = members
        self.leaderUID = leaderUID
    }

    /// A group of one: what every arrangement stored before E39 is.
    init(single member: OutputGroupMember) {
        self.init(members: [member], leaderUID: member.deviceUID)
    }

    var isSingleDevice: Bool { members.count == 1 }
    var deviceUIDs: [String] { members.map(\.deviceUID) }
    var leader: OutputGroupMember? { members.first { $0.deviceUID == leaderUID } }
    var totalChannelsInUse: Int { members.reduce(0) { $0 + $1.channelsInUse } }

    func member(_ uid: String) -> OutputGroupMember? { members.first { $0.deviceUID == uid } }

    /// The leader first, then the other members in the user's order: the transport's device order.
    var orderedForTransport: [OutputGroupMember] {
        (leader.map { [$0] } ?? []) + members.filter { $0.deviceUID != leaderUID }
    }

    /// The group with `member` appended. A ninth device is refused by name; a device already present is refused.
    func adding(_ member: OutputGroupMember) throws -> OutputGroup {
        guard self.member(member.deviceUID) == nil else { throw OutputGroupIssue.duplicateDevice(member.deviceUID) }
        guard members.count < Self.maxMembers else { throw OutputGroupIssue.tooManyDevices(refused: member.deviceUID) }
        var copy = self
        copy.members.append(member)
        return copy
    }

    /// The group without `uid`. Removing the leader hands leadership to the next member; the last member stays.
    func removing(_ uid: String) -> OutputGroup {
        guard members.count > 1, member(uid) != nil else { return self }
        var copy = self
        copy.members.removeAll { $0.deviceUID == uid }
        if copy.leaderUID == uid { copy.leaderUID = copy.members[0].deviceUID }
        return copy
    }

    /// True when `other` has the same devices in the same order, the same leader and the same channels in use (what the
    /// device list reports does not count).
    func hasSameShape(as other: OutputGroup?) -> Bool {
        guard let other, other.leaderUID == leaderUID, other.members.count == members.count else { return false }
        return zip(members, other.members).allSatisfy { $0.deviceUID == $1.deviceUID && $0.channelsInUse == $1.channelsInUse }
    }

    /// Structural check: size, unique non-empty UIDs, a leader that is a member, channel counts.
    func validate() throws {
        guard !members.isEmpty else { throw OutputGroupIssue.empty }
        var seen = Set<String>()
        for (index, member) in members.enumerated() {
            guard index < Self.maxMembers else { throw OutputGroupIssue.tooManyDevices(refused: member.deviceUID) }
            guard !member.deviceUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OutputGroupIssue.emptyDeviceUID
            }
            guard seen.insert(member.deviceUID).inserted else { throw OutputGroupIssue.duplicateDevice(member.deviceUID) }
            guard member.channelsInUse >= 1 else { throw OutputGroupIssue.noChannels(member.deviceUID) }
            if member.detectedChannelCount > 0, member.channelsInUse > member.detectedChannelCount {
                throw OutputGroupIssue.channelsExceedDevice(
                    deviceUID: member.deviceUID, inUse: member.channelsInUse, detected: member.detectedChannelCount)
            }
        }
        guard seen.contains(leaderUID) else { throw OutputGroupIssue.leaderNotInGroup(leaderUID) }
    }

    /// Throws when `endpoint` is not on a member or is past that member's channels in use.
    func check(_ endpoint: PhysicalOutputEndpoint) throws {
        guard let member = member(endpoint.deviceUID) else { throw OutputGroupIssue.endpointOutsideGroup(endpoint) }
        guard Int(endpoint.channelIndex) < member.channelsInUse else {
            throw OutputGroupIssue.endpointPastChannels(endpoint, channelsInUse: member.channelsInUse)
        }
    }

    /// The group a set of wired endpoints implies: one member per device in order of first use, each using channels up
    /// to its highest wired channel. The leader is the first
    /// of `leaderCandidates` that is wired, else the first wired device. nil when there are no endpoints. Detected
    /// counts are 0 (unknown) until device discovery fills them.
    static func implied(
        by endpoints: [PhysicalOutputEndpoint], leaderCandidates: [String?]
    ) -> OutputGroup? {
        var order: [String] = []
        var highest: [String: Int] = [:]
        for endpoint in endpoints {
            if highest[endpoint.deviceUID] == nil { order.append(endpoint.deviceUID) }
            highest[endpoint.deviceUID] = max(highest[endpoint.deviceUID] ?? 0, Int(endpoint.channelIndex) + 1)
        }
        guard let first = order.first else { return nil }
        let leader = leaderCandidates.compactMap { $0 }.first { highest[$0] != nil } ?? first
        let members = order.map { uid in
            OutputGroupMember(
                deviceUID: uid, detectedChannelCount: 0, channelsInUse: highest[uid] ?? 1)
        }
        return OutputGroup(members: members, leaderUID: leader)
    }
}
