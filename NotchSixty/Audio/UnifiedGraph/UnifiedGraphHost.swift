import Foundation
import os

enum UnifiedGraphError: Error, Equatable {
    case coreStatus(UInt32)
    case invalidConfiguration(String)
    case unsupportedConfiguration(String)
    /// E19 S12c: a post-only apply found the edit needs a rebuild (new topology, a non-live word, or a full mailbox).
    case requiresRebuild
}

/// Outcome of `UnifiedGraphHost.apply`.
enum UnifiedGraphApplyResult: Equatable {
    case unchanged
    /// Same topology: only the changed parameters were posted (ramped inside the stages).
    case posted(count: Int)
    /// New topology: published, so the core warms it up and fades from the old graph.
    case published
    /// E23 S6b (G96): a build off the caller was not swapped in because a later edit (or a release) superseded it. The later
    /// spec is the graph's, or is building.
    case superseded
    /// E23 S6b (G96): `applyOffCaller` validated the spec and is building its snapshot on a detached task; the completion
    /// reports how it ended. The recorded `spec` changes only when the build swaps in.
    case building
    /// E31 S7 part 2b (G28): a publish batch is open, so the spec was validated and held; `endPublishBatch` publishes the
    /// last one held, once, as a crossfade.
    case batched
}

/// E38 S27 part 4: the crossfade law of a rebuild (`n60_rebuild_options.reserved`), weakest first.
enum UnifiedGraphFadeLaw: UInt32, Comparable, Sendable {
    /// The two graphs may carry different programmes: old * cos + new * sin.
    case equalPower = 0
    /// Both carry the same programme: old * (1 - t) + new * t if the core finds that they delay every lane alike,
    /// equal-power otherwise.
    case linearAtEqualDelay = 2
    /// Always old * (1 - t) + new * t.
    case linear = 1

    private var strength: Int { self == .equalPower ? 0 : self == .linearAtEqualDelay ? 1 : 2 }
    static func < (a: Self, b: Self) -> Bool { a.strength < b.strength }
}

/// E23 S6 (G11): a graph snapshot built with `n60_graph_prepare` off the control thread, waiting for
/// `UnifiedGraphHost.applyPrepared` to swap it in. Frees a snapshot that was never published on deinit.
/// `@unchecked Sendable`: `lock` guards `raw`; the plan is immutable.
final class UnifiedGraphPreparedPublish: @unchecked Sendable {
    struct Plan: Sendable {
        let requested: UnifiedGraphSpec
        let adjusted: UnifiedGraphSpec
        /// What the caller asked for (nil: nothing), and the law this publish resolved to.
        let requestedLaw: UnifiedGraphFadeLaw?
        let law: UnifiedGraphFadeLaw
        let generation: UInt64
    }

    let plan: Plan
    private let lock = NSLock()
    private var raw: OpaquePointer?

    /// Any thread: validates the adjusted spec and builds its snapshot (the expensive half of a publish).
    init(_ plan: Plan) throws {
        self.plan = plan
        var out: OpaquePointer?
        let status = plan.adjusted.withDescription { n60_graph_prepare($0, &out) }
        guard status == N60_STATUS_OK, let out else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        raw = out
    }

    /// Hands the snapshot over once; nil after the first call.
    fileprivate func take() -> OpaquePointer? {
        lock.lock(); defer { lock.unlock() }
        let taken = raw
        raw = nil
        return taken
    }

    /// Takes back a snapshot that `n60_graph_publish_prepared` refused with QUEUE_FULL (the caller still owns it), so the
    /// swap can be retried.
    fileprivate func giveBack(_ snapshot: OpaquePointer) {
        lock.lock(); defer { lock.unlock() }
        precondition(raw == nil, "a prepared snapshot is handed back only after take")
        raw = snapshot
    }

    deinit { n60_graph_prepared_free(raw) }
}

/// Owns one libn60core graph on the control plane. Realtime use is limited to the graph
/// pointer handed to the bridge (`rawGraph`); everything else here runs on the control
/// thread and is serialised by a lock. The host must outlive any bridge that renders it.
///
/// Realtime notes (the documentation AGENTS.md section 4 asks for):
/// - allocation: none on the audio thread; the core allocates only in build and publish.
/// - synchronisation: the core's own wait-free snapshot swap and parameter mailbox.
/// - latency: `latencyFrames` reads `n60_graph_latency_frames`.
/// - rates: any native rate 8 kHz to 768 kHz; no resampling.
/// - channels: the spec decides; the stereo bridge hook requires two in and two out.
/// - reset: a rebuild fades from the old graph; the host never resets state in place.
/// `@unchecked Sendable`: `lock` guards every mutable field. Tests read `spec` directly once nothing builds; production code
/// outside this class reads `recordedSpec`.
final class UnifiedGraphHost: @unchecked Sendable {
    /// E23 S9 (G82): never reused in this process (`GraphHostInstanceID`); the overload step-down keys its baselines on it.
    let instanceID = GraphHostInstanceID.next()
    private let lock = NSLock()
    private var graph: OpaquePointer?
    private var limiterObservation: LimiterPeakObservation?  // E38 S44: under `lock`
    private var readingShares = DynamicsReadingShares()  // E38 S46, S47, S48: under `lock`
    private var publishedAt: TimeInterval = 0  // E38 S49 (G194): system uptime of the last publish; under `lock`
    private var riderSpentAtPublish = false  // The same: the kept stage already did nothing then; under `lock`
    private var riderMayHoldUntil: TimeInterval = 0  // E38 S48 (G189): system uptime; under `lock`
    private(set) var spec: UnifiedGraphSpec  // under `lock`: a heavy publish replaces it on `deferredBuildQueue`
    /// E33 S10: the input-over detector's live state, kept here so a spec applied later never switches it back.
    private var inputOverDetect = false
    private var inputOverGeneration: Float = 0
    /// E17 S4: the output dither stages the device needs (design note 11). Host-owned like the input-over detector, so every
    /// spec applied later (stereo, N-channel, routed, binaural) carries them; measurement and export hosts never set any (Q7).
    private var ditherGroups: [OutputDitherGroup] = []
    /// E17 S4: follows the output device's physical format and calls `setDither`. Ends with `release()`.
    var ditherFollower: OutputDitherFollower?

    init(spec: UnifiedGraphSpec) throws {
        self.spec = spec
        var built: OpaquePointer?
        let status = spec.withDescription { n60_graph_build($0, &built) }
        guard status == N60_STATUS_OK, let built else {
            throw UnifiedGraphError.coreStatus(status.rawValue)
        }
        graph = built
    }

    deinit {
        release()
    }

    /// Retires the graph under the host lock, so a concurrent `meter`, `apply` or readback sees
    /// either the live graph or none, never a freed one. Idempotent. Only after the bridge that
    /// renders the graph has been destroyed.
    func release() {
        lock.lock()
        let follower = ditherFollower
        ditherFollower = nil
        releaseLocked()
        lock.unlock()
        // Outside the lock: the follower's listener takes it in `setDither`, so its removal must never wait on it (E40 S3).
        follower?.stop()
    }

    private func releaseLocked() {
        // E20 S6 (G22): the workers are stopped and joined before the graph they run on is retired.
        endParallelRenderLocked()
        if let graph { n60_graph_retire(graph) }
        graph = nil
        unheardBuild = nil
        listenSession.clear()
        postedListen.removeAll()
        // A registered EXTERNAL processor's context (E26 S7b2) is freed only after the graph is retired.
        retained = nil
    }

    /// An object the graph's EXTERNAL callback points at (the ANC lane feed). Kept alive until `release`, which
    /// retires the graph first. Set once, before IO starts.
    /// Read and written under the host lock (G25), so a control call racing `release()` sees the resource or nil, and
    /// holds a strong reference to it while it works.
    var retainedResource: AnyObject? {
        get { lock.lock(); defer { lock.unlock() }; return retained }
        set { lock.lock(); defer { lock.unlock() }; retained = newValue; refreshIdlePolicyLocked() }
    }
    private var retained: AnyObject?

    // MARK: Idle render policy (E23 S5b)

    private var idleOptedIn = false

    /// A live transport (stereo, N-channel or binaural) opts its host in to the idle render path. Control thread, before IO
    /// starts. Measurement, export and offline hosts never call it. The switch still needs the `e23.idle-render` flag.
    func enableIdleRender() {
        lock.lock(); defer { lock.unlock() }
        idleOptedIn = true
        refreshIdlePolicyLocked()
    }

    /// Posts the switch again from the current flag value (a flag change, or a test).
    func refreshIdlePolicy() {
        lock.lock(); defer { lock.unlock() }
        refreshIdlePolicyLocked()
    }

    /// The value last posted to the core: flag on, opted in, no ANC lane feed bound.
    var idlePolicyOn: Bool {
        lock.lock(); defer { lock.unlock() }
        return IdleRenderPolicy.policy(flag: IdleRenderPolicy.isEnabled, optedIn: idleOptedIn, ancFeedBound: retained != nil)
    }

    /// The core's idle counters (control thread, any time). Nil when the graph is released.
    func idleStatus() -> n60_idle_status? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        var status = n60_idle_status()
        status.structSize = UInt32(MemoryLayout<n60_idle_status>.size)
        guard n60_graph_get_idle_status(graph, &status) == N60_STATUS_OK else { return nil }
        return status
    }

    private func refreshIdlePolicyLocked() {
        guard let graph else { return }
        let on = IdleRenderPolicy.policy(flag: IdleRenderPolicy.isEnabled, optedIn: idleOptedIn, ancFeedBound: retained != nil)
        n60_graph_set_idle_policy(graph, on ? 1 : 0)
    }

    /// E26 S7b2: sum of the trip counts of the guard stages, read from the newest published snapshot. Control thread.
    func guardTripCount(stageIds: [UInt32]) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return 0 }
        var total: UInt64 = 0
        for id in stageIds {
            var status = n60_guard_status()
            status.structSize = UInt32(MemoryLayout<n60_guard_status>.size)
            if n60_graph_read_guard(graph, id, &status) == N60_STATUS_OK { total &+= status.tripCount }
        }
        return total
    }

    /// The graph pointer for `N60RealtimeAudioBridgeSetUnifiedGraph`. Valid while the host lives.
    var rawGraph: UnsafeMutableRawPointer? {
        lock.lock(); defer { lock.unlock() }
        return graph.map { UnsafeMutableRawPointer($0) }
    }

    /// E27 S2c. Control plane, under the host lock. The newest `frames` samples of lanes 0 and 1 of an analyser tap
    /// stage, taken at one start index (so the channels stay aligned). nil when the stage is not in the live graph,
    /// holds fewer than `frames` samples since the last rebuild (a new snapshot starts empty), or the range was
    /// overwritten while reading (the seqlock refuses it).
    ///
    /// `since`: samples written before this index (the ring held them frozen while demand was off) are not used; a
    /// rebuild restarts the count, so a `since` above the current count is ignored.
    func readAnalyserTap(stageId: UInt32, frames: Int, since: UInt64 = 0) -> (left: [Float], right: [Float])? {
        lock.lock(); defer { lock.unlock() }
        return readAnalyserTapLocked(stageId: stageId, frames: frames, since: since)
    }

    /// E27 S4 (G17). Control plane. Remembers where the ring stands now, for `readAnalyserTapSinceBaseline`. The
    /// baselines live with the host and are dropped by a rebuild (a rebuild empties the rings), so a stale value can
    /// never hide the samples of the new ring.
    func markAnalyserTapBaseline(stageId: UInt32) {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return }
        var written: UInt64 = 0
        guard n60_graph_read_capture(graph, stageId, 0, 0, nil, 0, &written) == N60_STATUS_OK else { return }
        analyserTapBaselines[stageId] = written
    }

    /// The baseline marked for `stageId` (0 when none, or when a rebuild dropped it).
    func analyserTapBaseline(stageId: UInt32) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return analyserTapBaselines[stageId] ?? 0
    }

    func clearAnalyserTapBaselines() {
        lock.lock(); defer { lock.unlock() }
        analyserTapBaselines.removeAll()
    }

    /// `readAnalyserTap` using the stored baseline of the stage.
    func readAnalyserTapSinceBaseline(stageId: UInt32, frames: Int) -> (left: [Float], right: [Float])? {
        lock.lock(); defer { lock.unlock() }
        return readAnalyserTapLocked(stageId: stageId, frames: frames, since: analyserTapBaselines[stageId] ?? 0)
    }

    private var analyserTapBaselines: [UInt32: UInt64] = [:]

    private func readAnalyserTapLocked(stageId: UInt32, frames: Int, since: UInt64) -> (left: [Float], right: [Float])? {
        guard frames > 0, frames <= Int(UnifiedGraphAnalyserTaps.capacityFrames) / 2 else { return nil }
        guard let graph else { return nil }
        var written: UInt64 = 0
        guard n60_graph_read_capture(graph, stageId, 0, 0, nil, 0, &written) == N60_STATUS_OK,
              written >= UInt64(frames) else { return nil }
        let floor = since <= written ? since : 0
        guard written - floor >= UInt64(frames) else { return nil }
        let start = written - UInt64(frames)
        var lanes: [[Float]] = []
        for lane in UInt32(0)..<2 {
            var buffer = [Float](repeating: 0, count: frames)
            var after: UInt64 = 0
            let status = buffer.withUnsafeMutableBufferPointer {
                n60_graph_read_capture(graph, stageId, lane, start, $0.baseAddress, UInt32(frames), &after)
            }
            guard status == N60_STATUS_OK else { return nil }
            lanes.append(buffer)
        }
        return (lanes[0], lanes[1])
    }

    /// E27 S2c. Samples the tap has written so far (0 when the stage is absent).
    func analyserTapWritten(stageId: UInt32) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return 0 }
        var written: UInt64 = 0
        guard n60_graph_read_capture(graph, stageId, 0, 0, nil, 0, &written) == N60_STATUS_OK else { return 0 }
        return written
    }

    /// E9 S7: a copy of the published spec, read under the host lock. Control plane.
    /// E17 S4: without the host-owned DITHER stages, so the export and the headroom model read the program chain, not the
    /// quantiser at the device.
    var currentSpec: UnifiedGraphSpec {
        lock.lock(); defer { lock.unlock() }
        var out = withoutSpentRiderStageLocked(spec)
        out.stages.removeAll { $0.kind == N60_STAGE_DITHER.rawValue }
        // E23 S7b: the overload shed belongs to this live host; a spec copied for export or measurement builds unshed.
        for index in out.stages.indices { out.stages[index].flags &= ~UInt32(N60_STAGE_FLAG_SHED) }
        return out
    }

    /// E31 S2 (G7): the spec as the running graph was built, with the host's DITHER stages in place (and without the
    /// overload shed flags, which belong to this live host), for the bit-exact evaluator: `currentSpec` strips the dither,
    /// so a caller passing it would miss a quantiser the host added at apply time. Read under the host lock. Control plane.
    var appliedSpec: UnifiedGraphSpec {
        lock.lock(); defer { lock.unlock() }
        var out = withDitherLocked(withoutSpentRiderStageLocked(spec))
        for index in out.stages.indices { out.stages[index].flags &= ~UInt32(N60_STAGE_FLAG_SHED) }
        return out
    }

    /// The recorded spec exactly as it is, host stages and shed flags included, for a caller that edits and re-applies it (E40
    /// S4). Read under the host lock. Control plane.
    var recordedSpec: UnifiedGraphSpec { lock.lock(); defer { lock.unlock() }; return spec }

    var inputChannels: UInt32 { lock.lock(); defer { lock.unlock() }; return spec.inputChannels }
    var outputChannels: UInt32 { lock.lock(); defer { lock.unlock() }; return spec.outputChannels }

    /// Moves the graph to `newSpec`: parameter posts when only live values differ, a
    /// faded rebuild otherwise. Safe to call while a bridge is rendering the graph.
    ///
    /// `linearFade`: a rebuild crossfades with the linear law (old * (1 - t) + new * t) instead of
    /// equal-power. Use it when old and new graphs carry the same signal, as an EQ bypass, A/B or
    /// audition switch does (E27 S3b): an equal-power fade of two copies of one signal at different
    /// gains swells past both by up to 3 percent in the middle. A PEQ filter-type change with `linearFade` is
    /// always a faded rebuild, never a live coefficient post (E27 G22). With `onlyAtEqualDelay` the linear law holds only
    /// where the core finds that both graphs delay every lane alike.
    ///
    /// E38 S27 part 4 (G163): without `linearFade`, a rebuild whose stages differ only by ones that pass the same programme
    /// (`UnifiedGraphSpec.carriesSameProgramme`) takes the linear law too, where the delays match.
    ///
    /// `bypassingBatch` (E31 S7 part 2b): publish now even while a publish batch is open, for a session whose publish must be
    /// in step (a MIMO stage or the hosted Quiet Zone feed: arming follows the publish). The batch then holds nothing older.
    @discardableResult
    func apply(
        _ newSpec: UnifiedGraphSpec, linearFade: Bool = false, onlyAtEqualDelay: Bool = false, bypassingBatch: Bool = false
    ) throws -> UnifiedGraphApplyResult {
        lock.lock(); defer { lock.unlock() }
        if batchDepth > 0 {
            guard bypassingBatch else { return try holdInBatchLocked(newSpec) }
            batchedSpec = nil
        }
        let result = try applyLocked(newSpec, requestedLaw: Self.requestedLaw(linearFade, onlyAtEqualDelay))
        unheardBuild = nil
        // Supersedes a build in flight (E23 S6). Only on success (E23 S6b): a refused edit leaves the graph as it was, so a
        // build of the last accepted edit still swaps in.
        preparedGeneration &+= 1
        retuneParallelRenderLocked()
        return result
    }

    // MARK: Publish built off the caller's thread (E23 S6, G11; `applyOffCaller` since E23 S6b)

    /// Step 1, any thread: what a publish of `requested` would build, or nil when `apply` would post parameters or change
    /// nothing (no build needed). A spec the core would refuse throws here (`n60_graph_validate`, E23 S6b) and leaves any
    /// build in flight alone; an accepted one takes a new generation, which supersedes any build in flight. `buildsOffCaller`:
    /// the caller hands the plan to `buildOffCaller` next.
    func planPreparedPublish(
        _ requested: UnifiedGraphSpec, linearFade: Bool = false, onlyAtEqualDelay: Bool = false, buildsOffCaller: Bool = false
    ) throws -> UnifiedGraphPreparedPublish.Plan? {
        lock.lock(); defer { lock.unlock() }
        guard graph != nil else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        let adjusted = adjustedLocked(requested)
        if adjusted == spec || (adjusted.hasSameTopology(as: spec) && !(linearFade && adjusted.changesPeqBandType(since: spec))) {
            return nil  // the caller applies synchronously next, which supersedes a build in flight on success
        }
        let status = adjusted.withDescription { n60_graph_validate($0) }
        guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        preparedGeneration &+= 1
        if buildsOffCaller { generationBuilding = preparedGeneration }
        let requestedLaw = Self.requestedLaw(linearFade, onlyAtEqualDelay)
        let law = fadeLawLocked(for: adjusted, requested: requestedLaw)
        unheardBuild = (adjusted, law)
        return UnifiedGraphPreparedPublish.Plan(requested: requested, adjusted: adjusted, requestedLaw: requestedLaw, law: law,
                                                generation: preparedGeneration)
    }

    /// Step 3, control thread: swaps a prepared snapshot in, with the fade law of its plan. A build superseded by a later
    /// plan or apply returns `.superseded`; one whose host-adjusted spec no longer matches falls back to `apply`. A full
    /// publish queue throws `coreStatus(QUEUE_FULL)` and keeps the plan current, with the snapshot back in `prepared`, so
    /// the caller may collect and retry.
    @discardableResult
    func applyPrepared(_ prepared: UnifiedGraphPreparedPublish) throws -> UnifiedGraphApplyResult {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        guard prepared.plan.generation == preparedGeneration else { return .superseded }
        guard adjustedLocked(prepared.plan.requested) == prepared.plan.adjusted, let raw = prepared.take() else {
            // A head turn made while this built is newer than the pose in the plan, and goes out with the edit (E31 G43).
            var requested = prepared.plan.requested
            if let livePose = binauralPoseLocked(spec), binauralPoseLocked(requested) != nil,
               let index = requested.stages.firstIndex(where: { $0.stageId == N60_LSTAGE_BINAURAL }) {
                requested.stages[index].params.replaceSubrange(0..<3, with: livePose)
            }
            let result = try applyLocked(requested, requestedLaw: prepared.plan.requestedLaw, law: prepared.plan.law)
            unheardBuild = nil
            preparedGeneration &+= 1  // one swap per plan
            retuneParallelRenderLocked()
            return result
        }
        setFadeLaw(prepared.plan.law)
        willPublishLocked(graph)
        let status = n60_graph_publish_prepared(graph, raw)
        if status == N60_STATUS_QUEUE_FULL {
            prepared.giveBack(raw)  // still the caller's (graph.h); the generation stays, so a retry can swap it
            throw UnifiedGraphError.coreStatus(status.rawValue)
        }
        preparedGeneration &+= 1  // one swap per plan
        guard status == N60_STATUS_OK else {
            n60_graph_prepared_free(raw)
            throw UnifiedGraphError.coreStatus(status.rawValue)
        }
        // The live head pose (posted straight to the mailbox while this built) wins over the pose the spec was made with.
        let livePose = binauralPoseLocked(spec)
        let result = didPublishLocked(prepared.plan.adjusted)
        unheardBuild = nil
        if let livePose { carryBinauralPoseLocked(livePose, graph: graph) }
        retuneParallelRenderLocked()
        return result
    }

    /// The BINAURAL stage's yaw, pitch and roll when it was built with head tracking (more than one orientation).
    private func binauralPoseLocked(_ of: UnifiedGraphSpec) -> [Float]? {
        guard let index = of.stages.firstIndex(where: { $0.stageId == N60_LSTAGE_BINAURAL }),
              of.stages[index].params.count >= 5, of.stages[index].params[4] > 1 else { return nil }
        return Array(of.stages[index].params[0..<3])
    }

    /// Posts `pose` to the just-published snapshot when the snapshot's own pose differs.
    private func carryBinauralPoseLocked(_ pose: [Float], graph: OpaquePointer) {
        guard let built = binauralPoseLocked(spec), built != pose,
              let index = spec.stages.firstIndex(where: { $0.stageId == N60_LSTAGE_BINAURAL }) else { return }
        let stageId = spec.stages[index].stageId
        let records = pose.enumerated().map {
            n60_param_record(stageId: stageId, paramIndex: UInt32($0.offset), value: $0.element, reserved: 0)
        }
        let status = records.withUnsafeBufferPointer { n60_graph_post_params(graph, $0.baseAddress, UInt32($0.count)) }
        guard status == N60_STATUS_OK else { return }  // the next pose post moves it; until then the built pose holds
        for (offset, value) in pose.enumerated() { spec.stages[index].params[offset] = value }
    }

    // MARK: Production publish off the caller (E23 S6b, G96)

    /// Specs whose parameter floats (FIR taps, convolution and binaural responses) total at least this many build off the
    /// caller in `applyOffCaller`; lighter ones apply synchronously, as `apply` does. Below 65,536 floats (a 32,768-tap
    /// stereo room filter) the build is a fraction of a millisecond (R14/R15 publish_ms about 0.1 ms); eight
    /// 262,144-tap filters take about 10 ms (R16).
    static let defaultOffCallerBuildFloats = 65_536
    private var offCallerBuildFloatsValue = UnifiedGraphHost.defaultOffCallerBuildFloats
    /// Tests lower it to 0 to send every topology change through the detached build.
    var offCallerBuildFloats: Int {
        get { lock.lock(); defer { lock.unlock() }; return offCallerBuildFloatsValue }
        set { lock.lock(); offCallerBuildFloatsValue = max(0, newValue); lock.unlock() }
    }
    private let deferredBuilds = NSCondition()
    private var deferredBuildsInFlight = 0
    /// Tests: when set, a deferred build waits on it after building and before its swap, so a test can land edits while
    /// the build is in flight.
    var deferredSwapGateForTesting: DispatchSemaphore? {
        get { lock.lock(); defer { lock.unlock() }; return deferredSwapGate }
        set { lock.lock(); deferredSwapGate = newValue; lock.unlock() }
    }
    private var deferredSwapGate: DispatchSemaphore?
    /// Tests (E23 G112): when set, a deferred build ends in this failure after the gate instead of swapping in, so a
    /// session test can fail a build without an out-of-memory or a full publish queue.
    var deferredBuildFailureForTesting: Error? {
        get { lock.lock(); defer { lock.unlock() }; return deferredBuildFailure }
        set { lock.lock(); deferredBuildFailure = newValue; lock.unlock() }
    }
    private var deferredBuildFailure: Error?

    /// The production publish (stereo, N-channel and binaural transports, the measurement session). Validates `newSpec`
    /// against the core synchronously and throws on refusal, before the caller commits anything. A parameter post, an
    /// unchanged spec or a light spec applies at once, as `apply` does. A heavy topology change returns `.building`: its snapshot builds on `deferredBuildQueue` and swaps in
    /// later; `completion` (any thread, never called synchronously) then gets `.published`, `.superseded` or the error.
    /// Until then `spec` is the old graph's.
    @discardableResult
    func applyOffCaller(
        _ newSpec: UnifiedGraphSpec, linearFade: Bool = false, onlyAtEqualDelay: Bool = false,
        completion: (@Sendable (Result<UnifiedGraphApplyResult, Error>) -> Void)? = nil
    ) throws -> UnifiedGraphApplyResult {
        if let held = try holdInBatch(newSpec) { return held }
        guard newSpec.parameterFloatCount >= offCallerBuildFloats,
              let plan = try planPreparedPublish(
                  newSpec, linearFade: linearFade, onlyAtEqualDelay: onlyAtEqualDelay, buildsOffCaller: true) else {
            return try apply(newSpec, linearFade: linearFade, onlyAtEqualDelay: onlyAtEqualDelay)
        }
        buildOffCaller(plan, completion: completion)
        return .building
    }

    /// Builds `plan` on `deferredBuildQueue` and swaps it in (`applyOffCaller`, and a heavy batch end).
    private func buildOffCaller(
        _ plan: UnifiedGraphPreparedPublish.Plan,
        completion: (@Sendable (Result<UnifiedGraphApplyResult, Error>) -> Void)?
    ) {
        deferredBuildStarted()
        // E23 S9 part 2 (G101): the build, the swap and its synchronous fallback (`applyLocked` under the host lock) run
        // on a GCD queue of their own, never on Swift's cooperative pool, so a wait on the host lock or the publish queue
        // blocks no pool thread.
        Self.deferredBuildQueue.async { [self] in
            let outcome: Result<UnifiedGraphApplyResult, Error>
            do {
                // A plan superseded while it queued is not built (bounds the work a burst of edits leaves behind).
                guard isCurrentPlan(plan) else {
                    noLongerBuilding(plan)
                    completion?(.success(.superseded))
                    deferredBuildFinished()
                    return
                }
                let prepared = try UnifiedGraphPreparedPublish(plan)
                holdAtTestingGate()
                if let injected = deferredBuildFailureForTesting { throw injected }
                outcome = .success(try Self.swapRetryingQueueFullBlocking(prepared, into: self))
            } catch UnifiedGraphError.invalidConfiguration("graph released") {
                outcome = .success(.superseded)  // the session tore the graph down while it built
            } catch {
                outcome = .failure(error)
            }
            noLongerBuilding(plan)
            completion?(outcome)
            deferredBuildFinished()
        }
    }

    /// The generation of the newest build planned for `buildOffCaller` that has not ended, set with its plan. Under the lock.
    private var generationBuilding: UInt64?

    /// True while a build is in flight that nothing has superseded: it will swap in, or fail and be repaired. Under the lock.
    private var currentBuildInFlightLocked: Bool { generationBuilding == preparedGeneration }

    private func noLongerBuilding(_ plan: UnifiedGraphPreparedPublish.Plan) {
        lock.lock(); defer { lock.unlock() }
        if generationBuilding == plan.generation { generationBuilding = nil }
    }

    /// The queue `applyOffCaller` builds and swaps on (concurrent: builds for different hosts run side by side; one host's
    /// swaps serialise on its lock, and latest-wins drops a superseded one).
    private static let deferredBuildQueueKey = DispatchSpecificKey<Bool>()
    private static let deferredBuildQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "n60.graph.deferred-build", qos: .userInitiated, attributes: .concurrent)
        queue.setSpecific(key: deferredBuildQueueKey, value: true)
        return queue
    }()

    /// Tests: true on the `applyOffCaller` build queue (its completion runs there).
    static var isOnDeferredBuildQueue: Bool { DispatchQueue.getSpecific(key: deferredBuildQueueKey) == true }

    private func isCurrentPlan(_ plan: UnifiedGraphPreparedPublish.Plan) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return plan.generation == preparedGeneration
    }

    private func deferredBuildStarted() {
        deferredBuilds.lock(); deferredBuildsInFlight += 1; deferredBuilds.unlock()
    }

    private func deferredBuildFinished() {
        deferredBuilds.lock(); defer { deferredBuilds.unlock() }
        deferredBuildsInFlight -= 1
        deferredBuilds.broadcast()
    }

    private func holdAtTestingGate() { deferredSwapGateForTesting?.wait() }

    /// Tests: waits until every `applyOffCaller` build has swapped (or failed) and called its completion. False on timeout.
    @discardableResult
    func waitForDeferredBuilds(timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        deferredBuilds.lock(); defer { deferredBuilds.unlock() }
        while deferredBuildsInFlight > 0 {
            if !deferredBuilds.wait(until: deadline) { return deferredBuildsInFlight == 0 }
        }
        return true
    }

    /// Swaps `prepared` in, collecting and retrying while the publish queue is full (the realtime side has not taken the
    /// previous snapshot yet), for up to about 200 ms; then the QUEUE_FULL error is thrown. Blocks the calling thread
    /// between attempts (the `applyOffCaller` build queue only).
    private static func swapRetryingQueueFullBlocking(_ prepared: UnifiedGraphPreparedPublish, into host: UnifiedGraphHost) throws
        -> UnifiedGraphApplyResult {
        var attempt = 0
        while true {
            do {
                return try host.applyPrepared(prepared)
            } catch UnifiedGraphError.coreStatus(N60_STATUS_QUEUE_FULL.rawValue) where attempt < 100 {
                attempt += 1
                host.collect()
                usleep(2_000)
            }
        }
    }

    /// Bumped by every plan, apply and swap; a prepared build swaps only while it still holds the newest number.
    private var preparedGeneration: UInt64 = 0

    /// E19 S12c: moves the graph to `newSpec` only when every change is a live parameter post. Anything that would rebuild
    /// (a topology change, a word that is not live, a full mailbox) throws `requiresRebuild` and leaves the graph and the
    /// recorded spec exactly as they were. Used while a stage is armed, where a rebuild would disarm it.
    @discardableResult
    func applyPostOnly(_ newSpec: UnifiedGraphSpec) throws -> UnifiedGraphApplyResult {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        // E31 S7 part 2b: a batch publishes its held spec at the end, which would override a post made under it.
        guard batchDepth == 0 else { throw UnifiedGraphError.requiresRebuild }
        var wanted = withRiderReleaseLocked(withShedFlagsLocked(withDitherLocked(newSpec)))
        if let index = inputOversIndexLocked(in: wanted) {
            wanted.stages[index].params = [inputOverDetect ? 1 : 0, inputOverGeneration]
        }
        if wanted == spec {
            preparedGeneration &+= 1  // supersedes a build in flight (E23 S6), only on success (S6b)
            unheardBuild = nil
            return .unchanged
        }
        guard wanted.hasSameTopology(as: spec), !wanted.changesPeqBandType(since: spec) else { throw UnifiedGraphError.requiresRebuild }
        let records = wanted.changedParameters(since: spec)
        if records.isEmpty {
            preparedGeneration &+= 1
            unheardBuild = nil
            spec = wanted
            return .unchanged
        }
        let status = records.withUnsafeBufferPointer { n60_graph_post_params(graph, $0.baseAddress, UInt32($0.count)) }
        guard status == N60_STATUS_OK else {
            if status == N60_STATUS_UNSUPPORTED || status == N60_STATUS_QUEUE_FULL { throw UnifiedGraphError.requiresRebuild }
            throw UnifiedGraphError.coreStatus(status.rawValue)
        }
        preparedGeneration &+= 1
        unheardBuild = nil
        spec = wanted
        graphChanges &+= 1
        return .posted(count: records.count)
    }

    // MARK: Publish batch (E31 S7 part 2b, G28)

    /// Open batches; only the outermost `endPublishBatch` publishes.
    private var batchDepth = 0
    /// The last spec an `apply` or `applyOffCaller` handed in while a batch was open (validated, not yet published).
    private var batchedSpec: UnifiedGraphSpec?
    /// The output dither changed while the open batch held no spec (E31 S7 part 4, G40). The batch then has no edit of its
    /// own, so it must not hold the running spec: that would replace an edit still building.
    private var batchedDitherOnly = false
    /// Spec applies that reached the render side (a spec parameter post, a publish, a prepared swap), under the lock. Live
    /// posts outside a spec apply (head pose, listen, solo, shed, input overs) are not counted.
    private var graphChanges: UInt64 = 0

    /// Spec applies made since the host was built: one per spec parameter post, publish or prepared swap. Control plane;
    /// tests and diagnostics read it to count the publishes an action made.
    var graphChangeCount: UInt64 { lock.lock(); defer { lock.unlock() }; return graphChanges }

    /// True while a publish batch is open.
    var publishBatchOpen: Bool { lock.lock(); defer { lock.unlock() }; return batchDepth > 0 }

    /// E31 S7 part 2b (G28): opens a publish batch. Until the matching `endPublishBatch`, `apply` and `applyOffCaller`
    /// validate their spec against the core (and throw on refusal, as they do outside a batch) but publish nothing: the
    /// running graph keeps rendering its spec, so no state between the first and last edit is ever heard. Batches nest.
    /// Refused (false, nothing opened) for a host that carries an EXTERNAL resource (the hosted Quiet Zone feed): its
    /// session arms the feed right after each publish, so its publishes stay in step. Control thread.
    func beginPublishBatch() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard graph != nil, retained == nil else { return false }
        if batchDepth == 0 { batchedSpec = nil; batchedDitherOnly = false }
        batchDepth += 1
        return true
    }

    /// Closes a batch. The outermost close publishes the last spec held, once, as a faded rebuild with the linear law
    /// (old * (1 - t) + new * t over the core's 20 ms rebuild fade: both graphs carry the same programme, so the linear law
    /// neither swells nor steps; a build the batch overtook before it played can weaken the law, `fadeLawLocked`). It is a rebuild even when only parameters changed, so no parameter ramps through the states
    /// between the old and new configuration. A batch that held nothing, or whose last spec is the running one, publishes
    /// nothing. One in which only the output dither changed publishes the running spec with it, unless a build is in flight:
    /// that build brings the new dither when it swaps in (`applyPrepared`), or its repair does when it fails, so the edit it
    /// carries is kept and there is one fade (G40). A light spec publishes on the calling thread; a heavy one (`offCallerBuildFloats`, as `applyOffCaller`)
    /// builds off it and returns `.building`; `completion` (any thread, never synchronously) then gets the outcome and the
    /// plan (its `requested` is the held spec), so a failure can be published again in step. Throws, leaving the old graph rendering, when the core refuses.
    @discardableResult
    func endPublishBatch(
        completion: (@Sendable (Result<UnifiedGraphApplyResult, Error>, UnifiedGraphPreparedPublish.Plan) -> Void)? = nil
    ) throws -> UnifiedGraphApplyResult {
        lock.lock()
        guard batchDepth > 0 else { lock.unlock(); return .unchanged }
        batchDepth -= 1
        guard batchDepth == 0 else { lock.unlock(); return .batched }
        // The running spec is read here, not when the dither changed: a build may have swapped in since.
        let ditherOnly = batchedSpec == nil && batchedDitherOnly && !currentBuildInFlightLocked && adjustedLocked(spec) != spec
        batchedDitherOnly = false
        guard let held = batchedSpec ?? (ditherOnly ? spec : nil) else { lock.unlock(); return .unchanged }
        batchedSpec = nil
        guard let graph else { lock.unlock(); return .unchanged }  // released while the batch was open: nothing renders
        preparedGeneration &+= 1  // supersedes a build in flight from before the batch
        let newSpec = adjustedLocked(held)
        if newSpec == spec { unheardBuild = nil; lock.unlock(); return .unchanged }
        // A build the batch overtook never played, so its law still counts (E38 S27 part 4).
        let law = fadeLawLocked(for: newSpec, requested: .linear)
        if newSpec.parameterFloatCount >= offCallerBuildFloatsValue {
            let plan = UnifiedGraphPreparedPublish.Plan(
                requested: held, adjusted: newSpec, requestedLaw: .linear, law: law, generation: preparedGeneration)
            unheardBuild = (newSpec, law)
            generationBuilding = preparedGeneration
            lock.unlock()
            buildOffCaller(plan) { outcome in completion?(outcome, plan) }
            return .building
        }
        defer { lock.unlock() }
        // The live head pose (posted while the batch was open) wins over the pose the spec was made with.
        let livePose = binauralPoseLocked(spec)
        setFadeLaw(law)
        willPublishLocked(graph)
        var status = newSpec.withDescription { n60_graph_publish(graph, $0) }
        if status == N60_STATUS_QUEUE_FULL {
            // Retired snapshots (a swap just before the batch) not yet collected: collect once and publish again.
            n60_graph_collect(graph)
            status = newSpec.withDescription { n60_graph_publish(graph, $0) }
        }
        guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        let result = didPublishLocked(newSpec)
        unheardBuild = nil
        if let livePose { carryBinauralPoseLocked(livePose, graph: graph) }
        retuneParallelRenderLocked()
        return result
    }

    /// `applyOffCaller`'s batch check: nil when no batch is open.
    private func holdInBatch(_ requested: UnifiedGraphSpec) throws -> UnifiedGraphApplyResult? {
        lock.lock(); defer { lock.unlock() }
        guard batchDepth > 0 else { return nil }
        return try holdInBatchLocked(requested)
    }

    /// Validates `requested` as the graph would carry it and holds it for the batch's publish. A refusal throws and keeps
    /// the spec held before it. Supersedes a build in flight, as an apply does. Under the lock.
    private func holdInBatchLocked(_ requested: UnifiedGraphSpec) throws -> UnifiedGraphApplyResult {
        guard graph != nil else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        // `n60_graph_validate` checks the spec on its own; one that cannot replace this graph is refused here, by the setter
        // that sent it, not at the batch's publish.
        guard requested.inputChannels == spec.inputChannels, requested.outputChannels == spec.outputChannels,
              requested.sampleRate == spec.sampleRate, requested.maxBlockFrames == spec.maxBlockFrames else {
            throw UnifiedGraphError.coreStatus(N60_STATUS_BAD_ARGUMENT.rawValue)
        }
        let adjusted = adjustedLocked(requested)
        let status = adjusted.withDescription { n60_graph_validate($0) }
        guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        batchedSpec = requested
        preparedGeneration &+= 1
        return .batched
    }

    // MARK: Parallel render workers (E20 S6)

    private var parallelPool: AudioWorkgroupWorkerPool?

    /// Starts the render worker pool for this graph on `workgroup` (the output device's IO workgroup; nil joins none).
    /// Control thread, while IO is stopped: call it before `AudioDeviceStart`. A second call first stops the running
    /// pool, which is how a reconfiguration, rate change or device change rejoins the new device's workgroup. Returns the
    /// number of worker threads created (0 when `e20.parallel-render` is off, the graph is not on the non-uniform FIR
    /// engine, or the machine has one core).
    @discardableResult
    func beginParallelRender(workgroup: WorkGroup?) -> Int {
        lock.lock(); defer { lock.unlock() }
        endParallelRenderLocked()
        guard let graph else { return 0 }
        let size = ParallelRenderPolicy.poolSize(scheme: spec.firScheme)
        let period = spec.sampleRate > 0 ? Double(spec.maxBlockFrames) / spec.sampleRate : 0.01
        guard size > 0, let pool = AudioWorkgroupWorkerPool(graph: graph, workers: size, workgroup: workgroup, periodSeconds: period) else {
            return 0
        }
        pool.start()
        parallelPool = pool
        retuneParallelRenderLocked()
        return size
    }

    /// Stops and joins the worker threads, which leave their workgroup. Idempotent. Call after `AudioDeviceStop` and
    /// before the graph is released (`release()` also does it).
    /// Returns the stopped pool's final counters (nil when none was running); tests check join and leave against them.
    @discardableResult
    func endParallelRender() -> AudioWorkgroupWorkerPool.Stats? {
        lock.lock(); defer { lock.unlock() }
        let pool = parallelPool
        endParallelRenderLocked()
        return pool?.stats
    }

    /// The running pool's counters (tests and diagnostics); nil when no pool is running.
    var parallelRenderStats: AudioWorkgroupWorkerPool.Stats? {
        lock.lock(); defer { lock.unlock() }
        return parallelPool?.stats
    }

    /// Workers the audio thread currently wakes (0 when no pool is running).
    var parallelRenderWorkerLimit: Int {
        lock.lock(); defer { lock.unlock() }
        return parallelActiveWorkers
    }

    private var parallelActiveWorkers = 0

    /// Wake calls the audio thread has made to the running pool (diagnostic; tests check the workers were used).
    var parallelRenderWakeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return parallelPool?.wakeCount ?? 0
    }

    /// Test seam: sets the live worker count directly, bypassing the load estimate, so a small graph can exercise the
    /// parallel path. The next `apply` retunes it from the policy again.
    func forceParallelWorkersForTesting(_ count: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let parallelPool else { return }
        parallelPool.setActiveWorkers(count)
        parallelActiveWorkers = min(count, parallelPool.workerCount)
    }

    private func endParallelRenderLocked() {
        parallelPool?.stop()
        parallelPool = nil
        parallelActiveWorkers = 0
    }

    /// After a spec change the load estimate may differ: move the live worker count. `n60_graph_set_workers` is atomic,
    /// the wake function and the threads stay as they are.
    private func retuneParallelRenderLocked() {
        guard let parallelPool else { return }
        let count = ParallelRenderPolicy.workerCount(spec: spec)
        parallelPool.setActiveWorkers(count)
        parallelActiveWorkers = min(count, parallelPool.workerCount)
    }

    private(set) var stampedFadeLaw = UnifiedGraphFadeLaw.equalPower

    /// Control thread, under the lock. Sets the fade law stamped into the next published snapshot.
    /// Nothing else sets rebuild options; `fadeMs` repeats the core default (20 ms) so keep them equal.
    /// G76 (E38 S19): every production publish crossfades (never 0, a fade-less swap starts the HPR restore stage cold).
    static let rebuildFadeMs: Float = 20

    private func setFadeLaw(_ law: UnifiedGraphFadeLaw) {
        guard let graph, law != stampedFadeLaw else { return }
        var options = n60_rebuild_options(
            structSize: UInt32(MemoryLayout<n60_rebuild_options>.size),
            fadeMs: Self.rebuildFadeMs,
            cpuBudgetPercent: 0,
            reserved: law.rawValue
        )
        if n60_graph_set_rebuild_options(graph, &options) == N60_STATUS_OK { stampedFadeLaw = law }
    }

    /// E38 S27 part 4 (G164): the last off-caller build that has not swapped in, and its law. It is in flight, or it was
    /// overtaken or failed; the edit that follows contains it, or repeats it. Cleared once a later spec reaches the render
    /// side. Under the lock.
    private var unheardBuild: (spec: UnifiedGraphSpec, law: UnifiedGraphFadeLaw)?

    private static func requestedLaw(_ linearFade: Bool, _ onlyAtEqualDelay: Bool) -> UnifiedGraphFadeLaw? {
        linearFade ? (onlyAtEqualDelay ? .linearAtEqualDelay : .linear) : nil
    }

    /// The law of a rebuild from the running spec to `new`. With a build still unheard, the rebuild covers that build's edit
    /// and this one: repeating it keeps its law, and otherwise the weaker of the two laws holds, unless `new` and the running
    /// spec match on their own. Under the lock.
    private func fadeLawLocked(for new: UnifiedGraphSpec, requested: UnifiedGraphFadeLaw?) -> UnifiedGraphFadeLaw {
        func law(from old: UnifiedGraphSpec) -> UnifiedGraphFadeLaw {
            requested ?? (new.carriesSameProgramme(as: old) ? .linearAtEqualDelay : .equalPower)
        }
        guard let unheardBuild else { return law(from: spec) }
        let combined = new == unheardBuild.spec ? unheardBuild.law : min(unheardBuild.law, law(from: unheardBuild.spec))
        if combined == .equalPower, new.carriesSameProgramme(as: spec) { return .linearAtEqualDelay }
        return combined
    }

    // MARK: Dynamics listen (E28 S7b)

    /// The one listener of this graph. Session state: never part of the spec, so it is never encoded.
    let listenSession = DynamicsListenSession()
    private var postedListen: [UInt64: Float] = [:]
    private var clearPending = false
    private var listenRepostFailed = false
    /// Test seam (G37): makes the next listen posts fail as a full mailbox would.
    var listenPostFaultForTesting = false

    /// True once when a rebuild could not post the listener again (the core may be silent while the page shows a listener).
    /// The engine reads it after a Dynamics edit and tells the listener (E28 S7d part 3, G37).
    func takeListenRepostFailure() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { listenRepostFailed = false }
        return listenRepostFailed
    }
    private static func listenKey(_ stageId: UInt32, _ paramIndex: UInt32) -> UInt64 { UInt64(stageId) << 32 | UInt64(paramIndex) }

    /// Makes `listener` the only listener (nil stops listening) and posts the stages' live listen parameters: the
    /// listened stage gets its mode, every other listen-capable stage gets 0. Control thread; no rebuild. A stage whose
    /// block has no listen slot (flag off, or the kernel path) is skipped, and the call throws when a listener was
    /// requested and no stage can play it.
    @discardableResult
    func setListener(_ listener: DynamicsListener?) throws -> UnifiedGraphApplyResult {
        lock.lock(); defer { lock.unlock() }
        guard graph != nil else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        if let listener, !canListenLocked(listener.stage) {
            throw UnifiedGraphError.unsupportedConfiguration("\(listener.stage.displayName) has no listen parameter")
        }
        let previous = listenSession.listener
        listenSession.request(listener)
        do { return try postListenLocked() } catch {
            listenSession.request(previous)  // the session must not claim a listener the core never got
            throw error
        }
    }

    /// Stops listening (profile switch, Stop, output change, Quit). Idempotent.
    /// Returns false when the post failed: the state is cleared and the core may still be listening, so the caller retries
    /// or reports it (E28 S7d, G37).
    @discardableResult
    func clearListener() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let changed = listenSession.clear()
        guard changed || clearPending else { return true }
        do { _ = try postListenLocked(); clearPending = false; return true } catch { clearPending = true; return false }
    }

    /// Solos the given multiband bands (0 low, 1 mid, 2 high; empty clears). Session state like the listener: never in
    /// the spec, re-posted on publish. Control thread; no rebuild. Throws when the stage has no solo slots.
    @discardableResult
    func setSoloBands(_ bands: Set<Int>) throws -> UnifiedGraphApplyResult {
        lock.lock(); defer { lock.unlock() }
        guard graph != nil else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        if !bands.isEmpty, !canSoloLocked() {
            throw UnifiedGraphError.unsupportedConfiguration("Multiband has no solo parameter")
        }
        let previous = listenSession.soloBands
        listenSession.setSolo(bands)
        do { return try postListenLocked() } catch {
            listenSession.setSolo(previous)
            throw error
        }
    }

    private func canSoloLocked() -> Bool {
        guard let index = spec.stages.firstIndex(where: { $0.stageId == UnifiedGraphConfiguration.multibandStageId }) else { return false }
        return spec.stages[index].params.count > 34
    }

    private func soloParamCountLocked() -> Int {
        spec.stages.first(where: { $0.stageId == UnifiedGraphConfiguration.multibandStageId })?.params.count ?? 0
    }

    private func soloBandCountLocked() -> Float {
        spec.stages.first(where: { $0.stageId == UnifiedGraphConfiguration.multibandStageId })?.params[44] ?? 3
    }

    private func canListenLocked(_ stage: DynamicsListenStage) -> Bool {
        guard let index = spec.stages.firstIndex(where: { $0.stageId == stage.stageId }) else { return false }
        return spec.stages[index].params.count > Int(stage.paramIndex)
    }

    private func postListenLocked(force: Bool = false) throws -> UnifiedGraphApplyResult {
        guard let graph else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        if listenPostFaultForTesting { throw UnifiedGraphError.coreStatus(N60_STATUS_QUEUE_FULL.rawValue) }
        var records: [n60_param_record] = []
        func consider(_ stageId: UInt32, _ paramIndex: UInt32, _ value: Float) {
            let key = Self.listenKey(stageId, paramIndex)
            if force ? value != 0 : postedListen[key, default: 0] != value {
                records.append(n60_param_record(stageId: stageId, paramIndex: paramIndex, value: value, reserved: 0))
            }
        }
        for stage in DynamicsListenStage.allCases where canListenLocked(stage) {
            consider(stage.stageId, stage.paramIndex, listenSession.parameterValue(for: stage))
        }
        if canSoloLocked() {
            let soloed = listenSession.soloBands
            // E33 S5b: a 73-value block has five bands (solo slots 32...34, then 67 and 68); only existing bands solo.
            let wide = soloParamCountLocked() == UnifiedGraphConfiguration.multibandBandsParamCount
            let live = wide ? Int(soloBandCountLocked()) : 3
            for band in 0..<(wide ? 5 : 3) {
                consider(UnifiedGraphConfiguration.multibandStageId, UInt32(band < 3 ? 32 + band : 67 + band - 3), soloed.contains(band) && band < live ? 1 : 0)
            }
        }
        guard !records.isEmpty else { return .unchanged }
        let status = records.withUnsafeBufferPointer { n60_graph_post_params(graph, $0.baseAddress, UInt32($0.count)) }
        guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        for record in records { postedListen[Self.listenKey(record.stageId, record.paramIndex)] = record.value }
        return .posted(count: records.count)
    }

    /// Posts a head pose to the BINAURAL stage (yaw, pitch and roll are its live parameters 0 to 2;
    /// the stage glides between the response cells). Control thread; no rebuild and no spec copy:
    /// three parameter records go straight to the mailbox. Throws when the stage was built with a
    /// single orientation (head tracking off at build time), because the yaw would be ignored.
    @discardableResult
    func setBinauralPose(yaw: Float, pitch: Float, roll: Float) throws -> UnifiedGraphApplyResult {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        guard let index = spec.stages.firstIndex(where: { $0.stageId == N60_LSTAGE_BINAURAL }),
              spec.stages[index].params.count >= 5 else {
            throw UnifiedGraphError.invalidConfiguration("no binaural stage")
        }
        guard spec.stages[index].params[4] > 1 else {
            throw UnifiedGraphError.unsupportedConfiguration("binaural stage has one orientation")
        }
        let values: [Float] = [
            Float(N60HeadPoseWrap180(Double(yaw))),
            min(180, max(-180, pitch)),
            min(180, max(-180, roll)),
        ]
        if values.enumerated().allSatisfy({ spec.stages[index].params[$0.offset] == $0.element }) {
            return .unchanged
        }
        let stageId = spec.stages[index].stageId
        let records = values.enumerated().map {
            n60_param_record(stageId: stageId, paramIndex: UInt32($0.offset), value: $0.element, reserved: 0)
        }
        let status = records.withUnsafeBufferPointer {
            n60_graph_post_params(graph, $0.baseAddress, UInt32($0.count))
        }
        guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        for (offset, value) in values.enumerated() { spec.stages[index].params[offset] = value }
        return .posted(count: records.count)
    }

    // MARK: Output dither (E17 S4, graph ABI v52)

    /// `spec` with its DITHER stages replaced by one per group (none when there are no groups).
    private func withDitherLocked(_ spec: UnifiedGraphSpec) -> UnifiedGraphSpec {
        var out = spec
        out.stages.removeAll { $0.kind == N60_STAGE_DITHER.rawValue }
        // Stage order must follow rank: the stages go directly before the final meter (after the final sanitise).
        var at = out.stages.firstIndex { $0.kind == N60_STAGE_FINAL_METER.rawValue } ?? out.stages.count
        for (index, group) in ditherGroups.enumerated() {
            out.stages.insert(UnifiedGraphStageSpec(
                kind: N60_STAGE_DITHER.rawValue, stageId: OutputDitherPolicy.stageIdBase + UInt32(index), laneA: 0,
                laneMask: group.laneMask, params: [Float(group.bits)]), at: at)
            at += 1
        }
        return out
    }

    /// Sets the dither stages and republishes the running graph: a faded rebuild, never a transport restart. A format change
    /// that leaves the groups as they were does nothing. Control plane.
    func setDither(_ groups: [OutputDitherGroup]) throws {
        lock.lock(); defer { lock.unlock() }
        guard groups != ditherGroups else { return }
        let previous = ditherGroups
        ditherGroups = groups
        if batchDepth > 0 {
            // E31 S7 part 2b: the batch's one publish carries the new dither (folded in by `adjustedLocked`), or the build in
            // flight does when the batch holds nothing (G40, `endPublishBatch`).
            let base = batchedSpec ?? (currentBuildInFlightLocked ? unheardBuild?.spec : nil) ?? spec
            let status = adjustedLocked(base).withDescription { n60_graph_validate($0) }
            guard status == N60_STATUS_OK else {
                ditherGroups = previous
                throw UnifiedGraphError.coreStatus(status.rawValue)
            }
            batchedDitherOnly = true
            return
        }
        do { _ = try applyLocked(spec) } catch {
            ditherGroups = previous
            throw error
        }
    }

    /// The dither groups now in the published spec (control plane, for the UI and tests).
    var currentDitherGroups: [OutputDitherGroup] { lock.lock(); defer { lock.unlock() }; return ditherGroups }

    // MARK: Input overs (E33 S10, graph ABI v44)

    private func inputOversIndexLocked(in spec: UnifiedGraphSpec) -> Int? {
        spec.stages.firstIndex(where: { $0.stageId == N60_LSTAGE_METER_IN && $0.kind == N60_STAGE_METER_IN.rawValue && $0.params.count == 2 })
    }

    /// Switches the detector on or off (live, no rebuild). Detect on only while the Levels page is visible. False when the
    /// graph has no detector (flag off).
    @discardableResult
    func setInputOverDetect(_ on: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let graph, let index = inputOversIndexLocked(in: spec) else { return false }
        inputOverDetect = on
        let value: Float = on ? 1 : 0
        if spec.stages[index].params[0] == value { return true }
        var record = n60_param_record(stageId: UInt32(N60_LSTAGE_METER_IN), paramIndex: 0, value: value, reserved: 0)
        guard n60_graph_post_params(graph, &record, 1) == N60_STATUS_OK else { return false }
        spec.stages[index].params[0] = value
        return true
    }

    /// Zeroes the counts: a new generation, which the core applies at the next block.
    func resetInputOvers() {
        lock.lock(); defer { lock.unlock() }
        guard let graph, let index = inputOversIndexLocked(in: spec) else { return }
        let next: Float = inputOverGeneration >= 16_777_216 ? 1 : inputOverGeneration + 1
        var record = n60_param_record(stageId: UInt32(N60_LSTAGE_METER_IN), paramIndex: 1, value: next, reserved: 0)
        guard n60_graph_post_params(graph, &record, 1) == N60_STATUS_OK else { return }
        inputOverGeneration = next
        spec.stages[index].params[1] = next
    }

    /// Monotonic input-over counts of the first `lanes` lanes (control thread, the host lock). nil without a detector.
    func inputOvers(lanes: Int) -> [UInt64]? {
        lock.lock(); defer { lock.unlock() }
        guard let graph, inputOversIndexLocked(in: spec) != nil else { return nil }
        var counts: [UInt64] = []
        for lane in 0..<max(0, lanes) {
            var count: UInt64 = 0
            guard n60_graph_read_input_overs(graph, UInt32(N60_LSTAGE_METER_IN), UInt32(lane), &count) == N60_STATUS_OK else { break }
            counts.append(count)
        }
        return counts
    }

    /// The spec the graph would carry for `requested`: the host's session state (dither, shed flags, the live input-over
    /// detector) folded in. Under the lock.
    private func adjustedLocked(_ requested: UnifiedGraphSpec) -> UnifiedGraphSpec {
        // E33 S10: the live detector state belongs to the host; a spec from the translator carries detect 0, generation 0.
        var newSpec = withRiderReleaseLocked(withShedFlagsLocked(withDitherLocked(requested)))
        if let index = inputOversIndexLocked(in: newSpec) {
            newSpec.stages[index].params = [inputOverDetect ? 1 : 0, inputOverGeneration]
        }
        return newSpec
    }

    /// `law`: the law already resolved for this spec (a plan's); nil resolves it here.
    private func applyLocked(
        _ requested: UnifiedGraphSpec, requestedLaw: UnifiedGraphFadeLaw? = nil, law: UnifiedGraphFadeLaw? = nil
    ) throws -> UnifiedGraphApplyResult {
        guard let graph else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        let newSpec = adjustedLocked(requested)
        if newSpec == spec { return .unchanged }
        if newSpec.hasSameTopology(as: spec), !(requestedLaw != nil && newSpec.changesPeqBandType(since: spec)) {
            let records = newSpec.changedParameters(since: spec)
            if records.isEmpty {
                spec = newSpec
                return .unchanged
            }
            let status = records.withUnsafeBufferPointer {
                n60_graph_post_params(graph, $0.baseAddress, UInt32($0.count))
            }
            if status == N60_STATUS_OK {
                spec = newSpec
                graphChanges &+= 1
                return .posted(count: records.count)
            }
            if status != N60_STATUS_UNSUPPORTED && status != N60_STATUS_QUEUE_FULL {
                throw UnifiedGraphError.coreStatus(status.rawValue)
            }
            // A parameter that needs a new topology (or a full mailbox): publish instead.
        }
        setFadeLaw(law ?? fadeLawLocked(for: newSpec, requested: requestedLaw))
        willPublishLocked(graph)
        let status = newSpec.withDescription { n60_graph_publish(graph, $0) }
        guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        return didPublishLocked(newSpec)
    }

    /// Just before a publish, under the lock: a read reaches only the newest published graph, so what the running one gathered is
    /// read off for every reader now. That is the always-on hard limits' events (E38 S48, G187; an armed room-treatment check
    /// still drops its own first reading, so nothing from before arming ends it) and the level meters. What the old graph plays
    /// from here to the end of the fade the core hands to the new one, where the next read finds it (E38 S49, G192). Also notes
    /// whether the Dynamic Gain Rider holds anything (G189).
    private func willPublishLocked(_ graph: OpaquePointer) {
        let meters: Set<UInt32> = [N60_STAGE_METER_IN.rawValue, N60_STAGE_METER_OUT.rawValue, N60_STAGE_FINAL_METER.rawValue]
        let lanes = max(spec.inputChannels, spec.outputChannels)
        for stage in spec.stages {
            if stage.kind == N60_STAGE_PROTECTION.rawValue, UnifiedGraphOutputProtection.isHardLimit(stageId: stage.stageId) {
                _ = sharedReading(graph, stageId: stage.stageId, lane: Self.firstLane(stage), for: nil)
            } else if meters.contains(stage.kind) {
                for lane in 0..<lanes {
                    _ = sharedMeter(graph, stageId: stage.stageId, lane: lane, for: nil)
                    _ = sharedOverRange(graph, stageId: stage.stageId, lane: lane, for: nil)
                }
            }
        }
        riderSpentAtPublish = riderSpentLocked(graph)
        if riderHoldsLocked(graph) { riderMayHoldUntil = ProcessInfo.processInfo.systemUptime + Self.longestRiderRelease }
    }

    // MARK: Letting the Dynamic Gain Rider go with nothing else on (E38 S48, G189)

    /// The slowest speed (30 s per 1/e) lets go of 24 dB down to 0.01 dB within this time (seconds).
    private static let longestRiderRelease: TimeInterval = 240

    private static func firstLane(_ stage: UnifiedGraphStageSpec) -> UInt32 {
        stage.laneMask != 0 ? UInt32(stage.laneMask.trailingZeroBitCount) : stage.laneA
    }

    /// A limiter stage of the user's that carries a rider (never the always-on hard limit, which has none).
    private static func hasRider(_ stage: UnifiedGraphStageSpec) -> Bool {
        stage.kind == N60_STAGE_PROTECTION.rawValue && stage.params.count >= 18
            && !UnifiedGraphOutputProtection.isHardLimit(stageId: stage.stageId)
    }

    /// The stage with limiter, true-peak detection, oversampling, soft clipper and rider off: it adds no delay, and passes the
    /// programme unchanged once the rider has let go.
    private static func riderOnly(_ stage: UnifiedGraphStageSpec) -> UnifiedGraphStageSpec {
        var out = stage
        for index in [0, 5, 7, 14] { out.params[index] = 0 }
        out.params[6] = 1
        return out
    }

    /// Any rider of the newest graph still takes more than 0.01 dB. A graph that has not rendered yet reads 0.
    private func riderHoldsLocked(_ graph: OpaquePointer) -> Bool {
        spec.stages.contains { stage in
            Self.hasRider(stage)
                && (sharedReading(graph, stageId: stage.stageId, lane: Self.firstLane(stage), for: nil)?.riderNowDb ?? 0) > 0.01
        }
    }

    /// With the Limiter, True Peak Guard, Soft Clipper and Dynamic Gain Rider all off a spec has no limiter stage. While the rider
    /// of the running graph still lets go, that stage stays in, doing only this, so the level comes back at the rider's speed and
    /// not within the crossfade. Later parameter edits keep it (they need no rebuild); a rebuild after it is surely done drops it.
    /// Not when other limiters took over its outputs, nor when the core refuses the result. Under the lock.
    private func withRiderReleaseLocked(_ requested: UnifiedGraphSpec) -> UnifiedGraphSpec {
        let kept = Set(requested.stages.map(\.stageId))
        guard let graph, spec.stages.contains(where: { Self.hasRider($0) && !kept.contains($0.stageId) }),
              requested.sampleRate == spec.sampleRate, requested.inputChannels == spec.inputChannels,
              requested.outputChannels == spec.outputChannels else { return requested }
        let had = Set(spec.stages.map(\.stageId))
        let takenOver = requested.stages.reduce(UInt64(0)) { Self.hasRider($1) && !had.contains($1.stageId) ? $0 | $1.laneMask : $0 }
        var out = requested
        var alreadyAlone = true
        for index in spec.stages.indices.reversed() {
            let stage = spec.stages[index]
            guard Self.hasRider(stage), !kept.contains(stage.stageId), stage.laneMask & takenOver == 0 else { continue }
            // Its place in the chain: ahead of the first stage that followed it and is still there.
            let present = Set(out.stages.map(\.stageId))
            let next = spec.stages[(index + 1)...].first { present.contains($0.stageId) }?.stageId
            out.stages.insert(Self.riderOnly(stage), at: out.stages.firstIndex { $0.stageId == next } ?? out.stages.count)
            alreadyAlone = alreadyAlone && Self.riderOnly(stage).params == stage.params
        }
        if alreadyAlone, out.hasSameTopology(as: spec) { return out }
        guard riderHoldsLocked(graph) || ProcessInfo.processInfo.systemUptime < riderMayHoldUntil,
              out.withDescription({ n60_graph_validate($0) }) == N60_STATUS_OK else { return requested }
        return out
    }

    /// E38 S49 (G194): a kept limiter stage whose rider has let go does nothing, so it is left out of what the app lists (the
    /// Signal Path page and the filter export). It stays in the graph until a later rebuild leaves it out: taking it out by
    /// itself would be a rebuild and a crossfade nobody asked for. Under the lock.
    private func withoutSpentRiderStageLocked(_ spec: UnifiedGraphSpec) -> UnifiedGraphSpec {
        guard let graph, riderSpentLocked(graph) else { return spec }
        var out = spec
        out.stages.removeAll(where: Self.isRiderOnly)
        return out
    }

    /// The running graph has a kept limiter stage (one with everything off exists only as that) and its rider has let go. A graph
    /// published in the last second may not have rendered yet and reads 0, so only what was already so before counts then.
    private func riderSpentLocked(_ graph: OpaquePointer) -> Bool {
        spec.stages.contains(where: Self.isRiderOnly)
            && (riderSpentAtPublish || ProcessInfo.processInfo.systemUptime > publishedAt + 1) && !riderHoldsLocked(graph)
    }

    private static func isRiderOnly(_ stage: UnifiedGraphStageSpec) -> Bool {
        hasRider(stage) && riderOnly(stage).params == stage.params
    }

    /// Bookkeeping after a snapshot of `newSpec` was queued. Under the lock.
    private func didPublishLocked(_ newSpec: UnifiedGraphSpec) -> UnifiedGraphApplyResult {
        spec = newSpec
        publishedAt = ProcessInfo.processInfo.systemUptime
        graphChanges &+= 1
        limiterObservation?.graphReplaced = true
        readingShares.graphPublished()
        // E28 S7b: a new snapshot starts with listen off; the session's listener is posted again.
        postedListen.removeAll()
        do { _ = try postListenLocked(force: true) } catch { listenRepostFailed = true }  // surfaced by `takeListenRepostFailure` (G37)
        // E27 S4 (G17): a new snapshot starts with empty tap rings, so the marked baselines no longer apply.
        analyserTapBaselines.removeAll()
        return .published
    }

    /// E19 S6: the MIMO stage's readback (`n60_graph_read_mimo`); the worst-ratio and peak fields reset on the read.
    func mimoReadback(stageId: UInt32) -> n60_mimo_readback? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        var out = n60_mimo_readback()
        out.structSize = UInt32(MemoryLayout<n60_mimo_readback>.size)
        guard n60_graph_read_mimo(graph, stageId, &out) == N60_STATUS_OK else { return nil }
        return out
    }

    /// Peak and RMS of a meter stage lane (for example `N60_LSTAGE_FINAL_METER`). The peak is the highest since `reader` last asked.
    func meter(stageId: UInt32, lane: UInt32, for reader: DynamicsReadingShares.Reader = .meters) -> (peak: Float, rms: Float)? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        return sharedMeter(graph, stageId: stageId, lane: lane, for: reader)
    }

    /// Over-range sample count of a meter stage lane since `reader` last asked.
    func overRangeSamples(stageId: UInt32, lane: UInt32, for reader: DynamicsReadingShares.Reader = .meters) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return 0 }
        return sharedOverRange(graph, stageId: stageId, lane: lane, for: reader)
    }

    /// E38 S48 (G186): the only ways a level meter is read. The core clears the peak and the count on a read, so they are kept for
    /// the other readers, as `sharedReading` does for the dynamics. nil `reader` only collects. Caller holds `lock`.
    private func sharedMeter(
        _ graph: OpaquePointer, stageId: UInt32, lane: UInt32, for reader: DynamicsReadingShares.Reader?
    ) -> (peak: Float, rms: Float)? {
        var peak: Float = 0
        var rms: Float = 0
        guard n60_graph_read_meter(graph, stageId, lane, &peak, &rms) == N60_STATUS_OK else { return nil }
        return (readingShares.take(peak: peak, stageId: stageId, lane: lane, for: reader), rms)
    }

    private func sharedOverRange(
        _ graph: OpaquePointer, stageId: UInt32, lane: UInt32, for reader: DynamicsReadingShares.Reader?
    ) -> UInt64 {
        var count: UInt64 = 0
        guard n60_graph_read_over_range(graph, stageId, lane, &count) == N60_STATUS_OK else { return 0 }
        return readingShares.take(overRange: count, stageId: stageId, lane: lane, for: reader)
    }

    /// Fills the program lane levels of a bridge meter snapshot from the graph's METER_OUT stage.
    /// `n60_graph_read_meter` is control-thread-only, so every graph meter read goes through this
    /// host's lock (shared with `apply` and `release`); the audio callback never takes it.
    func overlayProgramMeters(_ meter: inout N60LiveNChannelMeterSnapshot, for reader: DynamicsReadingShares.Reader = .meters) {
        guard meter.enabled else { return }
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return }
        // One locked pass, so a publish cannot interleave between lanes.
        for channel in 0..<meter.programChannelCount {
            if let level = sharedMeter(graph, stageId: N60_LSTAGE_METER_OUT, lane: channel, for: reader) {
                N60LiveNChannelMeterSetProgramLevels(&meter, channel, level.peak, level.rms)
            }
        }
    }

    /// E6 S8 remainder: fills the stereo meter readings and the latency of a render diagnostics
    /// record from the graph's own METER_IN, METER_OUT and FINAL_METER stages (lanes 0 and 1) and
    /// its reported latency, replacing the kernel's, which does not run while the graph renders.
    /// `latencyFrames` is passed in because the session removes the integer inter-channel taps
    /// (the kernel's figure excludes them). The output reading is left alone when `includeOutput`
    /// is false (the bridge's output VU already supplies it). S8c: also fills over-range counts,
    /// the compressor and limiter gain reduction, the limiter's input and output true peaks and the
    /// true-peak guard flag from the graph (ABI v8). Peaks, over-range counts and the max gain
    /// reduction are those since `reader` last asked. One locked pass; control plane.
    func overlayStereoReadbacks(
        _ diagnostics: inout N60StereoBridgeDiagnostics,
        latencyFrames: UInt32,
        includeOutput: Bool,
        for reader: DynamicsReadingShares.Reader = .meters
    ) {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return }
        func reading(_ stage: UInt32) -> N60StereoMeterReading {
            let over = (UInt32(0)..<2).map { sharedOverRange(graph, stageId: stage, lane: $0, for: reader) }
            let level = (UInt32(0)..<2).map { sharedMeter(graph, stageId: stage, lane: $0, for: reader) ?? (peak: 0, rms: 0) }
            return N60StereoMeterReading(
                peakLeft: level[0].peak, peakRight: level[1].peak, rmsLeft: level[0].rms, rmsRight: level[1].rms, overRangeSamples: over[0] &+ over[1],
                overRangeLeft: over[0], overRangeRight: over[1], overRangePaired: true
            )
        }
        diagnostics.inputMeter = reading(N60_LSTAGE_METER_IN)
        diagnostics.postEQMeter = reading(N60_LSTAGE_METER_OUT)
        if includeOutput { diagnostics.outputMeter = reading(N60_LSTAGE_FINAL_METER) }
        diagnostics.latencyFrames = latencyFrames
        fillDynamics(&diagnostics, graph, limiter: programLimiterReading(graph, for: reader), for: reader)
    }

    /// E38 S47 (G181): the live values of the Dynamics page for a session without a stereo record (multichannel, crossovers,
    /// headphones), in the same record with every other field left 0. nil when no graph renders. The Limiter of a
    /// virtual-speaker session is the user's stage; the layout's safety limiter behind it is not reported here. One locked pass.
    func sessionDynamicsReadbacks(for reader: DynamicsReadingShares.Reader) -> N60StereoBridgeDiagnostics? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        var diagnostics = N60StereoBridgeDiagnostics()
        let limiter = spec.stages.contains { $0.kind == N60_STAGE_BINAURAL.rawValue }
            ? pairLimiterReading(graph, stageId: UnifiedGraphProgramDSP.userProtectionStageId, for: reader)
            : programLimiterReading(graph, for: reader)
        fillDynamics(&diagnostics, graph, limiter: limiter, for: reader)
        return diagnostics
    }

    /// The hum detector's last window (E38 S49, G191), or nil when no graph runs or it has no cleanup stage. Control plane.
    func mainsHumReading() -> n60_mains_readback? {
        lock.lock(); defer { lock.unlock() }
        return graph.flatMap(mainsHumReadingLocked)
    }

    private func mainsHumReadingLocked(_ graph: OpaquePointer) -> n60_mains_readback? {
        var best: n60_mains_readback?
        for stage in spec.stages where stage.kind == N60_STAGE_CLEANUP.rawValue {
            var mains = n60_mains_readback()
            mains.structSize = UInt32(MemoryLayout<n60_mains_readback>.size)
            if n60_graph_read_mains(graph, stage.stageId, &mains) == N60_STATUS_OK, mains.confidence >= best?.confidence ?? 0 {
                best = mains
            }
        }
        return best
    }

    /// The hum detector, dynamics, loudness and limiter values of the live graph. Caller holds `lock`.
    private func fillDynamics(
        _ diagnostics: inout N60StereoBridgeDiagnostics, _ graph: OpaquePointer, limiter: n60_dynamics_readback?,
        for reader: DynamicsReadingShares.Reader
    ) {
        // E6 S12a: the hum detector's readback (the kernel reports it in its own diagnostics).
        // A multichannel or virtual-speaker graph has one per speaker pair (E38 S47): the most certain of them counts.
        if let mains = mainsHumReadingLocked(graph) {
            diagnostics.mainsDetectedFrequencyHz = mains.frequencyHz
            diagnostics.mainsDetectionConfidence = mains.confidence
        }
        fillDenoiserAndGate(&diagnostics, graph)
        if let comp = groupReading(graph, stageId: UnifiedGraphConfiguration.compressorStageId, for: reader) {
            diagnostics.compressorGainReductionDB = comp.grMaxDb
        }
        // E28 S5 (G4): the expander's attenuation (positive dB; read-and-reset maximum, like the compressor).
        if let exp = groupReading(graph, stageId: UnifiedGraphConfiguration.expanderStageId, for: reader) {
            diagnostics.expanderAttenuationDB = exp.grMaxDb
        }
        // E6 S12b: the de-esser's gain reduction (positive dB, as the kernel reports it).
        if let ess = groupReading(graph, stageId: UnifiedGraphConfiguration.deessStageId, for: reader) {
            diagnostics.deEsserGainReductionDB = ess.grMaxDb
        }
        // E6 S12c: the loudness and dialogue telemetry (the kernel reports it in its own diagnostics).
        var loud = n60_loudness_readback()
        loud.structSize = UInt32(MemoryLayout<n60_loudness_readback>.size)
        if n60_graph_read_loudness(graph, UnifiedGraphConfiguration.loudnessStageId, &loud) == N60_STATUS_OK {
            diagnostics.loudnessShortTermLUFS = loud.shortTermLufs
            diagnostics.loudnessMatchGainDB = loud.matchGainDb
            diagnostics.loudnessContourScale = loud.contourScale
            diagnostics.dialogueProgramLevelDBFS = loud.dialogueProgramDbfs
            diagnostics.dialogueBandLevelDBFS = loud.dialogueBandDbfs
            diagnostics.dialogueGapDB = loud.dialogueGapDb
            diagnostics.dialogueVoiceConfidence = loud.dialogueVoiceConfidence
            diagnostics.dialogueBoostDB = loud.dialogueBoostDb
        }
        // E6 S12d: per-band multiband gain reduction. E28 S7b (G24): the read-and-reset maximum since the last read, like the
        // compressor and expander, so bars and the curve dot see short reductions between polls.
        var band = n60_multiband_readback()
        band.structSize = UInt32(MemoryLayout<n60_multiband_readback>.size)
        if n60_graph_read_multiband(graph, UnifiedGraphConfiguration.multibandStageId, &band) == N60_STATUS_OK {
            band = readingShares.take(band, stageId: UnifiedGraphConfiguration.multibandStageId, for: reader)
            diagnostics.multibandLowGainReductionDB = band.grMaxDb.0
            diagnostics.multibandMidGainReductionDB = band.grMaxDb.1
            diagnostics.multibandHighGainReductionDB = band.grMaxDb.2
            diagnostics.multibandBand4GainReductionDB = band.grMaxDb.3
            diagnostics.multibandBand5GainReductionDB = band.grMaxDb.4
            diagnostics.multibandBandCount = band.bandCount
        }
        if let prot = limiter {
            diagnostics.limiterGainReductionDB = prot.grMaxDb
            diagnostics.inputTruePeakLinear = prot.inTruePeak
            diagnostics.outputTruePeakLinear = prot.outTruePeak
            diagnostics.truePeakGuardActive = prot.guardActive != 0
            diagnostics.limiterEffectiveReleaseMs = prot.effectiveReleaseMs
            diagnostics.gainRiderAttenuationDB = prot.riderNowDb
            diagnostics.sustainedLimiterGainReductionDB = prot.sustainedNowDb
        }
    }

    /// E38 S48 (G185): the Spectral Denoiser and the Pause Gate as they run in the graph, in every kind of session. Of several (one
    /// per speaker pair) the one that takes most counts. With neither in the graph: nothing reduced, the gate open. These are
    /// present values, so no reader takes anything from another. Caller holds `lock`.
    private func fillDenoiserAndGate(_ diagnostics: inout N60StereoBridgeDiagnostics, _ graph: OpaquePointer) {
        var denoiser: n60_denoiser_readback?
        var gate: n60_gate_readback?
        for stage in spec.stages {
            if stage.kind == N60_STAGE_DENOISER.rawValue {
                var out = n60_denoiser_readback()
                out.structSize = UInt32(MemoryLayout<n60_denoiser_readback>.size)
                guard n60_graph_read_denoiser(graph, stage.stageId, &out) == N60_STATUS_OK else { continue }
                if denoiser.map({ out.meanSuppressionDb > $0.meanSuppressionDb }) ?? true { denoiser = out }
            } else if stage.kind == N60_STAGE_PAUSE_GATE.rawValue {
                var out = n60_gate_readback()
                out.structSize = UInt32(MemoryLayout<n60_gate_readback>.size)
                guard n60_graph_read_gate(graph, stage.stageId, &out) == N60_STATUS_OK else { continue }
                if gate.map({ out.gain < $0.gain }) ?? true { gate = out }
            }
        }
        diagnostics.denoiserFFTSize = denoiser?.fftSize ?? 0
        diagnostics.denoiserHopSize = denoiser?.hopSize ?? 0
        diagnostics.denoiserLatencyFrames = denoiser?.latencyFrames ?? 0
        diagnostics.denoiserProfileReady = denoiser.map { $0.profileReady != 0 } ?? false
        diagnostics.denoiserCapturedProfile = denoiser.map { $0.capturedProfile != 0 } ?? false
        diagnostics.denoiserCaptureActive = denoiser.map { $0.captureActive != 0 } ?? false
        diagnostics.denoiserCaptureProgress = denoiser?.captureProgress ?? 0
        diagnostics.denoiserEstimatedNoiseDBFS = denoiser?.estimatedNoiseDbfs ?? -120
        diagnostics.denoiserMeanSuppressionDB = denoiser?.meanSuppressionDb ?? 0
        diagnostics.denoiserMaxSuppressionDB = denoiser?.maxSuppressionDb ?? 0
        diagnostics.denoiserSpectralFramesProcessed = UInt64(denoiser?.framesProcessed ?? 0)
        diagnostics.pauseGateGain = gate?.gain ?? 1
        diagnostics.pauseGateOpen = gate.map { $0.open != 0 } ?? true
    }

    /// A linked stage's reading, taken from its first lane (they all publish the same value), shared between the readers.
    /// nil when the live graph has no such stage. Caller holds `lock`.
    private func groupReading(
        _ graph: OpaquePointer, stageId: UInt32, for reader: DynamicsReadingShares.Reader?
    ) -> n60_dynamics_readback? {
        guard let stage = spec.stages.first(where: { $0.stageId == stageId }) else { return nil }
        return sharedReading(graph, stageId: stageId, lane: Self.firstLane(stage), for: reader)
    }

    /// One lane's reading, straight from the core; nil when the stage is not in the live graph. Caller holds `lock`.
    private func dynamicsReading(_ graph: OpaquePointer, stageId: UInt32, lane: UInt32 = 0) -> n60_dynamics_readback? {
        var out = n60_dynamics_readback()
        out.structSize = UInt32(MemoryLayout<n60_dynamics_readback>.size)
        guard n60_graph_read_dynamics(graph, stageId, lane, &out) == N60_STATUS_OK else { return nil }
        return out
    }

    /// E38 S46: the only way a program limiter is read, and since S47 (G182) the hard limits and the program's other dynamics.
    /// The core's maxima are reset by a read, so what this read takes is kept for every other reader, and a program limiter's
    /// added to a running observation; `reader` gets it together with what the others took before.
    /// nil `reader` only collects. Caller holds `lock`.
    private func sharedReading(
        _ graph: OpaquePointer, stageId: UInt32, lane: UInt32, for reader: DynamicsReadingShares.Reader?
    ) -> n60_dynamics_readback? {
        guard let fresh = dynamicsReading(graph, stageId: stageId, lane: lane) else { return nil }
        if LimiterPeakObservation.isProgramLimiter(stageId: stageId, lane: lane) { limiterObservation?.add(fresh, lane: lane) }
        return readingShares.take(fresh, stageId: stageId, lane: lane, for: reader)
    }

    /// The program limiter as one reading: the linked group's stage over left and right, or, with Independent per output on
    /// (G175) or with crossovers (E38 S47: every output's limiter, a way's own included), every output's own. Reductions and peaks are the highest of them, so a quiet output never hides a busy one; the
    /// guard counts only when it is on at all of them. nil when no output has a limiter stage. Caller holds `lock`.
    private func programLimiterReading(_ graph: OpaquePointer, for reader: DynamicsReadingShares.Reader?) -> n60_dynamics_readback? {
        var readings = (UInt32(0)..<2).compactMap { sharedReading(graph, stageId: N60_LSTAGE_PROTECTION, lane: $0, for: reader) }
        if readings.isEmpty {
            readings = UnifiedGraphOutputProtection.userLanes(in: spec).compactMap {
                sharedReading(graph, stageId: UnifiedGraphOutputProtection.userLaneStageBase + $0, lane: $0, for: reader)
            }
        }
        if readings.isEmpty {
            readings = routedLimiterLanes.compactMap {
                sharedReading(graph, stageId: UnifiedGraphConfiguration.outputProtectionStageBase + $0, lane: $0, for: reader)
            }
        }
        return Self.highest(readings)
    }

    /// Both ears' readings of one linked limiter as one. Caller holds `lock`.
    private func pairLimiterReading(
        _ graph: OpaquePointer, stageId: UInt32, for reader: DynamicsReadingShares.Reader?
    ) -> n60_dynamics_readback? {
        Self.highest((UInt32(0)..<2).compactMap { sharedReading(graph, stageId: stageId, lane: $0, for: reader) })
    }

    private static func highest(_ readings: [n60_dynamics_readback]) -> n60_dynamics_readback? {
        guard var out = readings.first else { return nil }
        for other in readings.dropFirst() { out.formHighest(with: other) }
        return out
    }

    /// E38 S44 (G169): starts an observation. What the core gathered before now is read off first, so it does not count.
    /// Up to one look-ahead (a few milliseconds) of earlier programme still counts. Control plane; the realtime thread is not involved.
    func beginLimiterObservation() {
        lock.lock(); defer { lock.unlock() }
        limiterObservation = nil
        if let graph { _ = programLimiterReading(graph, for: nil) }
        limiterObservation = LimiterPeakObservation()
    }

    /// The running observation with everything up to now; nil when none runs.
    func updatedLimiterObservation() -> LimiterPeakObservation? {
        lock.lock(); defer { lock.unlock() }
        guard let graph, limiterObservation != nil else { return nil }
        _ = programLimiterReading(graph, for: nil)
        return limiterObservation
    }

    /// The published graph runs a program limiter with true-peak detection on, whatever its readings say: a graph that has
    /// not rendered yet reads as if it were off (G176).
    var limiterGuardIsPublished: Bool {
        lock.lock(); defer { lock.unlock() }
        let ids = [N60_LSTAGE_PROTECTION, UnifiedGraphOutputProtection.userLaneStageBase, UnifiedGraphOutputProtection.userLaneStageBase + 1]
        let limiters = spec.stages.filter { $0.kind == N60_STAGE_PROTECTION.rawValue && ids.contains($0.stageId) }
        return !limiters.isEmpty && limiters.allSatisfy { $0.params.count > 6 && $0.params[0] >= 0.5 && ($0.params[5] >= 0.5 || $0.params[6] > 1) }
    }

    func endLimiterObservation() {
        lock.lock(); defer { lock.unlock() }
        limiterObservation = nil
    }

    /// E14 S3: the UPMIX stage's readback (state, strength in use, latency); nil when the live graph has no such stage.
    /// Control plane.
    func upmixReading() -> UnifiedGraphUpmixReading? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        var out = n60_upmix_readback()
        out.structSize = UInt32(MemoryLayout<n60_upmix_readback>.size)
        guard n60_graph_read_upmix(graph, UnifiedGraphUpmix.stageId, &out) == N60_STATUS_OK,
              let state = UnifiedGraphUpmixReading.State(rawValue: out.state) else { return nil }
        return UnifiedGraphUpmixReading(
            state: state, strength: out.strength, passMix: out.passMix, latencyFrames: out.latencyFrames,
            laneCount: out.laneCount, passEngagements: out.passEngagements)
    }

    /// E38 S14: the Transients & Contrast stage's readback (`n60_graph_read_restore`); nil when no graph renders or the graph has no such stage.
    /// Control plane; it reads the stage's relaxed atomics and resets the per-read maxima.
    func restoreReading() -> UnifiedGraphRestoreReading? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        var out = n60_restore_readback()
        out.structSize = UInt32(MemoryLayout<n60_restore_readback>.size)
        guard n60_graph_read_restore(graph, UnifiedGraphConfiguration.restoreStageId, &out) == N60_STATUS_OK else { return nil }
        return UnifiedGraphRestoreReading(
            liftNowDB: [out.liftNowDb.0, out.liftNowDb.1, out.liftNowDb.2],
            liftMaxDB: [out.liftMaxDb.0, out.liftMaxDb.1, out.liftMaxDb.2],
            ceilingNowDB: out.ceilingNowDb, averageLiftDB: out.averageLiftDb, latencyFrames: out.latencyFrames,
            engineKind: out.engineKind, contrastGainDB: out.contrastGainDb,
            shareDB: [out.shareHarmonicDb, out.sharePercussiveDb, out.shareResidualDb])
    }

    /// E20 S10 part 6 (G12): the render load over the last completed one-second window
    /// (`n60_graph_read_load`); nil when no graph renders. Control plane. E23 S7b: with the late-block counts.
    func renderLoad() -> UnifiedGraphRenderLoad? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        var out = n60_graph_load()
        out.structSize = UInt32(MemoryLayout<n60_graph_load>.size)
        guard n60_graph_read_load(graph, &out) == N60_STATUS_OK else { return nil }
        return UnifiedGraphRenderLoad(
            windowBlocks: out.windowBlocks, meanLoad: out.meanLoad, peakLoad: out.peakLoad,
            lateBlocks: out.lateBlocks, lateBlocksInRebuild: out.lateBlocksInRebuild, deadlineFraction: out.deadlineFraction)
    }

    // MARK: Overload shed (E23 S7b, graph ABI v54)

    /// Stage kinds the overload step-down has shed on this host (`OverloadStepDownPolicy`). Host-owned like the dither
    /// groups, so every spec applied later (stereo, N-channel, routed, binaural) builds those stages shed and a user edit or
    /// preset switch never brings one back. Only sheddable kinds (`n60_graph_stage_sheddable`) are kept.
    private var shedKinds: Set<UInt32> = []

    /// `spec` with `N60_STAGE_FLAG_SHED` set on exactly the stages whose kind is in `shedKinds`.
    private func withShedFlagsLocked(_ spec: UnifiedGraphSpec) -> UnifiedGraphSpec {
        var out = spec
        let bit = UInt32(N60_STAGE_FLAG_SHED)
        for index in out.stages.indices {
            if shedKinds.contains(out.stages[index].kind) { out.stages[index].flags |= bit } else { out.stages[index].flags &= ~bit }
        }
        return out
    }

    /// The kinds now shed (control plane, for the step-down and tests).
    var currentShedKinds: Set<UInt32> { lock.lock(); defer { lock.unlock() }; return shedKinds }

    /// Sheds (or restores) stages by kind without a rebuild: one `N60_PARAM_SHED` record per stage whose state changes, then
    /// the recorded spec carries the build flag so later publishes keep the stage shed (S7a: the record goes first, the flag
    /// follows). Kinds the core does not allow to shed are ignored. Throws when the mailbox refuses the records; nothing is
    /// changed then and the caller tries again at its next poll. Control plane.
    func setShedKinds(_ kinds: Set<UInt32>) throws {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        let wanted = kinds.filter { n60_graph_stage_sheddable($0) != 0 }
        guard wanted != shedKinds else { return }
        var records: [n60_param_record] = []
        for stage in spec.stages where n60_graph_stage_sheddable(stage.kind) != 0 {
            let shed = wanted.contains(stage.kind)
            guard shed != shedKinds.contains(stage.kind) else { continue }
            records.append(n60_param_record(stageId: stage.stageId, paramIndex: N60_PARAM_SHED, value: shed ? 1 : 0, reserved: 0))
        }
        if !records.isEmpty {
            let status = records.withUnsafeBufferPointer { n60_graph_post_params(graph, $0.baseAddress, UInt32($0.count)) }
            guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        }
        shedKinds = wanted
        spec = withShedFlagsLocked(spec)
    }

    /// Compares each sheddable stage's read-back state with the shed set and reposts the switch for stages that disagree now
    /// and disagreed in `previous` (a record the core dropped with a refused or cancelled snapshot). Returns the stage IDs
    /// that disagree now. Fading states agree with their target. Control plane.
    func repairShed(confirming previous: Set<UInt32>) -> Set<UInt32> {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return [] }
        var mismatched: Set<UInt32> = []
        var records: [n60_param_record] = []
        for stage in spec.stages where n60_graph_stage_sheddable(stage.kind) != 0 {
            var state: UInt32 = 0
            guard n60_graph_read_shed(graph, stage.stageId, &state) == N60_STATUS_OK else { continue }
            let shed = shedKinds.contains(stage.kind)
            let headingShed = state == N60_SHED_SHEDDING || state == N60_SHED_SHED
            guard shed != headingShed else { continue }
            mismatched.insert(stage.stageId)
            if previous.contains(stage.stageId) {
                records.append(n60_param_record(stageId: stage.stageId, paramIndex: N60_PARAM_SHED, value: shed ? 1 : 0, reserved: 0))
            }
        }
        if !records.isEmpty {
            _ = records.withUnsafeBufferPointer { n60_graph_post_params(graph, $0.baseAddress, UInt32($0.count)) }
        }
        return mismatched
    }

    /// Test seam: posts one shed switch behind the shed set's back, as if a record had been lost (the case `repairShed`
    /// mends).
    func postShedSwitchForTesting(stageId: UInt32, shed: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return }
        var record = n60_param_record(stageId: stageId, paramIndex: N60_PARAM_SHED, value: shed ? 1 : 0, reserved: 0)
        _ = n60_graph_post_params(graph, &record, 1)
    }

    /// The shed state of a stage (`N60_SHED_*`); nil for an unknown or non-sheddable stage. Control plane.
    func shedState(stageId: UInt32) -> UInt32? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        var state: UInt32 = 0
        guard n60_graph_read_shed(graph, stageId, &state) == N60_STATUS_OK else { return nil }
        return state
    }

    /// Stage kinds in the recorded spec (control plane): what a step-down step can act on, and whether a generator or probe
    /// feed is running.
    var stageKinds: Set<UInt32> { lock.lock(); defer { lock.unlock() }; return Set(spec.stages.map(\.kind)) }

    /// Stages of the recorded spec whose kind is in `kinds`, in graph order (control plane, for the notice and tests).
    func stages(ofKinds kinds: Set<UInt32>) -> [UnifiedGraphStageSpec] {
        lock.lock(); defer { lock.unlock() }
        return spec.stages.filter { kinds.contains($0.kind) }
    }

    /// E38 S33: the compressor's lift in dB (0 or more, make-up not included) at the end of the last rendered block while it runs in
    /// upward mode; 0 in downward mode or with no compressor. The core resets the maxima beside it on this read too, so they are kept
    /// for the hub's gain-reduction readings (G5, E38 S47). Control plane.
    func compressorBoostNowDB() -> Float {
        lock.lock(); defer { lock.unlock() }
        guard let graph, let reading = groupReading(graph, stageId: UnifiedGraphConfiguration.compressorStageId, for: nil) else { return 0 }
        return reading.boostNowDb.isFinite ? max(0, reading.boostNowDb) : 0
    }

    /// Gain reduction, true-peak and guard readings of the graph's compressor and protection
    /// stages for the diagnostics record; nil when no stage is present. Control plane.
    func dynamicsReadings(for reader: DynamicsReadingShares.Reader = .record) -> UnifiedGraphDynamicsReading? {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return nil }
        let comp = groupReading(graph, stageId: UnifiedGraphConfiguration.compressorStageId, for: reader)
        let prot = programLimiterReading(graph, for: reader)
        guard comp != nil || prot != nil else { return nil }
        return UnifiedGraphDynamicsReading(
            compressorGainReductionDB: comp?.grMaxDb ?? 0,
            limiterGainReductionDB: prot?.grMaxDb ?? 0,
            inputTruePeakLinear: prot?.inTruePeak ?? 0,
            outputTruePeakLinear: prot?.outTruePeak ?? 0,
            truePeakGuardActive: (prot?.guardActive ?? 0) != 0
        )
    }

    /// E9 S5: the protection readings of each output lane `0..<lanes` (user stage of a sub lane or an independent program lane,
    /// the always-on hard limit). A lane without a stage reads nil for it. Empty when the graph has no hard limits (the flag
    /// is off). Every reader gets its own share, so none misses an event another one read first (E38 S47, G182). Control plane.
    func outputProtectionReadings(lanes: Int, for reader: DynamicsReadingShares.Reader = .outputs) -> [UnifiedGraphOutputProtectionReading] {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return [] }
        var out: [UnifiedGraphOutputProtectionReading] = []
        for lane in 0..<lanes {
            guard let hard = sharedReading(
                graph, stageId: UnifiedGraphOutputProtection.hardLimitStageBase + UInt32(lane), lane: UInt32(lane), for: reader) else {
                continue
            }
            let user = sharedReading(
                graph, stageId: UnifiedGraphOutputProtection.userLaneStageBase + UInt32(lane), lane: UInt32(lane), for: reader)
            out.append(UnifiedGraphOutputProtectionReading(
                lane: lane, userGainReductionDB: user?.grMaxDb, userTruePeakLinear: user?.outTruePeak,
                hardLimitGainReductionDB: hard.grMaxDb, outputTruePeakLinear: hard.outTruePeak))
        }
        return out
    }

    /// The graph output lanes with a limiter of their own behind the crossovers. Caller holds `lock`.
    private var routedLimiterLanes: [UInt32] {
        let base = UnifiedGraphConfiguration.outputProtectionStageBase
        return spec.stages.filter {
            $0.kind == N60_STAGE_PROTECTION.rawValue && $0.stageId >= base && $0.stageId < UnifiedGraphConfiguration.driverFIRStageBase
        }.map { $0.stageId - base }
    }

    /// E8 S13: the gain reduction (dB, read and reset in the core) of each routed way's limiter, by graph output lane. Empty
    /// when the graph is not routed or no way has a limiter. Control plane.
    func routedWayGainReductions() -> [Int: Float] {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return [:] }
        var out: [Int: Float] = [:]
        for lane in routedLimiterLanes {
            let stage = UnifiedGraphConfiguration.outputProtectionStageBase + lane
            if let reading = sharedReading(graph, stageId: stage, lane: lane, for: .outputs) { out[Int(lane)] = reading.grMaxDb }
        }
        return out
    }

    /// E8 S16 (G16): the gain reduction (dB, read and reset in the core) of each routed way's long-term power limit, by graph
    /// output lane. Empty when the graph is not routed or no way has a power limit. Control plane.
    func routedWayPowerLimitReductions() -> [Int: Float] {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return [:] }
        var out: [Int: Float] = [:]
        let base = UnifiedGraphConfiguration.thermalLimitStageBase
        for stage in spec.stages where stage.kind == N60_STAGE_THERMAL_LIMIT.rawValue {
            let lane = Int(stage.stageId - base)
            if let reading = dynamicsReading(graph, stageId: stage.stageId, lane: UInt32(lane)) { out[lane] = reading.grMaxDb }
        }
        return out
    }

    var latencyFrames: UInt32 {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return 0 }
        return n60_graph_latency_frames(graph)
    }

    var rebuildState: UInt32 {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return 0 }
        var status = n60_rebuild_status()
        status.structSize = UInt32(MemoryLayout<n60_rebuild_status>.size)
        guard n60_graph_get_rebuild_status(graph, &status) == N60_STATUS_OK else { return 0 }
        return status.state
    }

    /// Frees snapshots the realtime side has retired. Control thread.
    @discardableResult
    func collect() -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { return 0 }
        return n60_graph_collect(graph)
    }

    /// Renders planar float blocks through the graph on the calling thread. For tests and
    /// offline use only; a graph attached to a live bridge must be processed by that bridge's
    /// callback alone.
    func processOffline(input: [[Float]], frames: Int) throws -> [[Float]] {
        lock.lock(); defer { lock.unlock() }
        guard let graph else { throw UnifiedGraphError.invalidConfiguration("graph released") }
        let inCount = Int(spec.inputChannels)
        let outCount = Int(spec.outputChannels)
        guard input.count == inCount, input.allSatisfy({ $0.count >= frames }), frames > 0 else {
            throw UnifiedGraphError.invalidConfiguration("input shape")
        }
        var inPointers: [UnsafePointer<Float>?] = []
        var outPointers: [UnsafeMutablePointer<Float>?] = []
        var inStorage: [UnsafeMutablePointer<Float>] = []
        var outStorage: [UnsafeMutablePointer<Float>] = []
        defer {
            inStorage.forEach { $0.deallocate() }
            outStorage.forEach { $0.deallocate() }
        }
        for channel in input {
            let buffer = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            buffer.initialize(from: channel, count: frames)
            inStorage.append(buffer)
            inPointers.append(UnsafePointer(buffer))
        }
        for _ in 0..<outCount {
            let buffer = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            buffer.initialize(repeating: 0, count: frames)
            outStorage.append(buffer)
            outPointers.append(buffer)
        }
        let status = inPointers.withUnsafeBufferPointer { ip in
            outPointers.withUnsafeBufferPointer { op in
                n60_graph_process(graph, ip.baseAddress, op.baseAddress, UInt32(frames))
            }
        }
        guard status == N60_STATUS_OK else { throw UnifiedGraphError.coreStatus(status.rawValue) }
        return outStorage.map { Array(UnsafeBufferPointer(start: $0, count: frames)) }
    }
}

/// E6 S8c: graph gain-reduction, true-peak and guard readbacks (values since the last read).
/// E9 S5: one output lane's protection readings (gain reduction in dB as the core reports it, true peak linear).
struct UnifiedGraphOutputProtectionReading: Equatable, Sendable {
    var lane: Int
    var userGainReductionDB: Float?
    var userTruePeakLinear: Float?
    var hardLimitGainReductionDB: Float
    var outputTruePeakLinear: Float
}

/// Render time over block period for the last completed one-second window: 1.0 means the callback used its whole period.
/// `windowBlocks` is 0 until the first window completes (loads read 0 then).
struct UnifiedGraphRenderLoad: Equatable, Sendable {
    let windowBlocks: UInt32
    let meanLoad: Float
    let peakLoad: Float
    /// E23 S7b (graph ABI v54): blocks whose render time passed `deadlineFraction` of the block period, monotonic since the
    /// graph was built; blocks that ran while a rebuild warmed or faded count in `lateBlocksInRebuild` instead.
    var lateBlocks: UInt64 = 0
    var lateBlocksInRebuild: UInt64 = 0
    var deadlineFraction: Float = N60_GRAPH_DEADLINE_FRACTION_DEFAULT

    var displayText: String {
        guard windowBlocks > 0 else { return "measuring" }
        return String(format: "mean %.1f%% / peak %.1f%% of the block period", Double(meanLoad) * 100.0, Double(peakLoad) * 100.0)
    }
}

struct UnifiedGraphDynamicsReading: Equatable, Sendable {
    let compressorGainReductionDB: Float
    let limiterGainReductionDB: Float
    let inputTruePeakLinear: Float
    let outputTruePeakLinear: Float
    let truePeakGuardActive: Bool
}

extension UnifiedGraphSpec {
    /// E23 S6b: every stage's parameter floats added up, the rough cost of a build (FIR taps and responses dominate it).
    var parameterFloatCount: Int { stages.reduce(0) { $0 + $1.params.count } }
}
