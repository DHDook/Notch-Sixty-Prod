import Foundation

/// What the step-down is bound to. A change of output device, sample rate or layout clears the step-down (design note 2);
/// a new graph host with the same context (rebuild, Stop/Start, sleep/wake) keeps it.
struct OverloadContextKey: Equatable, Sendable {
    var outputDeviceUID: String?
    var sampleRate: Double
    /// Transport kind and program layout, as text (stereo, N-channel layout roles, binaural).
    var layout: String
}

/// One poll of the step-down: what the engine and the app look like now. Built by the coordinator from the live host.
struct OverloadPollInput: Equatable, Sendable {
    var now: TimeInterval
    /// Identity of the live graph host; nil while no graph renders (stopped). A new identity resets the counter baseline.
    var hostIdentity: GraphHostInstanceID?
    var context: OverloadContextKey?
    /// `n60_graph_load.lateBlocks` (monotonic since the graph was built).
    var lateBlocks: UInt64 = 0
    /// `n60_graph_load.lateBlocksInRebuild`: never triggers (that cost is the rebuild's, S6).
    var lateBlocksInRebuild: UInt64 = 0
    /// A measurement session runs, or the generator or a probe feed is in the graph: count, but take no step.
    var held = false
    /// Live ANC (Quiet Zone, feed-forward) or live MIMO treatment is armed.
    var treatmentArmed = false
    /// Steps that have something to shed in the live graph.
    var activeSteps: Set<OverloadStep> = []
}

/// What the coordinator must do after a poll.
enum OverloadStepDownAction: Equatable, Sendable {
    /// Disarm every armed live treatment through `LiveTreatmentArm` with `.processingOverload`. Never arms.
    case disarmTreatments
    /// Shed every kind of steps 1 through `level` on the live host (`OverloadStepDownPolicy.shedKinds`).
    case applyLevel(Int)
}

/// Pure state machine of the overload step-down (E23 S7b; design note 2, Q16 to Q19). No clock, no engine: the coordinator
/// feeds it one `OverloadPollInput` a second and carries out the returned actions.
///
/// - Overloaded: late blocks in `latePollsToTrigger` of the last `windowPolls` polls. One spike never steps down.
/// - Each trigger takes one step (skipping steps with nothing active), then `settlePolls` polls settle before the rule
///   applies again. When every step is taken and late blocks continue, `exhausted` is set; nothing else is shed.
/// - An armed treatment disarms at the first poll with a late block, before any step, even while held.
/// - Nothing comes back on its own: only `restoreAll` returns the stages. An overload within `recurrenceSeconds` of a
///   restore sets `recurredAfterRestore`.
/// - A change of context (device, rate, layout) clears it; losing the host (stop, sleep) keeps it.
/// - While held (measurement, generator, probe feed) late blocks are counted but no step is taken.
struct OverloadStepDownController: Equatable, Sendable {
    let enabled: Bool

    /// Highest step taken (0: none). Kinds of steps 1...level are shed.
    private(set) var level = 0
    /// The steps actually taken, in order (skipped empty steps are not listed).
    private(set) var takenSteps: [OverloadStep] = []
    /// Every step is taken and the overload went on.
    private(set) var exhausted = false
    /// The overload came back within `recurrenceSeconds` of Restore all.
    private(set) var recurredAfterRestore = false
    /// Polls with late blocks since the last poll (newest last), at most `windowPolls`.
    private(set) var window: [Bool] = []
    /// Late blocks counted while held or settling or after everything was shed, for the notice and diagnostics.
    private(set) var totalLateBlocks: UInt64 = 0
    /// Number of times the step-down disarmed a treatment.
    private(set) var treatmentDisarms = 0
    /// Number of times a device, rate or layout change cleared the step-down.
    private(set) var contextClears = 0

    private var settleRemaining = 0
    private var baselineHost: GraphHostInstanceID?
    private var baselineLate: UInt64 = 0
    private var context: OverloadContextKey?
    private var restoredAt: TimeInterval?

    init(enabled: Bool) {
        self.enabled = enabled
    }

    var shedKinds: Set<UInt32> { OverloadStepDownPolicy.shedKinds(level: level) }
    var isSteppedDown: Bool { level > 0 }

    /// One poll. Returns the actions to carry out, in order.
    mutating func poll(_ input: OverloadPollInput) -> [OverloadStepDownAction] {
        guard enabled else {
            // Flag off: count late blocks for diagnostics only; never step, disarm or clear.
            if let host = input.hostIdentity {
                if host == baselineHost {
                    totalLateBlocks &+= input.lateBlocks >= baselineLate ? input.lateBlocks - baselineLate : input.lateBlocks
                }
                baselineHost = host
                baselineLate = input.lateBlocks
            }
            return []
        }
        var actions: [OverloadStepDownAction] = []
        if let key = input.context, let previous = context, key != previous {
            let hadLevel = level > 0
            clear()
            contextClears += 1
            if hadLevel { actions.append(.applyLevel(0)) }
        }
        if let key = input.context { context = key }
        guard let host = input.hostIdentity else { return actions }
        if host != baselineHost {
            // A new graph: its counter starts again. Keep the step-down and put it on the new host.
            baselineHost = host
            baselineLate = input.lateBlocks
            window.removeAll()
            if level > 0 { actions.append(.applyLevel(level)) }
            return actions
        }
        let delta = input.lateBlocks >= baselineLate ? input.lateBlocks - baselineLate : input.lateBlocks
        baselineLate = input.lateBlocks
        totalLateBlocks &+= delta
        let late = delta > 0
        window.append(late)
        if window.count > OverloadStepDownPolicy.windowPolls { window.removeFirst(window.count - OverloadStepDownPolicy.windowPolls) }

        if late && input.treatmentArmed {
            treatmentDisarms += 1
            actions.append(.disarmTreatments)
        }
        if settleRemaining > 0 {
            settleRemaining -= 1
            return actions
        }
        guard !input.held, window.filter({ $0 }).count >= OverloadStepDownPolicy.latePollsToTrigger else { return actions }
        guard let next = OverloadStep.allCases.first(where: { $0.rawValue > level && input.activeSteps.contains($0) }) else {
            // Every step with work is taken (nothing is claimed as paused when nothing optional was running).
            if level > 0 { exhausted = true }
            return actions
        }
        if level == 0, let restoredAt, input.now - restoredAt <= OverloadStepDownPolicy.recurrenceSeconds {
            recurredAfterRestore = true
        }
        level = next.rawValue
        takenSteps.append(next)
        settleRemaining = OverloadStepDownPolicy.settlePolls
        actions.append(.applyLevel(level))
        return actions
    }

    /// The user's Restore all: every shed stage returns at once. Returns the action to carry out (nil when nothing is shed).
    mutating func restoreAll(now: TimeInterval) -> OverloadStepDownAction? {
        guard enabled else { return nil }
        let hadLevel = level > 0
        clear()
        restoredAt = now
        return hadLevel ? .applyLevel(0) : nil
    }

    private mutating func clear() {
        level = 0
        takenSteps.removeAll()
        exhausted = false
        recurredAfterRestore = false
        window.removeAll()
        settleRemaining = 0
        restoredAt = nil
    }
}
