import Foundation

// E23 S6b (G96): the live-graph republish of the N-channel and binaural transports, moved out of `AudioIOEngine.swift`.
// A heavy topology change (room or speaker FIRs, a new binaural response set) is validated synchronously and builds its
// snapshot off the main actor (`UnifiedGraphHost.applyOffCaller`); a build that fails after validation reports here.
extension AudioIOEngine {
    /// Builds the graph for `inputs` and moves the running graph to it. Throws (a named reason) and leaves the
    /// running graph untouched when the graph cannot take the edit; call it as the last step before committing state.
    /// A heavy edit returns once it is validated and swaps in when its build is done (tens of milliseconds at most);
    /// `offCaller: false` publishes in step.
    func republishLiveGraph(
        _ inputs: LiveGraphInputs, headphoneBase: UnifiedGraphSpec? = nil, routing: SpeakerRoutingConfiguration? = nil,
        offCaller: Bool = true
    ) throws {
        if let session = nChannelTransportSession {
            let configuration = try makeLiveGraphConfiguration(session: session, inputs: inputs, routing: routing)
            // E19 S6: a new topology rebuilds the graph, so the switch goes off first: the disarm word is stored with the
            // stage and the rebuilt graph carries it disarmed (a rebuild never fades through live treatment). A session
            // with a MIMO stage or a hosted Quiet Zone publishes synchronously (`republishGraph`).
            if session.mimoStageAttached { mimoGraphTreatment.graphRebuilt() }
            try session.republishGraph(configuration, deferred: offCaller ? deferredGraphReport(for: session) : nil)
        } else if let session = binauralHeadphoneTransportSession {
            guard let base = headphoneBase ?? session.unifiedGraphBaseSpec,
                  let shape = UnifiedGraphLayoutShape(roles: session.programLayout.roles) else {
                throw LiveNChannelTransportError.configurationChangeRequiresRestart
            }
            let program = try makeUnifiedProgramDSP(
                sampleRate: session.outputFormat.sampleRate, shape: shape, virtualSpeakers: true, inputs: inputs)
            let combinedDB = inputs.gain.inputPreampDB + inputs.gain.headroomAttenuationDB + inputs.gain.outputGainDB
            switch UnifiedGraphTranslator.binauralApplyProgram(
                base: base, programDSP: program, programGain: Float(DSPGainConfiguration.linearGain(forDB: combinedDB))
            ) {
            case .success(let spec):
                try session.republishGraph(spec, deferred: offCaller ? deferredGraphReport(for: session) : nil)
                if let headphoneBase { session.commitUnifiedGraphBaseSpec(headphoneBase) }
            case .failure(let reason): throw LiveNChannelTransportError.unifiedGraphRejected(reason)
            }
        } else {
            throw LiveNChannelTransportError.configurationChangeRequiresRestart
        }
    }

    /// The completion of a build off the main actor. A failure (one that passed validation, so out of memory or a publish
    /// queue the render side never drained) left the graph on an earlier edit while the engine already committed this one,
    /// so the committed state is republished in step while the session that asked for it still runs; only when that fails
    /// too does it show as the engine's last error (the running graph keeps rendering the earlier edit).
    private func deferredGraphReport(for session: AnyObject) -> @Sendable (Error?) -> Void {
        let owner = MainThreadWeak(session)
        return { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, let session = owner.value, self.lifecycle.state == .running,
                      self.nChannelTransportSession === session || self.binauralHeadphoneTransportSession === session
                else { return }
                do {
                    try self.republishLiveGraph(self.currentLiveGraphInputs, offCaller: false)
                } catch {
                    self.setLastError(error.localizedDescription)
                }
            }
        }
    }
}
