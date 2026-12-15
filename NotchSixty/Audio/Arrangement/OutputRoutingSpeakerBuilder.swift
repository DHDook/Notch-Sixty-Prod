import Foundation

// E39 S2 (design note 8, Speakers): what a speaker type and position put into the routing. Pure value logic, no engine
// access, rate-free, safe on any thread. A type sets the ways and starts from E8's templates (crossover corners, roles)
// and protection defaults (the role's limiter); the Connections part (S3) then moves each way to its device and channel.
// Until then a new way takes the next free output channel across the group, leader first.

enum OutputSpeakerType: String, CaseIterable, Identifiable, Sendable {
    case fullRange, twoWay, threeWay, fourWay, subwoofer

    var id: Self { self }

    var title: String {
        switch self {
        case .fullRange: return "Full range / passive"
        case .twoWay: return "Active 2-way"
        case .threeWay: return "Active 3-way"
        case .fourWay: return "Active 4-way"
        case .subwoofer: return "Subwoofer"
        }
    }

    var wayCount: Int {
        switch self {
        case .fullRange, .subwoofer: return 1
        case .twoWay: return 2
        case .threeWay: return 3
        case .fourWay: return 4
        }
    }

    /// The E8 template a main speaker of this type starts from; nil for a subwoofer.
    var template: SpeakerRoutingTemplate? {
        switch self {
        case .fullRange: return .mainsPlusSub
        case .twoWay: return .twoWay
        case .threeWay: return .threeWay
        case .fourWay: return .fourWay
        case .subwoofer: return nil
        }
    }

    /// A subwoofer can only sit at the sub position; every other type sits at L, R or C.
    var allowedPositions: [OutputSpeakerPosition] { self == .subwoofer ? [.sub] : [.left, .right, .center] }

    /// The type a stored speaker has: its source (sub or program) and its way count.
    static func of(_ speaker: RoutedSpeaker) -> OutputSpeakerType? {
        if speaker.source.kind == .sub { return speaker.ways.count == 1 ? .subwoofer : nil }
        switch speaker.ways.count {
        case 1: return .fullRange
        case 2: return .twoWay
        case 3: return .threeWay
        case 4: return .fourWay
        default: return nil
        }
    }
}

enum OutputSpeakerPosition: String, CaseIterable, Identifiable, Sendable {
    case left, right, center, sub

    var id: Self { self }

    var title: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        case .center: return "Center"
        case .sub: return "Sub"
        }
    }

    /// Program lanes of the standard layout order (L, R, C); a sub takes the next free sub lane.
    var programLane: Int? {
        switch self {
        case .left: return 0
        case .right: return 1
        case .center: return 2
        case .sub: return nil
        }
    }

    static func of(_ speaker: RoutedSpeaker) -> OutputSpeakerPosition? {
        switch (speaker.source.kind, speaker.source.index) {
        case (.sub, _): return .sub
        case (.program, 0): return .left
        case (.program, 1): return .right
        case (.program, 2): return .center
        default: return nil
        }
    }
}

enum OutputSpeakerBuildError: Error, Equatable, LocalizedError, Sendable {
    case positionTaken(OutputSpeakerPosition)
    case positionNotAllowed(OutputSpeakerType, OutputSpeakerPosition)
    case tooManySubs
    case noFreeOutputs(needed: Int, free: Int)
    case unknownSpeaker
    /// E39 S4 (G6): an edit a stored arrangement cannot express; the text says where to make it.
    case arrangementSpeaker(String)
    case endpointTaken(PhysicalOutputEndpoint)
    case endpointOutsideGroup(PhysicalOutputEndpoint)

    var errorDescription: String? {
        switch self {
        case .positionTaken(let position):
            return "There is already a \(position.title.lowercased()) speaker."
        case .positionNotAllowed(let type, let position):
            return "\(type.title) cannot sit at \(position.title.lowercased())."
        case .tooManySubs:
            return "An output can have at most \(OutputSpeakerBuilder.maxSubs) subwoofers."
        case .noFreeOutputs(let needed, let free):
            return "This speaker needs \(needed) output channels and only \(free) are free. Add a device or free a channel."
        case .unknownSpeaker:
            return "That speaker no longer exists."
        case .arrangementSpeaker(let text):
            return text
        case .endpointTaken(let endpoint):
            return "Channel \(endpoint.channelIndex + 1) of \(endpoint.deviceUID) is already wired to another way."
        case .endpointOutsideGroup(let endpoint):
            return "Channel \(endpoint.channelIndex + 1) of \(endpoint.deviceUID) is not an output in this group."
        }
    }
}

enum OutputSpeakerBuilder {
    static let maxSubs = 8

    /// Output channels no way or matrix entry uses, across the group: the leader first, then the others in order.
    static func freeEndpoints(group: OutputGroup, routing: SpeakerRoutingConfiguration?,
                              excluding ignored: Set<UUID> = []) -> [PhysicalOutputEndpoint] {
        var used = Set<PhysicalOutputEndpoint>()
        if let routing {
            for speaker in routing.speakers {
                for way in speaker.ways where !ignored.contains(way.id) { used.insert(way.endpoint) }
            }
            for entry in routing.matrix { used.insert(entry.output) }
        }
        var free: [PhysicalOutputEndpoint] = []
        for member in group.orderedForTransport {
            for channel in 0..<max(0, member.channelsInUse) {
                let endpoint = PhysicalOutputEndpoint(deviceUID: member.deviceUID, channelIndex: UInt32(channel))
                if !used.contains(endpoint) { free.append(endpoint) }
            }
        }
        return free
    }

    /// One speaker of `type` at `position` on `endpoints` (one per way, low to high), with the type's crossover corners
    /// and each way's role-based limiter. `id` and `name` are kept when editing a speaker.
    static func make(
        type: OutputSpeakerType, position: OutputSpeakerPosition, name: String?, id: UUID = UUID(),
        subIndex: Int = 0, endpoints: [PhysicalOutputEndpoint]
    ) throws -> RoutedSpeaker {
        guard type.allowedPositions.contains(position) else {
            throw OutputSpeakerBuildError.positionNotAllowed(type, position)
        }
        guard endpoints.count == type.wayCount else {
            throw OutputSpeakerBuildError.noFreeOutputs(needed: type.wayCount, free: endpoints.count)
        }
        let label = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? (position == .sub ? "Sub \(subIndex + 1)" : position.title)
        var built: SpeakerRoutingConfiguration?
        if let template = type.template, let lane = position.programLane {
            built = template.build(
                mains: [SpeakerRoutingTemplate.Main(lane: lane, name: label, endpoints: endpoints)],
                crossoverHz: template.defaultCrossoverHz)
        } else {
            built = SpeakerRoutingTemplate.mainsPlusSub.build(mains: [], subs: endpoints)
        }
        guard var speaker = built?.applyingProtectionDefaults().speakers.first else {
            throw OutputSpeakerBuildError.noFreeOutputs(needed: type.wayCount, free: endpoints.count)
        }
        speaker.id = id
        speaker.name = label
        if position == .sub {
            speaker.source = .sub(subIndex)
            speaker.ways[0].name = label
        }
        return speaker
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
