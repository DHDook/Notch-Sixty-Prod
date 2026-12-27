import Foundation

// E39 S1: the profile controller holds the selected system's `OutputSetupDocument`; the Output Routing page (S2, S3)
// and Full setup (S4) read it here and write it back here, so neither keeps a copy. Main actor, control plane only;
// nothing here runs on an audio thread, starts a transport or touches an arm. Behind `e39.multi-dac`: with the flag off
// the document is nil and writing it is refused, so today's setup, routing editor and E37 behaviour are unchanged.

enum OutputSetupDocumentError: Error, Equatable, LocalizedError {
    case unavailable
    case invalid(OutputGroupIssue)
    /// A system with neither an arrangement nor a routing keeps its leader in the selected output (E39 S2 G1: a routing
    /// stores its own group); changing it is a device switch, which the Output Routing page does.
    case leaderNeedsSelectedOutput(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Multi-DAC output groups are not available."
        case .invalid(let issue):
            return issue.errorDescription
        case .leaderNeedsSelectedOutput(let uid):
            return "Select \(uid) as the output to make it the clock leader."
        }
    }
}

extension ProductProfileController {
    /// The selected system's output setup, with the live routing and selected output. nil with `e39.multi-dac` off,
    /// with no selected system, or with no output at all.
    func selectedOutputSetupDocument(
        groupsEnabled: Bool? = nil
    ) -> OutputSetupDocument? {
        guard groupsEnabled ?? FeatureFlags().isEnabled(.multiDAC), var state = selectedSystemProfile?.state else { return nil }
        state.associatedOutputUID = engine.routeConfiguration.selectedOutputUID ?? state.associatedOutputUID
        state.outputRouting = engine.multiOutputRoutingConfiguration
        state.speakerRouting = speakerRoutingForEditing ?? state.speakerRouting
        return OutputSetupDocument(state: state)
    }

    /// Writes `document`: the arrangement (carrying the group) is stored on the selected system and the routing goes
    /// to the engine, which renders it from the next session build. Either refusal puts both back. Never writes the
    /// legacy `outputRouting` or the output device profile.
    func replaceSelectedOutputSetupDocument(
        _ document: OutputSetupDocument, groupsEnabled: Bool? = nil, lowerHighPass: HighPassConsent = .ask
    ) throws {
        guard groupsEnabled ?? FeatureFlags().isEnabled(.multiDAC) else { throw OutputSetupDocumentError.unavailable }
        setupResetNote = nil
        if let issue = document.issue { throw OutputSetupDocumentError.invalid(issue) }
        if let block = storedCrossoverBlock { throw block }  // E39 S6d (G68): before the first write
        let selectedOutput = engine.routeConfiguration.selectedOutputUID ?? selectedSystemProfile?.state.associatedOutputUID
        // E39 S2 (G1): a routing keeps its own group and leader; only a system with neither has nowhere to store them.
        if document.arrangement == nil, document.routing == nil, document.group.leaderUID != selectedOutput {
            throw OutputSetupDocumentError.leaderNeedsSelectedOutput(document.group.leaderUID)
        }
        let previousArrangement = selectedSystemProfile?.state.systemArrangement
        let previousRouting = speakerRoutingForEditing
        let previousBass = engine.bassManagementConfiguration
        let target = document.apply(to: selectedSystemProfile?.state ?? PlaybackSystemState())
        // E39 S6h: with groups in use the page's change is one setup change, checked before anything is written.
        if FeatureFlags().isEnabled(.multiDAC) {
            let setup: SpeakerSetupState
            var note: String?
            if let arrangement = target.systemArrangement, Self.changesSpeakers(arrangement, from: previousArrangement) {
                let base = captureSystemState()
                let speakers = try SpeakerSetupTargets.speakers(
                    arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base),
                    chosenOutput: nil, moved: document.movedOutputs, engine: engine, profiles: self)
                (setup, note) = (speakers.target, speakers.resetNote)
            } else {
                setup = SpeakerSetupTargets.wiring(
                    document, stored: selectedSystemProfile?.state ?? PlaybackSystemState(), engine: engine, profiles: self)
            }
            try changeSetup(setup, lowersHighPass: lowerHighPass == .confirmed)
            setupResetNote = note
            return
        }
        // E39 S4 (G6): a change to the arrangement's speakers, bass or subs (anything beyond its group) is applied by the
        // one place that compiles and writes an arrangement, so the output device profile, bass management and routing
        // follow it. A group-only change keeps the stored wiring.
        if let arrangement = target.systemArrangement, Self.changesSpeakers(arrangement, from: previousArrangement) {
            let base = captureSystemState()
            try SystemArrangementApplier.apply(
                arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base),
                profiles: self, engine: engine, allowsOutputGroups: true)
            return
        }
        // E39 S6g (G97): asked before the first write; confirmed, the same document is written again with the consent.
        if target.speakerRouting != previousRouting {
            try requireHighPassKept(by: target.speakerRouting, consent: lowerHighPass)
        }
        if target.systemArrangement != previousArrangement {
            try replaceSelectedSystemArrangement(target.systemArrangement)
        }
        // E39 S5 (G7): the transport plays this group with its leader as the reference device. Stored before the routing
        // so a running session rebuilds once, from both.
        let previousGroup = engine.recovery.publishedOutputGroup
        engine.setOutputGroup(document.group)
        guard target.speakerRouting != previousRouting else { return }
        // E39 S4 (G3): the engine refuses a routing that reads sub lanes while bass management is off (and bass management
        // on with no sub lanes), so both are written in one go: switching it on comes before the routing, off after it.
        var bass = previousBass
        if let routing = target.speakerRouting, routing.enabled { bass.enabled = routing.subwooferSourceCount > 0 }
        let bassFirst = bass.enabled && !previousBass.enabled
        do {
            if bassFirst { try replaceSelectedSystemBassManagement(bass) }
            try replaceSelectedSystemSpeakerRouting(target.speakerRouting, lowerHighPass: lowerHighPass)
            if !bassFirst, bass != previousBass { try replaceSelectedSystemBassManagement(bass) }
        } catch {
            engine.setOutputGroup(previousGroup)
            if bass != previousBass { try? replaceSelectedSystemBassManagement(previousBass) }
            try? replaceSelectedSystemSpeakerRouting(previousRouting, lowerHighPass: .goingBack)
            try? replaceSelectedSystemArrangement(previousArrangement)
            throw error
        }
    }

    /// True when `arrangement` differs from `previous` in more than its output group.
    private static func changesSpeakers(_ arrangement: SystemArrangement, from previous: SystemArrangement?) -> Bool {
        guard let previous else { return false }
        var normalised = arrangement
        normalised.outputs.group = previous.outputs.group
        return normalised != previous
    }
}
