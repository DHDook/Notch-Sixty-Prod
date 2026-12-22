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
        let hosts = batchableGraphHosts()
        #if DEBUG
        let outermost = !hosts.contains { $0.publishBatchOpen }
        #endif
        let opened = hosts.filter { $0.beginPublishBatch() }
        let stereo = transportSession.flatMap { session in session.unifiedGraphReadback.map { (session, $0) } }
        let outcome = Result { try body() }
        var flushError: Error?
        for host in opened {
            // G30: the stereo session settles its count and lane taps with what the batch did, not with what it held.
            let session = stereo?.1 === host ? stereo?.0 : nil
            let held = session?.heldGraphPublication
            let report = session == nil ? wideBatchBuildReport(for: host) : stereoBatchBuildReport(for: host, held: held)
            #if DEBUG
            let injected = outermost ? Self.failNextBatchEndForTesting(host) : nil
            let ended = Result { try host.endPublishBatch(completion: report) }
            let result = injected.map { .failure($0) } ?? ended
            #else
            let result = Result { try host.endPublishBatch(completion: report) }
            #endif
            session?.endHeldPublication(held, result)
            if case .failure(let error) = result { flushError = flushError ?? error }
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

    #if DEBUG
    /// Tests: the next outermost batch end fails with this error, once, as a publish the core could not allocate would: what
    /// the batch held is dropped and the old graph keeps rendering. (A light publish on the control thread has no other way
    /// to fail once its spec validated, so it cannot be provoked from outside.)
    static var batchEndFailureForTesting: Error?

    private static func failNextBatchEndForTesting(_ host: UnifiedGraphHost) -> Error? {
        guard let failure = batchEndFailureForTesting else { return nil }
        batchEndFailureForTesting = nil
        _ = try? host.apply(host.currentSpec, bypassingBatch: true)  // the running spec: drops the held one, changes nothing
        return failure
    }
    #endif

    /// A heavy batch publish builds off the main actor (`UnifiedGraphHost.endPublishBatch`). One that fails after its spec
    /// validated (out of memory, or a publish queue the render side never drained) left an earlier graph rendering. As
    /// `deferredGraphReport` does, the session that owns the host republishes the engine's committed state in step (never the
    /// batch's own spec, which a later edit may have replaced); only when that fails too does it show as the last error.
    private func wideBatchBuildReport(
        for host: UnifiedGraphHost
    ) -> @Sendable (Result<UnifiedGraphApplyResult, Error>, UnifiedGraphPreparedPublish.Plan) -> Void {
        { [weak self, weak host] outcome, _ in
            guard case .failure = outcome else { return }
            // A batch opened again before this runs holds the republish and publishes it at its end: still committed state.
            Task { @MainActor in
                guard let self, let host, self.lifecycle.state == .running,
                      self.nChannelTransportSession?.unifiedGraphReadback === host
                        || self.binauralHeadphoneTransportSession?.unifiedGraphReadback === host else { return }
                do {
                    try self.republishLiveGraph(self.currentLiveGraphInputs, offCaller: false)
                } catch {
                    self.setLastError(GraphPublishBatchFailure(underlying: error).localizedDescription)
                }
            }
        }
    }

    /// The same for the stereo session, which also counts the build when it ends and commits its lane taps (E31 S7 part 3,
    /// G30). A stopped session that is still installed has no host and still counts it; one the engine has removed is not
    /// looked up. A replacement is installed only after its first publish, so it has another live host and is not charged.
    private func stereoBatchBuildReport(
        for host: UnifiedGraphHost, held: HeldGraphPublication?
    ) -> @Sendable (Result<UnifiedGraphApplyResult, Error>, UnifiedGraphPreparedPublish.Plan) -> Void {
        { [weak self, weak host] outcome, _ in
            Task { @MainActor in
                guard let self, let session = self.transportSession,
                      session.unifiedGraphReadback.map({ $0 === host }) ?? true,
                      !session.finishHeldBuild(held, outcome), case .failure(let failure) = outcome,
                      self.lifecycle.state == .running else { return }
                self.setLastError(GraphPublishBatchFailure(underlying: failure).localizedDescription)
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
