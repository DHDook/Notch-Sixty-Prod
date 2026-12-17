import Foundation

// E39 S7 (design note 7, Q4): Quiet Zone and live MIMO room treatment need every device of an output group on one
// clock. Pure control logic: no Core Audio, no engine access, no arming. The refusal is read at design and again at
// arm; it never arms, disarms or changes `LiveTreatmentArm`.

/// What the gate needs to know about one group member.
struct OutputGroupClockFacts: Equatable, Sendable {
    var uid: String
    var name: String
    /// `kAudioDevicePropertyClockDomain`; 0 is unknown and never counts as shared.
    var clockDomain: UInt32
    /// E37 reports this member's follower in BYPASS (measured shared clock, bit-exact copy, no resampling).
    var satelliteBypass: Bool
}

enum OutputGroupClockGate {
    /// Why live ANC or MIMO treatment is refused on `group`, or nil when every member shares the leader's clock.
    /// A group of one (or none) is always fine. A member is shared when it has the same non-zero clock domain as the
    /// leader, or E37 measured BYPASS on it (Q4). Drift-compensated or resampled members, a member with no facts
    /// (not connected), and members with an unknown domain are independent. E37 BYPASS on one device does not
    /// vouch for another.
    static func refusal(group: OutputGroup?, facts: [OutputGroupClockFacts]) -> String? {
        guard let group, group.members.count > 1 else { return nil }
        let leader = facts.first { $0.uid == group.leaderUID }
        var independent: [String] = []
        for uid in group.deviceUIDs where uid != group.leaderUID {
            guard let member = facts.first(where: { $0.uid == uid }) else {
                independent.append(uid)
                continue
            }
            let sameDomain = member.clockDomain != 0 && member.clockDomain == leader?.clockDomain
            if !sameDomain && !member.satelliteBypass { independent.append(member.name) }
        }
        guard !independent.isEmpty else { return nil }
        let leaderName = leader?.name ?? group.leaderUID
        return "Quiet Zone and room treatment need every output device on one clock. "
            + "\(independent.joined(separator: ", ")) does not share the clock of \(leaderName), so it is resampled or "
            + "drift-compensated to follow it. Use one output device, or devices on a shared clock."
    }
}
