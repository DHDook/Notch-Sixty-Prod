import Foundation

enum AudioLifecycleState: String, CaseIterable, Equatable, Sendable {
    case idle
    case requestingPermission
    case creatingTap
    case creatingAggregate
    case openingOutput
    case starting
    case running
    case reconfiguring
    case recoveringOutput
    /// E36: fade out, change the input source, fade in. Only entered behind `e36.virtual-driver`.
    case switchingInput
    /// E36: the chosen input (the virtual device) is absent or refused; waits for it, never falls back to the tap.
    case waitingForInputDevice
    /// E23 S8: another app holds the selected output in exclusive (hog) mode. The transport is torn down, nothing of ours
    /// plays, and the engine waits for the same device to be released, then rebuilds through `recoveringOutput`.
    case outputHeldByAnotherApp
    case stopping
    case failed
}

struct AudioLifecycleTransitionError: Error, Equatable, Sendable, LocalizedError {
    let from: AudioLifecycleState
    let to: AudioLifecycleState

    var errorDescription: String? {
        "Invalid audio lifecycle transition: \(from.rawValue) → \(to.rawValue)"
    }
}

struct AudioLifecycleStateMachine: Equatable, Sendable {
    private(set) var state: AudioLifecycleState

    init(initialState: AudioLifecycleState = .idle) {
        self.state = initialState
    }

    mutating func transition(to nextState: AudioLifecycleState) throws {
        guard Self.canTransition(from: state, to: nextState) else {
            throw AudioLifecycleTransitionError(from: state, to: nextState)
        }
        state = nextState
    }

    static func canTransition(
        from currentState: AudioLifecycleState,
        to nextState: AudioLifecycleState
    ) -> Bool {
        switch currentState {
        case .idle:
            // recoveringOutput: resume-after-wake waits for the same output UID
            // to re-enumerate instead of making one start attempt.
            return nextState == .requestingPermission
                || nextState == .creatingTap
                || nextState == .recoveringOutput
                || nextState == .waitingForInputDevice
                || nextState == .outputHeldByAnotherApp
        case .requestingPermission:
            return nextState == .creatingTap || nextState == .idle || nextState == .failed
        case .creatingTap:
            return nextState == .creatingAggregate || nextState == .stopping || nextState == .failed
        case .creatingAggregate:
            return nextState == .openingOutput || nextState == .stopping || nextState == .failed
        case .openingOutput:
            return nextState == .starting || nextState == .stopping || nextState == .failed
        case .starting:
            return nextState == .running || nextState == .stopping || nextState == .failed
        case .running:
            return nextState == .reconfiguring || nextState == .recoveringOutput || nextState == .switchingInput
                || nextState == .waitingForInputDevice || nextState == .outputHeldByAnotherApp
                || nextState == .stopping || nextState == .failed
        case .reconfiguring:
            return nextState == .running || nextState == .recoveringOutput || nextState == .outputHeldByAnotherApp
                || nextState == .stopping || nextState == .failed
        case .recoveringOutput:
            return nextState == .running || nextState == .reconfiguring || nextState == .outputHeldByAnotherApp
                || nextState == .stopping || nextState == .failed
        case .outputHeldByAnotherApp:
            // Released (or the device went away): rebuild through the recovery loop, which waits for the same UID.
            return nextState == .recoveringOutput || nextState == .stopping || nextState == .failed
        case .switchingInput:
            return nextState == .running || nextState == .waitingForInputDevice || nextState == .stopping
                || nextState == .failed
        case .waitingForInputDevice:
            return nextState == .running || nextState == .switchingInput || nextState == .stopping
                || nextState == .failed
        case .stopping:
            return nextState == .idle || nextState == .failed
        case .failed:
            return nextState == .stopping || nextState == .idle
        }
    }
}

/// Retry policy for `recoveringOutput`. Waiting for an absent output is cheap
/// (device enumeration only) and stays responsive. When the output is present
/// but the transport cannot be built, each attempt creates and destroys a
/// process tap and aggregate device, so attempts back off and eventually fail
/// rather than churning coreaudiod indefinitely.
enum OutputRecoveryRetryPolicy {
    static let absentOutputPollInterval: TimeInterval = 0.5
    static let initialBuildRetryDelay: TimeInterval = 0.5
    static let maximumBuildRetryDelay: TimeInterval = 10.0
    static let maximumConsecutiveBuildFailures = 8

    static func buildRetryDelay(afterConsecutiveFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return initialBuildRetryDelay }
        let exponent = Double(min(failures - 1, 16))
        return min(initialBuildRetryDelay * pow(2.0, exponent), maximumBuildRetryDelay)
    }

    static func shouldFail(afterConsecutiveFailures failures: Int) -> Bool {
        failures >= maximumConsecutiveBuildFailures
    }
}
