import Foundation

/// E31 S7 part 2b (G28): a publish batch failed to publish its final spec after every setter in it succeeded. The engine
/// already holds the new state while the old graph still renders; the caller puts its previous state back (in a batch of
/// its own, which then publishes nothing because that state is what renders).
struct GraphPublishBatchFailure: Error, LocalizedError {
    let underlying: Error
    var errorDescription: String? { "The new configuration could not be published: \(underlying.localizedDescription)" }
}

// E31 S7 part 2b (G28): one faded publish for a whole configuration change. A configuration snapshot restore and a Playback
// System switch set a dozen domains through their validated setters, and each setter publishes. Inside
// `batchingGraphPublishes` every setter still validates its graph (and throws, so the caller can roll back) and commits its
// state as before, but the running graph host only holds the spec; when the body returns, the host publishes the last spec
// once, as a linear crossfade from the old graph. No state between the first and last setter is ever heard.
//
// Realtime: control plane only (main actor; a heavy final spec builds on the host's deferred-build queue, as applyOffCaller).
// The audio thread sees one snapshot publish, the core's normal wait-free swap and fade; nothing here allocates or locks on it. Hosts that carry a live treatment (the hosted Quiet Zone feed, a MIMO stage)
// are left out of the batch: their sessions publish in step so arming always follows the publish it belongs to.
extension AudioIOEngine {
    /// Runs `body` with the running graph's publishes batched into one faded publish at the end. Nests: only the outermost
    /// call publishes. The publish happens whether `body` returns or throws (a body that throws has normally put its previous
    /// state back, so the batch publishes nothing or the state it left). A publish failure after a successful body throws
    /// `GraphPublishBatchFailure`; after a body that threw it is recorded as the engine's last error and the body's error is
    /// rethrown.
    func batchingGraphPublishes<T>(_ body: () throws -> T) throws -> T {
        let opened = batchableGraphHosts().filter { $0.beginPublishBatch() }
        let outcome = Result { try body() }
        var flushError: Error?
        for host in opened {
            do { try host.endPublishBatch(completion: batchBuildReport(for: host)) } catch { flushError = flushError ?? error }
        }
        switch outcome {
        case .success(let value):
            if let flushError { throw GraphPublishBatchFailure(underlying: flushError) }
            return value
        case .failure(let error):
            if let flushError { setLastError(GraphPublishBatchFailure(underlying: flushError).localizedDescription) }
            throw error
        }
    }

    /// A heavy batch publish builds off the main actor (`UnifiedGraphHost.endPublishBatch`). One that fails after its spec
    /// validated (out of memory, or a publish queue the render side never drained) left an earlier graph rendering. As
    /// `deferredGraphReport` does, the session that owns the host republishes the engine's committed state in step (never the
    /// batch's own spec, which a later edit may have replaced); only when that fails too does it show as the last error.
    private func batchBuildReport(
        for host: UnifiedGraphHost
    ) -> @Sendable (Result<UnifiedGraphApplyResult, Error>, UnifiedGraphPreparedPublish.Plan) -> Void {
        { [weak self, weak host] outcome, _ in
            guard case .failure(let failure) = outcome else { return }
            let reason = GraphPublishBatchFailure(underlying: failure).localizedDescription
            // A batch opened again before this runs holds the republish and publishes it at its end: still committed state.
            Task { @MainActor in
                guard let self, let host, self.lifecycle.state == .running else { return }
                if let session = self.transportSession, session.unifiedGraphReadback === host {
                    if !session.republishCommittedGraphInStep() { self.setLastError(reason) }
                } else if self.nChannelTransportSession?.unifiedGraphReadback === host
                            || self.binauralHeadphoneTransportSession?.unifiedGraphReadback === host {
                    do {
                        try self.republishLiveGraph(self.currentLiveGraphInputs, offCaller: false)
                    } catch {
                        self.setLastError(GraphPublishBatchFailure(underlying: error).localizedDescription)
                    }
                }
            }
        }
    }

    /// The graph hosts of the running sessions that a batch may hold: the stereo, N-channel and binaural transports' live
    /// hosts, without an N-channel host whose graph carries the MIMO stage (its rebuild disarms in step, E19 S6). A host that
    /// refuses the batch itself (hosted Quiet Zone feed) is filtered by `beginPublishBatch`.
    private func batchableGraphHosts() -> [UnifiedGraphHost] {
        var hosts: [UnifiedGraphHost] = []
        func add(_ host: UnifiedGraphHost?) {
            guard let host, !hosts.contains(where: { $0 === host }) else { return }
            hosts.append(host)
        }
        add(transportSession?.unifiedGraphReadback)
        if let session = nChannelTransportSession, !session.mimoStageAttached { add(session.unifiedGraphReadback) }
        add(binauralHeadphoneTransportSession?.unifiedGraphReadback)
        return hosts
    }
}
