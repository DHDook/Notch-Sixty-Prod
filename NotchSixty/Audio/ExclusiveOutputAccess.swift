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
// crossover the software mitigations are the message and muting the device (the E9 failsafe's capacitor advice still
// applies).
//
// Owner ruling (G73, 3 Dec 2026, option B): when the held device feeds drivers through the routing crossover, the engine
// also mutes it at the device (mute control, else volume scalar to zero) while it is held, best effort: Core Audio may
// refuse while another process holds the device, and the message says so. The mute is restored when the other app lets
// go (on any exit from the held state once the device is free); Stop, Quit or a force-quit while the other app still
// holds it leave the device muted, which fails safe (E23 G79).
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

    /// What the engine did to protect a crossover-fed device while it is held (G73, option B).
    enum Protection: Equatable, Sendable {
        /// The device mute control is now on.
        case muted
        /// No writable mute: the device volume is now zero.
        case volumeLowered
        /// The device was already muted; nothing to restore.
        case alreadyMuted
        /// The device has no writable mute or volume, or Core Audio refused the change.
        case refused
    }

    /// What to put back when the hold ends, keyed by device UID (the AudioDeviceID changes on replug; Core Audio keeps
    /// mute and volume per device, so a device unplugged while muted comes back muted). Main thread only.
    struct ProtectionRestore: Equatable, Sendable {
        let uid: String
        /// Turn the device mute off again.
        let unmute: Bool
        /// Put this device volume back (one level for every channel: a left/right balance is not kept, G80).
        let volume: Double?

        /// A new hold on a device whose earlier restore is still pending keeps the earlier (original) state.
        func merged(with newer: ProtectionRestore?) -> ProtectionRestore {
            guard let newer, newer.uid == uid else { return self }
            return ProtectionRestore(uid: uid, unmute: unmute || newer.unmute, volume: volume ?? newer.volume)
        }
    }

    /// The level below which a device volume counts as zero.
    static let silentLevel = 0.000_1

    /// Mutes a crossover-fed device through `controller`, best effort: the mute control first, else the volume to zero.
    /// Every write is read back, because the controller skips a control that is not settable without throwing, and a
    /// held device may refuse. Returns what happened and what to restore (nil when nothing changed).
    static func protect(
        deviceID: AudioDeviceID, uid: String, controller: any MasterVolumeDeviceControlling
    ) -> (Protection, ProtectionRestore?) {
        guard let snapshot = try? controller.inspect(deviceID: deviceID) else { return (.refused, nil) }
        let capabilities = snapshot.capabilities
        if capabilities.muteWritable {
            if snapshot.muted == true { return (.alreadyMuted, nil) }
            try? controller.setMuted(true, deviceID: deviceID)
            if (try? controller.inspect(deviceID: deviceID))?.muted == true {
                return (.muted, ProtectionRestore(uid: uid, unmute: true, volume: nil))
            }
        }
        if capabilities.volumeWritable, let level = snapshot.level, level > silentLevel {
            try? controller.setVolume(0, deviceID: deviceID)
            if let after = (try? controller.inspect(deviceID: deviceID))?.level, after <= silentLevel {
                return (.volumeLowered, ProtectionRestore(uid: uid, unmute: false, volume: level))
            }
        }
        return (.refused, nil)
    }

    /// Puts the device back and reads it back; false when Core Audio refused or the device cannot be read (the caller
    /// keeps the record and tells the user). A change the user made while held wins: the mute is turned off only if the
    /// device is still muted, and the volume is put back only if it is still at zero.
    static func restore(
        _ restore: ProtectionRestore, deviceID: AudioDeviceID, controller: any MasterVolumeDeviceControlling
    ) -> Bool {
        guard let now = try? controller.inspect(deviceID: deviceID) else { return false }
        let restoreMute = restore.unmute && now.muted == true
        let restoreVolume = restore.volume.flatMap { volume in
            (now.level.map { $0 <= silentLevel } ?? false) ? volume : nil
        }
        if restoreMute { try? controller.setMuted(false, deviceID: deviceID) }
        if let restoreVolume { try? controller.setVolume(restoreVolume, deviceID: deviceID) }
        guard restoreMute || restoreVolume != nil else { return true }
        guard let after = try? controller.inspect(deviceID: deviceID) else { return false }
        if restoreMute, after.muted == true { return false }
        if restoreVolume != nil, let level = after.level, level <= silentLevel { return false }
        return true
    }

    /// The message shown while held. `protection` is nil when the device does not feed drivers through the routing
    /// crossover (E9); otherwise it says what the engine did about the other app's full-range, unprocessed audio.
    static func message(holderName: String?, outputName: String, protection: Protection?) -> String {
        let who = holderName ?? "Another app"
        var text = "\(who) has taken exclusive control of \(outputName), so Notch Sixty cannot play to it. "
            + "Its audio is not processed by Notch Sixty. Processing resumes when it lets go of the device."
        guard let protection else { return text }
        text += " \(outputName) feeds your drivers through an active crossover, and full-range audio can damage a tweeter: "
        switch protection {
        case .muted, .alreadyMuted:
            text += "Notch Sixty has muted \(outputName) until the other app lets go."
        case .volumeLowered:
            text += "Notch Sixty has turned \(outputName) down to zero until the other app lets go."
        case .refused:
            text += "Notch Sixty could not mute \(outputName) (the device refused), so turn the other app down or quit it now."
        }
        return text
    }

    /// Stop or Quit while the other app still holds a crossover-fed device: the engine leaves it muted.
    static func stillHeldMessage(holderName: String?, outputName: String) -> String {
        "\(holderName ?? "Another app") still holds \(outputName), so Notch Sixty leaves it muted to protect your "
            + "drivers. Start Notch Sixty again after the other app lets go, or unmute it in System Settings > Sound."
    }

    static func restoreFailedMessage(outputName: String) -> String {
        "Notch Sixty could not unmute \(outputName) after the other app let go. Turn it back up in System Settings > Sound."
    }

    /// The app name for a pid (main thread).
    @MainActor
    static func appName(pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName
    }
}
