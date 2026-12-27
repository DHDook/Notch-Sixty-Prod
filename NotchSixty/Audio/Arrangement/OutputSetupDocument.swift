import Foundation

// E39 S1 (design note 1): the one output setup the Output Routing page (S2, S3) and Full setup (S4) both edit: the
// output group, the speaker arrangement and the wiring. Neither page keeps a copy; the profile controller builds the
// document from the selected system and writes it back (`ProductProfileController+OutputSetup.swift`). Pure value
// type, main actor or any thread.
//
// Where each part is stored:
//   - the group lives in the arrangement's `SystemOutputs` (a single device is a group of one);
//   - speakers and bass stay in `SystemArrangement`;
//   - the wiring is E8's `SpeakerRoutingConfiguration`.
// A system with routing but no arrangement (E8 routing, or legacy `outputRouting` migrated by E8 S5) has no stored
// group: the document derives it from the wired endpoints, with the selected output as leader, which is the device the
// transport already uses as its reference (`SpeakerRoutingConfiguration.makeLivePlan`). The legacy `outputRouting`
// field is never written (E39 Q6); it stays for the flags-off path until the flag-cleanup phase deletes it.

struct OutputSetupDocument: Equatable, Sendable {
    var group: OutputGroup
    var arrangement: SystemArrangement?
    var routing: SpeakerRoutingConfiguration?

    /// Where the document's group came from, so the pages can say "derived from your wiring" (S2).
    enum GroupSource: Equatable, Sendable {
        /// Stored in the arrangement.
        case arrangement
        /// Implied by the routing's endpoints (no arrangement stored).
        case routing
        /// The selected output alone (no arrangement, no routing).
        case selectedOutput
    }

    var groupSource: GroupSource
    /// An edit's speakers that changed output, new output to old, for storing this document. Never read from a state.
    var movedOutputs: [PhysicalOutputEndpoint: PhysicalOutputEndpoint] = [:]

    init(group: OutputGroup, arrangement: SystemArrangement?, routing: SpeakerRoutingConfiguration?,
         groupSource: GroupSource) {
        self.group = group
        self.arrangement = arrangement
        self.routing = routing
        self.groupSource = groupSource
    }

    /// The document for a stored or live playback system. A legacy `outputRouting` with a physical crossover that has
    /// no stored `speakerRouting` yet is migrated here with E8's migration (the same one the profile load runs), so
    /// every way, sub, delay and limiter carries over. Returns nil when there is no output at all (no arrangement, no
    /// routing and no selected output).
    init?(state: PlaybackSystemState) {
        var routing = state.speakerRouting
        if routing == nil {
            routing = SpeakerRoutingMigration.migrate(
                routing: state.outputRouting, bassManagement: state.bassManagement,
                driverProcessing: state.speakerDriverProcessing).routing
        }
        if let arrangement = state.systemArrangement {
            // E8's routing editor could wire devices the arrangement does not list; the live wiring wins, so those
            // devices join the group (never past eight; `issue` then names the device that does not fit).
            let group = Self.merging(Self.liveEndpoints(of: routing), into: arrangement.outputs.group)
            self.init(group: group, arrangement: arrangement, routing: routing, groupSource: .arrangement)
            return
        }
        let wired = Self.liveEndpoints(of: routing)
        // E39 S2 (G1): a stored group (members and leader) wins; wired devices it lacks join it.
        if let stored = routing?.outputGroup, stored.leader != nil {
            self.init(group: Self.merging(wired, into: stored), arrangement: nil, routing: routing, groupSource: .routing)
            return
        }
        // Leader: the selected output (the transport's reference), then the legacy routing's reference device.
        let candidates = [state.associatedOutputUID, state.outputRouting?.resolvedReferenceDeviceUID]
        if let implied = OutputGroup.implied(by: wired, leaderCandidates: candidates) {
            self.init(group: implied, arrangement: nil, routing: routing, groupSource: .routing)
            return
        }
        guard let uid = state.associatedOutputUID, !uid.isEmpty else { return nil }
        self.init(
            group: OutputGroup(single: OutputGroupMember(deviceUID: uid, detectedChannelCount: 0, channelsInUse: 2)),
            arrangement: nil, routing: routing, groupSource: .selectedOutput)
    }

    /// `group` with every device `endpoints` use that it lacks added at the end, in order of first use, each using
    /// channels up to its highest wired channel. Existing members are never changed (raising the channels in use would
    /// change a stored arrangement's class), so a wired channel past a member's count shows up in `issue`. Stops adding
    /// at eight devices.
    static func merging(_ endpoints: [PhysicalOutputEndpoint], into group: OutputGroup) -> OutputGroup {
        guard let implied = OutputGroup.implied(by: endpoints, leaderCandidates: []) else { return group }
        var result = group
        for member in implied.members where result.member(member.deviceUID) == nil {
            guard let grown = try? result.adding(member) else { break }
            result = grown
        }
        return result
    }

    /// The endpoints of an enabled routing (a disabled routing drives nothing).
    static func liveEndpoints(of routing: SpeakerRoutingConfiguration?) -> [PhysicalOutputEndpoint] {
        guard let routing, routing.enabled else { return [] }
        return endpoints(of: routing)
    }

    /// Every physical output the routing drives: each way's endpoint, then matrix outputs, in order.
    static func endpoints(of routing: SpeakerRoutingConfiguration) -> [PhysicalOutputEndpoint] {
        routing.speakers.flatMap { $0.ways.map(\.endpoint) } + routing.matrix.map(\.output)
    }

    /// Fills each member's detected channel count from the device list (0 stays for a device that is not connected).
    /// The channels in use are never raised.
    func withDetectedChannels(from devices: [AudioOutputDevice]) -> OutputSetupDocument {
        var copy = self
        for index in copy.group.members.indices {
            if let device = devices.first(where: { $0.uid == copy.group.members[index].deviceUID }) {
                copy.group.members[index].detectedChannelCount = Int(device.outputChannelCount)
            }
        }
        copy.arrangement?.outputs.group = copy.group
        return copy
    }

    /// Why this document cannot be stored, or nil: the group is invalid, the arrangement's group differs from the
    /// document's, or a wired endpoint is off the group or past a member's channels in use.
    var issue: OutputGroupIssue? {
        do {
            try group.validate()
            for endpoint in Self.liveEndpoints(of: routing) { try group.check(endpoint) }
            return nil
        } catch let issue as OutputGroupIssue {
            return issue
        } catch {
            return nil
        }
    }

    /// The state with the document written: the arrangement (carrying the group) and the routing. The legacy
    /// `outputRouting`, the output device profile and everything else are left exactly as they are.
    func apply(to state: PlaybackSystemState) -> PlaybackSystemState {
        var result = state
        if var arrangement {
            arrangement.outputs.group = group
            result.systemArrangement = arrangement
        }
        if arrangement == nil, var stored = routing {
            // E39 S2 (G1): a routing-only system keeps its group beside the routing, but only when it says more than the
            // wired endpoints and the selected output already imply (an extra device, another leader, fewer channels).
            let implied = OutputGroup.implied(
                by: Self.liveEndpoints(of: stored),
                leaderCandidates: [state.associatedOutputUID, state.outputRouting?.resolvedReferenceDeviceUID])
            stored.outputGroup = group.hasSameShape(as: implied) ? nil : group
            result.speakerRouting = stored
        } else {
            result.speakerRouting = routing
        }
        return result
    }
}
