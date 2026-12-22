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
        state.speakerRouting = engine.speakerRoutingConfiguration ?? state.speakerRouting
        return OutputSetupDocument(state: state)
    }

    /// Writes `document`: the arrangement (carrying the group) is stored on the selected system and the routing goes
    /// to the engine, which renders it from the next session build. Either refusal puts both back. Never writes the
    /// legacy `outputRouting` or the output device profile.
    func replaceSelectedOutputSetupDocument(
        _ document: OutputSetupDocument, groupsEnabled: Bool? = nil
    ) throws {
        guard groupsEnabled ?? FeatureFlags().isEnabled(.multiDAC) else { throw OutputSetupDocumentError.unavailable }
        if let issue = document.issue { throw OutputSetupDocumentError.invalid(issue) }
        let selectedOutput = engine.routeConfiguration.selectedOutputUID ?? selectedSystemProfile?.state.associatedOutputUID
        // E39 S2 (G1): a routing keeps its own group and leader; only a system with neither has nowhere to store them.
        if document.arrangement == nil, document.routing == nil, document.group.leaderUID != selectedOutput {
            throw OutputSetupDocumentError.leaderNeedsSelectedOutput(document.group.leaderUID)
        }
        let previousArrangement = selectedSystemProfile?.state.systemArrangement
        let previousRouting = engine.speakerRoutingConfiguration
        let previousBass = engine.bassManagementConfiguration
        let target = document.apply(to: selectedSystemProfile?.state ?? PlaybackSystemState())
        // E39 S4 (G6): a change to the arrangement's speakers, bass or subs (anything beyond its group) is applied by the
        // one place that compiles and writes an arrangement, so the output device profile, bass management and routing
        // follow it. A group-only change keeps the stored wiring.
        // S6b (G31): so is leaving a group, because the wiring the group compiled goes with it. A multi-way routing the
        // user wired on the device that is left stays as it is.
        let previousGroup = engine.recovery.publishedOutputGroup
        let remaining = document.group.leaderUID
        let leavesGroup = document.group.isSingleDevice
            && [previousGroup, previousArrangement?.outputs.group, engine.activeOutputGroup].contains { $0?.isSingleDevice == false }
        let dropsWiring = leavesGroup && !SystemArrangementApplier.keepsCrossover(target.speakerRouting, on: remaining)
        if let arrangement = target.systemArrangement,
           dropsWiring || Self.changesSpeakers(arrangement, from: previousArrangement) {
            let base = captureSystemState()
            try SystemArrangementApplier.apply(
                arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base),
                profiles: self, engine: engine, allowsOutputGroups: true)
            return
        }
        let previousOutput = engine.routeConfiguration.selectedOutputUID
        if leavesGroup { try engine.checkRemainingOutput(remaining) }
        // E39 S4 (G3): the engine refuses a routing that reads sub lanes while bass management is off (and bass management
        // on with no sub lanes), so both are written in one go: switching it on comes before the routing, off after it.
        var bass = previousBass
        if let routing = target.speakerRouting, routing.enabled { bass.enabled = routing.subwooferSourceCount > 0 }
        let bassFirst = bass.enabled && !previousBass.enabled
        do {
            // The device that is left becomes the selected output, which is what plays without a group (S6b, G31).
            if leavesGroup, previousOutput != remaining { try engine.selectOutput(uid: remaining) }
            if target.systemArrangement != previousArrangement {
                try replaceSelectedSystemArrangement(target.systemArrangement)
            }
            // E39 S5 (G7): the transport plays this group with its leader as the reference device. Stored before the
            // routing so a running session rebuilds once, from both.
            engine.setOutputGroup(document.group)
            guard target.speakerRouting != previousRouting else { return }
            if bassFirst { try replaceSelectedSystemBassManagement(bass) }
            try engine.replaceSpeakerRoutingConfiguration(target.speakerRouting)
            if !bassFirst, bass != previousBass { try replaceSelectedSystemBassManagement(bass) }
        } catch {
            engine.setOutputGroup(previousGroup)
            if engine.bassManagementConfiguration != previousBass { try? replaceSelectedSystemBassManagement(previousBass) }
            try? engine.replaceSpeakerRoutingConfiguration(previousRouting)
            try? replaceSelectedSystemArrangement(previousArrangement)
            if engine.routeConfiguration.selectedOutputUID != previousOutput { try? engine.selectOutput(uid: previousOutput) }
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
