import Foundation

// E8 S14: the engine side of the commissioning aids (mute, solo, Identify, held first start). Kept out of
// `AudioIOEngine.swift` (no slice makes it longer). Control plane, main actor; nothing here runs in an audio callback.
// The state lives in `TransportSessionState`; the overlay is applied where the routing is compiled
// (`compileRoutedAttachingTreatment`), so the stored routing, the profile and the editor never see it.
extension AudioIOEngine {
    var commissioningState: SpeakerCommissioningState { transport.commissioning }

    /// Whether the aids are on at all (flag) and a routing is set.
    var commissioningAvailable: Bool {
        FeatureFlags().isEnabled(.activeCommissioning) && speakerRoutingConfiguration?.enabled == true
    }

    /// The routing as compiled for the graph: the stored routing plus the commissioning overlay (flag off: unchanged).
    func commissioningOverlay(of routing: SpeakerRoutingConfiguration) -> SpeakerRoutingConfiguration {
        guard FeatureFlags().isEnabled(.activeCommissioning) else { return routing }
        return routing.applyingCommissioning(transport.commissioning).routing
    }

    /// Ways that cannot be silenced because their output already carries the most ROUTE entries the core allows.
    var unsilenceableWays: [UUID] {
        guard commissioningAvailable, let routing = speakerRoutingConfiguration else { return [] }
        return routing.applyingCommissioning(SpeakerCommissioningState(muted: Set(routing.allWays.map(\.id)))).unsilenceable
    }

    /// Replaces the commissioning state. Running on a routed live graph the edit is republished (a ROUTE gain edit, ramped
    /// over 5 ms); idle it is only stored. Throws, leaving the state as it was, when the graph refuses the edit.
    func setCommissioningState(_ state: SpeakerCommissioningState) throws {
        let previous = transport.commissioning
        guard state != previous else { return }
        transport.setCommissioning(state)
        guard lifecycleState != .idle, let session = nChannelTransportSession, session.routePlan.isRouted else { return }
        guard liveGraphEditsAvailable else {
            transport.setCommissioning(previous)
            throw LiveNChannelTransportError.configurationChangeRequiresRestart
        }
        do { try republishLiveGraph(currentLiveGraphInputs) } catch {
            transport.setCommissioning(previous)
            throw error
        }
    }

    // MARK: Confirmations

    var commissioningConfirmations: SpeakerCommissioningConfirmations {
        if let value = transport.commissioningConfirmations { return value }
        let loaded = transport.commissioningConfirmationStore.load()
        transport.setCommissioningConfirmations(loaded)
        return loaded
    }

    /// Ways to identify before programme audio plays on `deviceUID`; empty with the flag off.
    func unconfirmedCommissioningWays(deviceUID: String?) -> [UUID] {
        guard FeatureFlags().isEnabled(.activeCommissioning), let routing = speakerRoutingConfiguration,
              let uid = deviceUID ?? selectedOutputDevice?.uid else { return [] }
        return commissioningConfirmations.unconfirmedWays(in: routing, deviceUID: uid)
    }

    /// Stores the user's answer for these ways on the selected output and, when none remain unconfirmed, releases the hold
    /// (programme audio then returns through the same 5 ms ROUTE ramp).
    func confirmCommissioningWays(_ ids: [UUID]) throws {
        guard let routing = speakerRoutingConfiguration, let uid = selectedOutputDevice?.uid else { return }
        var value = commissioningConfirmations
        value.confirm(ids, in: routing, deviceUID: uid)
        value.reconcile(with: routing)
        transport.setCommissioningConfirmations(value)
        transport.commissioningConfirmationStore.save(value)
        if value.unconfirmedWays(in: routing, deviceUID: uid).isEmpty, transport.commissioning.holdProgramme {
            var next = transport.commissioning
            next.holdProgramme = false
            try setCommissioningState(next)
        }
    }

    /// Called when a routed session is built: solo and Identify never survive a stop, stale ways are dropped, and
    /// programme audio is held at silence until every way that is new or changed since it was confirmed is identified.
    func prepareCommissioningForStart(routing: SpeakerRoutingConfiguration, deviceUID: String) {
        guard FeatureFlags().isEnabled(.activeCommissioning) else {
            if !transport.commissioning.isDefault { transport.setCommissioning(SpeakerCommissioningState()) }
            return
        }
        var next = transport.commissioning.clearingTransient().pruned(to: Set(routing.allWays.map(\.id)))
        var known = commissioningConfirmations
        known.reconcile(with: routing)
        transport.setCommissioningConfirmations(known)
        next.holdProgramme = routing.enabled && !known.unconfirmedWays(in: routing, deviceUID: deviceUID).isEmpty
        transport.setCommissioning(next)
    }

    /// Plays or stops the Identify noise through the running routing's live generator. The caller sets the state first.
    func playIdentify(way wayID: UUID) throws {
        guard let routing = speakerRoutingConfiguration, routing.enabled else { throw SpeakerIdentifyError.routingRequired }
        guard let speaker = routing.speakers.first(where: { $0.ways.contains { $0.id == wayID } }),
              let way = speaker.ways.first(where: { $0.id == wayID }) else { throw SpeakerIdentifyError.wayNotFound }
        guard lifecycleState == .running, liveGraphEditsAvailable,
              let rate = selectedOutputDevice?.nominalSampleRate else { throw SpeakerIdentifyError.notRunning }
        try setLiveGenerator(try SpeakerIdentify.settings(for: way, sampleRate: rate), selection: SpeakerIdentify.selection(for: speaker))
    }

    func stopIdentify() throws {
        try setLiveGenerator(nil, selection: .allProgram(includeLFE: false))
    }
}
