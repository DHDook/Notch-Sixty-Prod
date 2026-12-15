import Foundation

// E39 S2 (design note 8): the model behind the Output Routing page's Devices and Speakers parts. Main actor, control
// plane only: it reads and writes the shared `OutputSetupDocument` through two closures (the profile controller's
// `selectedOutputSetupDocument` and `replaceSelectedOutputSetupDocument`), keeps no copy of its own beyond the last read,
// starts no transport and arms nothing. Behind `e39.multi-dac`: with the flag off the document is nil and the page is
// not shown. Connections (S3) edit the same document.

@MainActor
final class OutputRoutingPageModel: ObservableObject {
    /// One row of the Devices part.
    struct DeviceRow: Identifiable, Equatable {
        var id: String { uid }
        var uid: String
        var name: String
        var connected: Bool
        var inGroup: Bool
        var isLeader: Bool
        /// What the device reports (0 when it is not connected).
        var detectedChannels: Int
        var channelsInUse: Int
        var ratesText: String
        var clockText: String
        /// Wired by S8; "not running" until then.
        var driftText: String
        var delayText: String
    }

    /// One row of the Speakers part.
    struct SpeakerRow: Identifiable, Equatable {
        var id: UUID
        var name: String
        var type: OutputSpeakerType?
        var position: OutputSpeakerPosition?
        var wayCount: Int
        var wiringText: String
    }

    static let notRunningText = "not running"

    @Published private(set) var document: OutputSetupDocument?
    @Published private(set) var devices: [AudioOutputDevice] = []
    @Published private(set) var errorText: String?

    private let load: () -> OutputSetupDocument?
    private let store: (OutputSetupDocument) throws -> Void

    init(load: @escaping () -> OutputSetupDocument?, store: @escaping (OutputSetupDocument) throws -> Void) {
        self.load = load
        self.store = store
    }

    /// Re-reads the shared document and the device list (the page calls this when it appears and when either changes).
    func reload(devices: [AudioOutputDevice]) {
        self.devices = devices
        document = load()?.withDetectedChannels(from: devices)
    }

    // MARK: Devices

    var group: OutputGroup? { document?.group }

    var deviceRows: [DeviceRow] {
        guard let document else { return [] }
        let byUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        let leaderDomain = byUID[document.group.leaderUID]?.clockDomain ?? 0
        var rows = document.group.members.map { member -> DeviceRow in
            let device = byUID[member.deviceUID]
            return DeviceRow(
                uid: member.deviceUID, name: device?.name ?? member.deviceUID, connected: device != nil, inGroup: true,
                isLeader: member.deviceUID == document.group.leaderUID,
                detectedChannels: device.map { Int($0.outputChannelCount) } ?? member.detectedChannelCount,
                channelsInUse: member.channelsInUse,
                ratesText: device.map { OutputGroupRateCandidate($0).ratesText } ?? "not connected",
                clockText: Self.clockText(
                    device: device, isLeader: member.deviceUID == document.group.leaderUID, leaderDomain: leaderDomain),
                driftText: Self.notRunningText, delayText: Self.notRunningText)
        }
        rows += devices.filter { document.group.member($0.uid) == nil }.map { device in
            DeviceRow(
                uid: device.uid, name: device.name, connected: true, inGroup: false, isLeader: false,
                detectedChannels: Int(device.outputChannelCount), channelsInUse: 0,
                ratesText: OutputGroupRateCandidate(device).ratesText,
                clockText: Self.clockText(device: device, isLeader: false, leaderDomain: leaderDomain),
                driftText: Self.notRunningText, delayText: Self.notRunningText)
        }
        return rows
    }

    /// "Clock leader", "Shares the leader's clock", "Own clock (follows the leader)" or "Not connected".
    static func clockText(device: AudioOutputDevice?, isLeader: Bool, leaderDomain: UInt32) -> String {
        guard let device else { return "Not connected" }
        if isLeader { return "Clock leader" }
        if leaderDomain != 0, device.clockDomain == leaderDomain { return "Shares the leader's clock" }
        return "Own clock (follows the leader)"
    }

    /// True when every connected member shares the leader's non-zero clock domain (the ANC and MIMO gate of S7 reads the
    /// same rule; nothing here arms anything).
    var allShareLeaderClock: Bool {
        guard let document, let leader = devices.first(where: { $0.uid == document.group.leaderUID }),
              leader.clockDomain != 0 else { return false }
        return document.group.members.allSatisfy { member in
            devices.first { $0.uid == member.deviceUID }?.clockDomain == leader.clockDomain
        }
    }

    /// The common-rate result for the group, nil with no document.
    var rateResult: Result<Double, OutputGroupRateIssue>? {
        document.map { OutputGroupRateResolver.resolve(group: $0.group, devices: devices) }
    }

    /// The warning the Devices part shows: the resolver's refusal, or nil when there is a common rate.
    var rateWarning: String? {
        guard document?.group.isSingleDevice == false, case .failure(let issue)? = rateResult else { return nil }
        return issue.errorDescription
    }

    func addDevice(_ uid: String) {
        guard let document, let device = devices.first(where: { $0.uid == uid }) else { return }
        var next = document
        do {
            let member = OutputGroupMember(
                deviceUID: uid, detectedChannelCount: Int(device.outputChannelCount),
                channelsInUse: max(1, Int(device.outputChannelCount)))
            next.group = try document.group.adding(member)
        } catch { return fail(error) }
        commit(next)
    }

    func removeDevice(_ uid: String) {
        guard let document, document.group.member(uid) != nil else { return }
        guard !document.group.isSingleDevice else { return fail(OutputGroupIssue.empty) }
        var next = document
        next.group = document.group.removing(uid)
        commit(next)
    }

    func setLeader(_ uid: String) {
        guard let document, document.group.member(uid) != nil, document.group.leaderUID != uid else { return }
        var next = document
        next.group.leaderUID = uid
        commit(next)
    }

    func setChannelsInUse(_ uid: String, _ count: Int) {
        guard let document, let index = document.group.members.firstIndex(where: { $0.deviceUID == uid }) else { return }
        var next = document
        next.group.members[index].channelsInUse = count
        commit(next)
    }

    // MARK: Speakers

    /// E39 S4 (G6): one speaker list. A routing-only system edits its routing speakers; a system with a stored arrangement
    /// edits the arrangement's subwoofers here (the mains follow the layout chosen in Full setup), and the change is
    /// applied by the same code Full setup uses.
    var canEditSpeakers: Bool { document != nil }

    /// True when the speakers come from a stored arrangement.
    var arrangementBacked: Bool { document?.arrangement != nil }

    /// What the add control offers: every type for a routing-only system, subwoofers for an arrangement.
    var addableTypes: [OutputSpeakerType] { arrangementBacked ? [.subwoofer] : OutputSpeakerType.allCases }

    /// Row ids of an arrangement's speakers (it has none of its own): a fixed id per main role and per sub.
    static func arrangementRowID(sub index: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-5B00%08X", index)) ?? UUID()
    }

    static func arrangementRowID(main index: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-4D00%08X", index)) ?? UUID()
    }

    private func arrangementSpeakerRows(_ arrangement: SystemArrangement) -> [SpeakerRow] {
        func wiring(_ endpoint: PhysicalOutputEndpoint) -> String {
            SystemSetupArrangementPlanner.channelLabel(endpoint, deviceNames: Dictionary(
                devices.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first }))
        }
        var rows: [SpeakerRow] = []
        for (index, speaker) in arrangement.speakers.enumerated() {
            let position: OutputSpeakerPosition? = {
                switch speaker.role {
                case .frontLeft: return .left
                case .frontRight: return .right
                case .frontCenter: return .center
                default: return nil
                }
            }()
            rows.append(SpeakerRow(
                id: Self.arrangementRowID(main: index), name: speaker.role.displayName, type: .fullRange, position: position,
                wayCount: 1, wiringText: { if case .direct(let endpoint) = speaker.feed { return wiring(endpoint) }; return "Fed through the receiver" }()))
        }
        for (index, endpoint) in arrangement.subOutputs.enumerated() {
            rows.append(SpeakerRow(
                id: Self.arrangementRowID(sub: index), name: "Sub \(index + 1)", type: .subwoofer, position: .sub,
                wayCount: 1, wiringText: wiring(endpoint)))
        }
        return rows
    }

    var speakerRows: [SpeakerRow] {
        if let arrangement = document?.arrangement { return arrangementSpeakerRows(arrangement) }
        guard let routing = document?.routing else { return [] }
        return routing.speakers.map { speaker in
            SpeakerRow(
                id: speaker.id, name: speaker.name, type: OutputSpeakerType.of(speaker),
                position: OutputSpeakerPosition.of(speaker), wayCount: speaker.ways.count,
                wiringText: speaker.ways.map { way in
                    "\(way.name.isEmpty ? "Way" : way.name): \(Self.deviceName(way.endpoint.deviceUID, devices))"
                        + " · \(way.endpoint.channelIndex + 1)"
                }.joined(separator: ", "))
        }
    }

    private static func deviceName(_ uid: String, _ devices: [AudioOutputDevice]) -> String {
        devices.first { $0.uid == uid }?.name ?? uid
    }

    /// The arrangement edits: a sub is added to or removed from the arrangement; everything else is refused with its reason.
    private func editArrangement(_ document: OutputSetupDocument, _ edit: (inout SystemArrangement) throws -> Void) {
        guard var arrangement = document.arrangement else { return }
        do { try edit(&arrangement) } catch { return fail(error) }
        var next = document
        next.arrangement = arrangement
        commit(next)
    }

    private static let arrangementMainsText = "The main speakers follow the speaker layout. Change it on the Speakers step of Full setup."

    func addSpeaker(type: OutputSpeakerType, position: OutputSpeakerPosition, name: String? = nil) {
        guard let document, canEditSpeakers else { return }
        if document.arrangement != nil {
            guard type == .subwoofer else {
                return fail(OutputSpeakerBuildError.arrangementSpeaker(
                    type.wayCount > 1 ? "An active \(type.wayCount)-way speaker is wired with the speaker routing editor, not a guided setup."
                        : Self.arrangementMainsText))
            }
            return editArrangement(document) { arrangement in
                guard arrangement.bass == .fullRange || arrangement.bass == .dspToSubOutputs else {
                    throw OutputSpeakerBuildError.arrangementSpeaker("Bass is handled downstream or as mono bass. Change it on the Speakers step of Full setup.")
                }
                guard arrangement.subwooferCount < SystemArrangement.maxSubwoofers else { throw OutputSpeakerBuildError.tooManySubs }
                let taken = Set(arrangement.speakers.compactMap { speaker -> PhysicalOutputEndpoint? in
                    if case .direct(let endpoint) = speaker.feed { return endpoint }
                    return nil
                }).union(arrangement.subOutputs)
                guard let free = SystemSetupArrangementPlanner.groupEndpoints(arrangement.outputs.group).first(where: { !taken.contains($0) }) else {
                    throw OutputSpeakerBuildError.noFreeOutputs(needed: 1, free: 0)
                }
                arrangement.bass = .dspToSubOutputs
                arrangement.subOutputs.append(free)
                arrangement.subwooferCount = arrangement.subOutputs.count
            }
        }
        var routing = document.routing ?? SpeakerRoutingConfiguration(enabled: false, speakers: [])
        do {
            try Self.checkPosition(type: type, position: position, routing: routing, replacing: nil)
            let free = OutputSpeakerBuilder.freeEndpoints(group: document.group, routing: routing)
            guard free.count >= type.wayCount else {
                throw OutputSpeakerBuildError.noFreeOutputs(needed: type.wayCount, free: free.count)
            }
            routing.speakers.append(try OutputSpeakerBuilder.make(
                type: type, position: position, name: name, subIndex: Self.nextSubIndex(routing),
                endpoints: Array(free.prefix(type.wayCount))))
        } catch { return fail(error) }
        routing.enabled = true
        var next = document
        next.routing = routing
        commit(next)
    }

    /// Changes a speaker's type and/or position. The ways restart from the type's templates and protection defaults; the
    /// first outputs the old ways used are kept.
    func changeSpeaker(_ id: UUID, type: OutputSpeakerType, position: OutputSpeakerPosition) {
        if document?.arrangement != nil { return fail(OutputSpeakerBuildError.arrangementSpeaker(Self.arrangementMainsText)) }
        guard let document, canEditSpeakers, var routing = document.routing,
              let index = routing.speakers.firstIndex(where: { $0.id == id }) else { return fail(OutputSpeakerBuildError.unknownSpeaker) }
        let old = routing.speakers[index]
        do {
            try Self.checkPosition(type: type, position: position, routing: routing, replacing: id)
            let reused = old.ways.map(\.endpoint)
            let ignored = Set(old.ways.map(\.id))
            let extra = OutputSpeakerBuilder.freeEndpoints(group: document.group, routing: routing, excluding: ignored)
                .filter { !reused.contains($0) }
            let endpoints = Array((reused + extra).prefix(type.wayCount))
            guard endpoints.count == type.wayCount else {
                throw OutputSpeakerBuildError.noFreeOutputs(needed: type.wayCount, free: endpoints.count)
            }
            let subIndex = old.source.kind == .sub ? old.source.index : Self.nextSubIndex(routing)
            routing.speakers[index] = try OutputSpeakerBuilder.make(
                type: type, position: position, name: old.name, id: id, subIndex: subIndex, endpoints: endpoints)
        } catch { return fail(error) }
        var next = document
        next.routing = routing
        commit(next)
    }

    func renameSpeaker(_ id: UUID, to name: String) {
        if document?.arrangement != nil { return }
        guard let document, canEditSpeakers, var routing = document.routing,
              let index = routing.speakers.firstIndex(where: { $0.id == id }) else { return }
        routing.speakers[index].name = name
        if routing.speakers[index].ways.count == 1 { routing.speakers[index].ways[0].name = name }
        var next = document
        next.routing = routing
        commit(next)
    }

    func removeSpeaker(_ id: UUID) {
        if let document, document.arrangement != nil {
            guard let index = (0..<SystemArrangement.maxSubwoofers).first(where: { Self.arrangementRowID(sub: $0) == id }) else {
                return fail(OutputSpeakerBuildError.arrangementSpeaker(Self.arrangementMainsText))
            }
            return editArrangement(document) { arrangement in
                guard arrangement.subOutputs.indices.contains(index) else { throw OutputSpeakerBuildError.unknownSpeaker }
                arrangement.subOutputs.remove(at: index)
                arrangement.subwooferCount = arrangement.subOutputs.count
                if arrangement.subOutputs.isEmpty, arrangement.bass == .dspToSubOutputs { arrangement.bass = .fullRange }
            }
        }
        guard let document, canEditSpeakers, var routing = document.routing else { return }
        routing.speakers.removeAll { $0.id == id }
        if routing.speakers.isEmpty && routing.matrix.isEmpty { routing.enabled = false }
        var next = document
        next.routing = routing
        commit(next)
    }

    private static func nextSubIndex(_ routing: SpeakerRoutingConfiguration) -> Int {
        (routing.speakers.filter { $0.source.kind == .sub }.map(\.source.index).max() ?? -1) + 1
    }

    private static func checkPosition(
        type: OutputSpeakerType, position: OutputSpeakerPosition, routing: SpeakerRoutingConfiguration, replacing: UUID?
    ) throws {
        guard type.allowedPositions.contains(position) else {
            throw OutputSpeakerBuildError.positionNotAllowed(type, position)
        }
        let others = routing.speakers.filter { $0.id != replacing }
        if position == .sub {
            if others.filter({ $0.source.kind == .sub }).count >= OutputSpeakerBuilder.maxSubs {
                throw OutputSpeakerBuildError.tooManySubs
            }
        } else if others.contains(where: { OutputSpeakerPosition.of($0) == position }) {
            throw OutputSpeakerBuildError.positionTaken(position)
        }
    }

    // MARK: Writing

    func clearError() { errorText = nil }

    private func fail(_ error: Error) { errorText = error.localizedDescription }

    /// Checks the edited document, writes it through the shared store and re-reads it. A refusal leaves the stored
    /// document as it was and puts the reason in `errorText`.
    private func commit(_ next: OutputSetupDocument) {
        if let issue = next.issue { return fail(issue) }
        do {
            try store(next)
            errorText = nil
        } catch { fail(error) }
        document = load()?.withDetectedChannels(from: devices)
    }
}
