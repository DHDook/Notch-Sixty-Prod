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
        /// From the playing group's health (S8); "not running" without one.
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
    /// What the last rebuild from the old routing could not carry over (E39 G11).
    @Published private(set) var rebuildNotes: [String] = []

    /// E39 S3: edits to the wiring waiting for Apply, by way. Nothing is stored until `applyConnections()`.
    @Published private(set) var draft: [UUID: PhysicalOutputEndpoint] = [:]

    /// E39 S6g (G97): a tweeter's high-pass would drop by more than an octave; the page asks, `confirmLowering` stores it.
    @Published var pendingLowering: HighPassLowering?
    private var unconfirmed: (shown: OutputSetupDocument?, next: OutputSetupDocument, stored: () -> Void)?

    private let load: () -> OutputSetupDocument?
    private let store: (OutputSetupDocument) throws -> Void
    private let confirmedStore: ((OutputSetupDocument) throws -> Void)?
    private let legacy: () -> LegacyRoutingNotice?
    /// Stores a rebuild from the old routing, which also turns that routing off; without one, `store`.
    private let rebuildStore: ((OutputSetupDocument) throws -> Void)?
    private let resetNote: () -> String?
    private let behindHold: BehindHold

    /// Runs a store, at once unless the Mac is kept silent and the document moves the output (E36 G71).
    typealias BehindHold = (
        _ next: OutputSetupDocument, _ change: @escaping () throws -> Void,
        _ finished: @escaping (Result<Void, Error>) -> Void
    ) -> Void

    init(
        load: @escaping () -> OutputSetupDocument?, store: @escaping (OutputSetupDocument) throws -> Void,
        confirmedStore: ((OutputSetupDocument) throws -> Void)? = nil,
        legacy: @escaping () -> LegacyRoutingNotice? = { nil },
        rebuildStore: ((OutputSetupDocument) throws -> Void)? = nil, resetNote: @escaping () -> String? = { nil },
        behindHold: @escaping BehindHold = { _, change, finished in finished(Result { try change() }) }
    ) {
        self.load = load
        self.store = store
        self.confirmedStore = confirmedStore
        self.legacy = legacy
        self.rebuildStore = rebuildStore
        self.resetNote = resetNote
        self.behindHold = behindHold
    }

    /// Re-reads the shared document and the device list (the page calls this when it appears and when either changes).
    func reload(devices: [AudioOutputDevice], offsets: [String: OutputGroupOffsetStatus] = [:]) {
        self.devices = devices
        self.offsets = offsets
        document = load()?.withDetectedChannels(from: devices)
        pruneDraft()
    }

    // MARK: Devices

    /// E39 S6a: each member's start offset state (empty without a running group); fills the delay column.
    @Published private(set) var offsets: [String: OutputGroupOffsetStatus] = [:]

    /// E39 S8 (G8, G18): the playing group's state by device; fills the drift and delay columns while it exists.
    @Published private(set) var health: [String: OutputGroupDeviceHealth] = [:]

    func setHealth(_ devices: [OutputGroupDeviceHealth]) {
        let next = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        if next != health { health = next }
    }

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
                driftText: health[member.deviceUID]?.driftText ?? Self.notRunningText,
                delayText: health[member.deviceUID]?.delayText ?? offsets[member.deviceUID]?.delayText ?? Self.notRunningText)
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

    static func deviceName(_ uid: String, _ devices: [AudioOutputDevice]) -> String {
        OutputConnections.deviceName(uid, devices)
    }

    /// The arrangement edits: a sub is added to or removed from the arrangement; everything else is refused with its reason.
    private func editArrangement(
        _ document: OutputSetupDocument, whenStored: @escaping () -> Void = {},
        _ edit: (inout SystemArrangement) throws -> Void
    ) {
        guard var arrangement = document.arrangement else { return }
        do { try edit(&arrangement) } catch { return fail(error) }
        var next = document
        next.arrangement = arrangement
        commit(next, whenStored: whenStored)
    }

    private static let arrangementMainsText = "The main speakers follow the speaker layout. Change it on the Speakers step of Full setup."

    /// The outputs a new speaker of `wayCount` ways would take today: the next free channels across the group (E39 G9: the
    /// page shows them as the starting choice of its per-way pickers).
    func defaultEndpoints(wayCount: Int) -> [PhysicalOutputEndpoint] {
        guard let document else { return [] }
        return Array(OutputSpeakerBuilder.freeEndpoints(group: document.group, routing: document.routing).prefix(wayCount))
    }

    /// Adds a speaker. `endpoints` (one per way, low to high) are the outputs the user picked per way (E39 G9); nil takes the
    /// next free channels. A picked output must be on a member, within its channels in use, and not wired to another way.
    func addSpeaker(
        type: OutputSpeakerType, position: OutputSpeakerPosition, name: String? = nil,
        endpoints picked: [PhysicalOutputEndpoint]? = nil
    ) {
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
            let endpoints: [PhysicalOutputEndpoint]
            if let picked {
                guard picked.count == type.wayCount, Set(picked).count == picked.count else {
                    throw OutputSpeakerBuildError.noFreeOutputs(needed: type.wayCount, free: Set(picked).count)
                }
                for endpoint in picked {
                    do { try document.group.check(endpoint) } catch { throw OutputSpeakerBuildError.endpointOutsideGroup(endpoint) }
                    guard free.contains(endpoint) else { throw OutputSpeakerBuildError.endpointTaken(endpoint) }
                }
                endpoints = picked
            } else {
                guard free.count >= type.wayCount else {
                    throw OutputSpeakerBuildError.noFreeOutputs(needed: type.wayCount, free: free.count)
                }
                endpoints = Array(free.prefix(type.wayCount))
            }
            routing.speakers.append(try OutputSpeakerBuilder.make(
                type: type, position: position, name: name, subIndex: Self.nextSubIndex(routing), endpoints: endpoints))
        } catch { return fail(error) }
        routing.enabled = true
        var next = document
        next.routing = routing
        commit(next)
    }

    /// Changes a speaker's type and/or position. A new type restarts the ways from its templates and protection defaults,
    /// keeping the first outputs the old ways used. A new position alone keeps the ways: the template would name the
    /// driver a full range one and drop its filters, which the user did not ask for.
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
            if type == OutputSpeakerType.of(old), position != OutputSpeakerPosition.of(old) {
                routing.speakers[index].ways = old.ways
                routing.speakers[index].phaseCompensation = old.phaseCompensation
            }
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

    /// E39 S6h: a change of the setup has ended; `failure` says why the earlier setup is in place again.
    func setupChanged(devices: [AudioOutputDevice], offsets: [String: OutputGroupOffsetStatus], failure: String?) {
        reload(devices: devices, offsets: offsets)
        guard let failure else { return }
        errorText = failure
        rebuildNotes = []  // The earlier setup is back, so nothing they report was changed.
    }

    func clearError() { errorText = nil }

    private func fail(_ error: Error) { errorText = error.localizedDescription }

    /// Checks the edited document, writes it through the shared store and re-reads it. A refusal leaves the stored
    /// document as it was and puts the reason in `errorText`. `whenStored` runs once it is stored, also after a question.
    private func commit(_ next: OutputSetupDocument, whenStored: @escaping () -> Void = {}) {
        write(next, with: store, whenStored: whenStored)
    }

    private func write(
        _ next: OutputSetupDocument, with store: @escaping (OutputSetupDocument) throws -> Void,
        whenStored: @escaping () -> Void
    ) {
        if let issue = next.issue { return fail(issue) }
        behindHold(next, { try store(next) }) { [weak self] result in
            guard let self else { return }
            var stored = false
            switch result {
            case .success:
                errorText = nil
                rebuildNotes = resetNote().map { [$0] } ?? []
                stored = true
            case .failure(SpeakerSetupRefusal.highPassLowered(let lowering))
                where confirmedStore != nil && !lowering.removesFilter:
                errorText = nil
                unconfirmed = (load(), next, whenStored)
                pendingLowering = lowering
            case .failure(let error): fail(error)
            }
            document = load()?.withDetectedChannels(from: devices)
            pruneDraft()
            if stored { whenStored() }
        }
    }

    /// The user confirmed. Not when the setup is another one by now (a system switch while the question was open).
    func confirmLowering() {
        pendingLowering = nil
        guard let confirmedStore, let change = unconfirmed else { return }
        unconfirmed = nil
        guard load() == change.shown else {
            errorText = "The setup changed in the meantime, so nothing was stored. Make the change again."
            return
        }
        write(change.next, with: confirmedStore, whenStored: change.stored)
    }

    // MARK: Connections (E39 S3)

    /// Wiring is edited here only where the speakers are (a stored arrangement owns its wiring in Full setup, G6).
    var canEditConnections: Bool { canEditSpeakers && document?.routing != nil }

    /// The stored routing with the unapplied edits in place.
    var effectiveRouting: SpeakerRoutingConfiguration? {
        document?.routing.map { OutputConnections.applying(draft, to: $0) }
    }

    var wiringRows: [OutputWiringRow] { OutputConnections.rows(routing: effectiveRouting, devices: devices) }

    var diagram: [OutputDiagramDevice] {
        document.map { OutputConnections.diagram(group: $0.group, routing: effectiveRouting, devices: devices) } ?? []
    }

    /// Live validation of the wiring as edited. Apply is blocked while this is not empty.
    var connectionIssues: [OutputConnectionIssue] {
        document.map { OutputConnections.issues(group: $0.group, routing: effectiveRouting, devices: devices) } ?? []
    }

    var hasUnappliedConnections: Bool { !draft.isEmpty }
    var canApplyConnections: Bool { canEditConnections && hasUnappliedConnections && connectionIssues.isEmpty }

    /// The endpoint a way has now, with edits.
    func endpoint(ofWay id: UUID) -> PhysicalOutputEndpoint? { wiringRows.first { $0.id == id }?.endpoint }

    /// Moves a way to another device: it keeps its channel number when the device has it, else takes the device's first
    /// free channel (channel 1 when none is free, which validation then reports as a duplicate).
    func setWayDevice(_ wayID: UUID, deviceUID: String) {
        guard canEditConnections, let current = endpoint(ofWay: wayID), let member = document?.group.member(deviceUID),
              current.deviceUID != deviceUID else { return }
        let used = Set(wiringRows.filter { $0.id != wayID }.map(\.endpoint))
        let keep = PhysicalOutputEndpoint(deviceUID: deviceUID, channelIndex: current.channelIndex)
        if Int(current.channelIndex) < member.channelsInUse, !used.contains(keep) { return setDraft(wayID, keep) }
        let free = (0..<max(1, member.channelsInUse)).map { PhysicalOutputEndpoint(deviceUID: deviceUID, channelIndex: UInt32($0)) }
            .first { !used.contains($0) }
        setDraft(wayID, free ?? PhysicalOutputEndpoint(deviceUID: deviceUID, channelIndex: 0))
    }

    /// Moves a way to another channel (zero-based) of its device.
    func setWayChannel(_ wayID: UUID, channelIndex: Int) {
        guard canEditConnections, let current = endpoint(ofWay: wayID), channelIndex >= 0 else { return }
        setDraft(wayID, PhysicalOutputEndpoint(deviceUID: current.deviceUID, channelIndex: UInt32(channelIndex)))
    }

    private func setDraft(_ wayID: UUID, _ endpoint: PhysicalOutputEndpoint) {
        draft[wayID] = endpoint
        pruneDraft()
        errorText = nil
    }

    /// Drops edits that match what is stored or whose way no longer exists.
    private func pruneDraft() {
        guard !draft.isEmpty else { return }
        let stored = Dictionary(
            (document?.routing?.speakers.flatMap(\.ways) ?? []).map { ($0.id, $0.endpoint) }, uniquingKeysWith: { first, _ in first })
        draft = draft.filter { id, endpoint in stored[id].map { $0 != endpoint } ?? false }
    }

    func discardConnections() {
        draft = [:]
        errorText = nil
    }

    /// Stores the edited wiring. A blocked Apply stores nothing and puts the first reason in `errorText`.
    func applyConnections() {
        guard canEditConnections, let document, hasUnappliedConnections else { return }
        if let first = connectionIssues.first { return errorText = first.text }
        // E39 S8 (G10): wiring that the speaker layout made is changed in the layout, so both stay in step and the change
        // is Full setup's, with its mute and its crossover questions.
        if let moved = Self.arrangement(of: document, moving: draft) {
            var marked = document
            for way in document.routing?.speakers.flatMap(\.ways) ?? [] {
                if let new = draft[way.id] { marked.movedOutputs[new] = way.endpoint }
            }
            return editArrangement(marked, whenStored: { [weak self] in self?.draft = [:] }) { $0 = moved }
        }
        var next = document
        next.routing = effectiveRouting
        commit(next) { [weak self] in self?.draft = [:] }
    }

    /// A group's arrangement with its outputs brought to the edited wiring: each main speaker and sub keeps its place in
    /// the layout and takes the output its source plays on now, so wiring already swapped on this page is kept too. nil
    /// when the routing is no longer the layout's speakers (no layout, one device, other sources, ways or a matrix).
    private static func arrangement(
        of document: OutputSetupDocument, moving draft: [UUID: PhysicalOutputEndpoint]
    ) -> SystemArrangement? {
        guard var arrangement = document.arrangement, !arrangement.outputs.group.isSingleDevice,
              let routing = document.routing, routing.matrix.isEmpty,
              case .success(let made) = SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true),
              let compiled = made.speakerRouting, compiled.speakers.count == routing.speakers.count,
              routing.speakers.allSatisfy({ $0.ways.count == 1 }), compiled.speakers.allSatisfy({ $0.ways.count == 1 })
        else { return nil }
        // Pair each speaker the layout makes with a stored one of the same source: those on their own output first, so
        // two subs that share a source keep their places.
        var unpaired = routing.speakers
        var moves: [PhysicalOutputEndpoint: PhysicalOutputEndpoint] = [:]
        var elsewhere: [RoutedSpeaker] = []
        func pair(_ speaker: RoutedSpeaker, at index: Int) {
            let way = unpaired.remove(at: index).ways[0]
            moves[speaker.ways[0].endpoint] = draft[way.id] ?? way.endpoint
        }
        for speaker in compiled.speakers {
            if let index = unpaired.firstIndex(where: {
                $0.source == speaker.source && $0.ways[0].endpoint == speaker.ways[0].endpoint
            }) {
                pair(speaker, at: index)
            } else {
                elsewhere.append(speaker)
            }
        }
        for speaker in elsewhere {
            guard let index = unpaired.firstIndex(where: { $0.source == speaker.source }) else { return nil }
            pair(speaker, at: index)
        }
        // A managed LFE has no output of its own, whatever its entry says.
        let managed = arrangement.bass == .dspToSubOutputs
        func plays(_ speaker: ArrangedSpeaker) -> Bool { !(managed && speaker.role == .lowFrequencyEffects) }
        for index in arrangement.speakers.indices where plays(arrangement.speakers[index]) {
            if let new = arrangement.speakers[index].directEndpoint.flatMap({ moves[$0] }) {
                arrangement.speakers[index].feed = .direct(new)
            }
        }
        arrangement.subOutputs = arrangement.subOutputs.map { moves[$0] ?? $0 }
        return arrangement
    }

    // MARK: Old routing (E39 G4)

    /// The legacy routing E8 did not import, while some of its outputs are not wired in the document ("old routing, not
    /// imported"). Rebuilding writes speakers for it; the old field itself is never touched.
    var legacyNotice: LegacyRoutingNotice? {
        legacy()?.uncovered(by: OutputSetupDocument.endpoints(of: document?.routing ?? SpeakerRoutingConfiguration(enabled: false, speakers: [])))
    }

    /// Replaces the speakers on this page with ones built from the old routing, adding the devices it used to the group.
    /// The old routing is turned off in the same change.
    func rebuildFromLegacyRouting() {
        guard let document, canEditSpeakers, let notice = legacy() else { return }
        do {
            var next = document
            let rebuilt = try notice.rebuiltSpeakers()
            let speakers = rebuilt.speakers
            var routing = document.routing ?? SpeakerRoutingConfiguration(enabled: false, speakers: [])
            routing.speakers = speakers
            routing.matrix = []
            routing.enabled = true
            next.routing = routing
            next.group = OutputSetupDocument.merging(speakers.flatMap { $0.ways.map(\.endpoint) }, into: document.group)
            // Channels the old routes use may be past what the group counts (merging never raises existing members).
            for endpoint in OutputSetupDocument.endpoints(of: routing) {
                if let index = next.group.members.firstIndex(where: { $0.deviceUID == endpoint.deviceUID }),
                   Int(endpoint.channelIndex) >= next.group.members[index].channelsInUse {
                    next.group.members[index].channelsInUse = Int(endpoint.channelIndex) + 1
                }
            }
            write(next, with: rebuildStore ?? store) { [weak self] in
                self?.draft = [:]
                self?.rebuildNotes = rebuilt.notes
            }
        } catch { fail(error) }
    }
}
