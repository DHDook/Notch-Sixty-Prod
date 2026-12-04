import AppKit
import CoreAudio
import Foundation

// E23 S8: another app takes exclusive (hog) control of the selected output.
//
// Finding (software; recorded in docs/epics/E23.md S8): `kAudioDevicePropertyHogMode` holds the pid of the process with
// exclusive access, or -1 when the device is free. While another process holds it, Core Audio refuses I/O to that device
// from every other process (`kAudioDevicePermissionsError`, '!hog'), so our aggregate cannot play and a rebuild fails.
// Exclusive-mode players usually also set the device rate to the track rate while they hold it. The listener hears the
// other app only, bit-perfect and unprocessed: no EQ, correction, crossover or protection limiter of ours. Nothing in a
// public API lets one process stop another's exclusive output, so on a DAC that feeds drivers through the routing
// crossover the only software mitigation is the message (the E9 failsafe's capacitor advice still applies).
//
// The engine names the state (`outputHeldByAnotherApp`), tears its transport down so it never fights for the device,
// ignores rate changes while held, and rebuilds at the device's current rate once the device is free again.
//
// Control plane only (main thread). Nothing here runs on an audio callback.

/// Who holds the selected output. `name` is nil when the process has gone or has no app name.
struct ExclusiveOutputHolder: Equatable, Sendable {
    let pid: pid_t
    let name: String?
}

enum ExclusiveOutputAccess {
    enum Action: Equatable, Sendable {
        case none
        /// Tear the transport down and wait in `outputHeldByAnotherApp`.
        case hold
        /// The device is free again: rebuild through `recoveringOutput`.
        case resume
    }

    /// The other process holding the device, or nil when it is free (-1), held by this process, or unreadable.
    static func otherHolderPID(hogOwner: pid_t?, ownPID: pid_t) -> pid_t? {
        guard let hogOwner, hogOwner > 0, hogOwner != ownPID else { return nil }
        return hogOwner
    }

    /// What a change of the device's exclusive owner means in each lifecycle state. Start-up states are covered by the
    /// check before each build; stopping, failed and the input states never react.
    static func action(state: AudioLifecycleState, heldByOther: Bool) -> Action {
        if heldByOther {
            switch state {
            case .running, .reconfiguring, .recoveringOutput: return .hold
            default: return .none
            }
        }
        return state == .outputHeldByAnotherApp ? .resume : .none
    }

    /// Whether a build or start failure is Core Audio refusing the device because another process holds it.
    static func isExclusiveAccessRefusal(_ error: Error) -> Bool {
        if case CoreAudioTransportError.operationFailed(_, let status) = error {
            return status == kAudioDevicePermissionsError
        }
        return false
    }

    /// The message shown while held. `protectedOutput` is true when the device feeds drivers through the routing
    /// crossover (E9), where the other app's full-range audio reaches the drivers unprocessed.
    static func message(holderName: String?, outputName: String, protectedOutput: Bool) -> String {
        let who = holderName ?? "Another app"
        var text = "\(who) has taken exclusive control of \(outputName), so Notch Sixty cannot play to it. "
            + "Its audio is not processed by Notch Sixty. Processing resumes when it lets go of the device."
        if protectedOutput {
            text += " \(outputName) feeds your drivers through an active crossover: turn the other app down or quit it, "
                + "because its full-range audio can damage a tweeter."
        }
        return text
    }

    /// The app name for a pid (main thread).
    @MainActor
    static func appName(pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName
    }
}
