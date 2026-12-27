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
// holds it leave the device muted, which fails safe (E23 G84).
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

    /// The other process holding the device, or nil when it is free (-1), held by this process, unreadable, or held by
    /// a process that has exited (G76: a stale owner must not keep the engine waiting; a refusal from such a device is
    /// then an ordinary counted build failure, so the recovery backoff ends it).
    static func otherHolderPID(
        hogOwner: pid_t?, ownPID: pid_t, isAlive: (pid_t) -> Bool = ExclusiveOutputAccess.isProcessAlive
    ) -> pid_t? {
        guard let hogOwner, hogOwner > 0, hogOwner != ownPID, isAlive(hogOwner) else { return nil }
        return hogOwner
    }

    /// Whether a process exists: signal 0 checks without sending anything. Only "no such process" counts as gone; a
    /// refusal (the sandbox, another user) means it exists. Limits: if the sandbox refuses signal 0 to every other
    /// process, an exited holder is never detected here (Core Audio clearing the owner still ends the hold), and a pid
    /// reused by a new process reads as alive.
    static func isProcessAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }

    /// How often a held engine checks that the holder still exists (G76). Core Audio normally clears the owner when a
    /// process exits and the listener fires; this covers an owner that is never cleared.
    static let holderLivenessInterval: TimeInterval = 5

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
    struct ProtectionRestore: Equatable, Codable, Sendable {
        let uid: String
        /// Turn the device mute off again.
        let unmute: Bool
        /// Put this device volume back (one level for every channel: a left/right balance is not kept, G85).
        let volume: Double?
        /// G86: a level the user set in the app while held; written on release instead of `volume`.
        var userLevel: Double? = nil
        /// G86: a mute the user set in the app while held; written on release instead of the engine's own unmute.
        var userMuted: Bool? = nil
        /// E39 S6f (G61): muted between two sessions of a setup change, not for another app.
        var forSetupChange = false
        /// G98: the device's highest channel when it was muted for a setup change.
        var levelWhenMuted: Double? = nil

        /// A new hold on a device whose earlier restore is still pending keeps the earlier (original) state.
        func merged(with newer: ProtectionRestore?) -> ProtectionRestore {
            guard let newer, newer.uid == uid else { return self }
            return ProtectionRestore(
                uid: uid, unmute: unmute || newer.unmute, volume: volume ?? newer.volume,
                userLevel: userLevel ?? newer.userLevel, userMuted: userMuted ?? newer.userMuted,
                forSetupChange: forSetupChange && newer.forSetupChange, levelWhenMuted: levelWhenMuted)
        }

        /// G86: the record with an in-app change made while held; a nil argument keeps the earlier choice.
        func folding(level: Double?, muted: Bool?) -> ProtectionRestore {
            ProtectionRestore(
                uid: uid, unmute: unmute, volume: volume, userLevel: level ?? userLevel, userMuted: muted ?? userMuted,
                forSetupChange: forSetupChange, levelWhenMuted: levelWhenMuted)
        }
    }

    /// The level below which a device volume counts as zero.
    static let silentLevel = 0.000_1

    /// Mutes a crossover-fed device through `controller`, best effort: the mute control first, else the volume to zero.
    /// Every write is read back, because the controller skips a control that is not settable without throwing, and a
    /// held device may refuse. Returns what happened and what to restore (nil when nothing changed).
    /// `betweenSessions` (E39 S6f, G61): different channel levels are left alone, because the restore writes one level to
    /// every channel (G85), and a write that Core Audio took but the device does not show yet is returned to put back too:
    /// a device may apply it after this read. The restore writes only what is then still muted or at zero. `willChange`
    /// (G98) gets the record of each write before it is made.
    static func protect(
        deviceID: AudioDeviceID, uid: String, controller: any MasterVolumeDeviceControlling, betweenSessions: Bool = false,
        keepsLateWrites: Bool = false,  // E39 S8 (G99): the hold also records a write the device has not shown yet
        willChange: (ProtectionRestore) -> Void = { _ in }
    ) -> (Protection, ProtectionRestore?) {
        guard let snapshot = try? controller.inspect(deviceID: deviceID) else { return (.refused, nil) }
        let capabilities = snapshot.capabilities
        var unshown: ProtectionRestore?
        if capabilities.muteWritable {
            if snapshot.muted == true { return (.alreadyMuted, nil) }
            var restore = ProtectionRestore(uid: uid, unmute: true, volume: nil)
            if betweenSessions { restore.levelWhenMuted = snapshot.loudestLevel ?? snapshot.level }
            willChange(restore)
            if (try? controller.setMuted(true, deviceID: deviceID)) != nil, betweenSessions || keepsLateWrites {
                unshown = restore
            }
            if (try? controller.inspect(deviceID: deviceID))?.muted == true {
                return (.muted, restore)
            }
        }
        if betweenSessions, let level = snapshot.level, abs((snapshot.loudestLevel ?? level) - level) > silentLevel {
            return (.refused, unshown)
        }
        if capabilities.volumeWritable, let level = snapshot.level, level > silentLevel {
            let restore = ProtectionRestore(uid: uid, unmute: unshown != nil, volume: level)
            willChange(restore)
            let taken = (try? controller.setVolume(0, deviceID: deviceID)) != nil
            if let after = (try? controller.inspect(deviceID: deviceID))?.level, after <= silentLevel {
                return (.volumeLowered, restore)
            }
            if taken, betweenSessions || keepsLateWrites { unshown = restore }
        }
        return (.refused, unshown)
    }

    /// Puts the device back and reads it back; false when Core Audio refused or the device cannot be read (the caller
    /// keeps the record and tells the user). An in-app change made while held (G86) is written as the user set it.
    /// Otherwise a change made outside the app while held wins: the mute is turned off only if the device is still
    /// muted, and the volume is put back only if it is still at zero.
    static func restore(
        _ restore: ProtectionRestore, deviceID: AudioDeviceID, controller: any MasterVolumeDeviceControlling
    ) -> Bool {
        guard let now = try? controller.inspect(deviceID: deviceID) else { return false }
        var targetMuted: Bool?
        if let userMuted = restore.userMuted, now.capabilities.muteWritable {
            targetMuted = userMuted
        } else if restore.unmute, now.muted == true {
            targetMuted = false
        }
        var targetLevel: Double?
        if let userLevel = restore.userLevel, now.capabilities.volumeWritable {
            targetLevel = userLevel
        } else if let volume = restore.volume, let level = now.level, level <= silentLevel {
            targetLevel = volume
        }
        let writeMute = targetMuted != nil && now.muted != targetMuted
        let writeLevel = targetLevel.map { target in now.level.map { abs($0 - target) > silentLevel } ?? true } ?? false
        if writeMute, let targetMuted { try? controller.setMuted(targetMuted, deviceID: deviceID) }
        if writeLevel, let targetLevel { try? controller.setVolume(targetLevel, deviceID: deviceID) }
        guard writeMute || writeLevel else { return true }
        guard let after = try? controller.inspect(deviceID: deviceID) else { return false }
        if writeMute, after.muted != targetMuted { return false }
        if writeLevel, let targetLevel, let level = after.level, (targetLevel > silentLevel) != (level > silentLevel) {
            return false
        }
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

    /// Stop or Quit while the other app still holds a crossover-fed device: the engine leaves it muted. After Stop the
    /// engine keeps watching the device and unmutes it when the other app lets go (G88); after Quit nothing watches.
    static func stillHeldMessage(holderName: String?, outputName: String) -> String {
        "\(holderName ?? "Another app") still holds \(outputName), so Notch Sixty leaves it muted to protect your "
            + "drivers until the other app lets go. You can also unmute it in System Settings > Sound."
    }

    /// G74: a build refused because another app holds a device of the build other than the selected output (a fold or
    /// spatial program source, or a routed output). Only the selected output is watched, so this stays an ordinary
    /// counted build failure; the message names the holder instead of a raw Core Audio status.
    static func sourceHeldMessage(holderName: String?, deviceName: String, outputName: String) -> String {
        "\(holderName ?? "Another app") has taken exclusive control of \(deviceName), which Notch Sixty needs to play to "
            + "\(outputName). Quit the other app or have it let go of \(deviceName)."
    }

    static func restoreFailedMessage(outputName: String) -> String {
        "Notch Sixty could not unmute \(outputName) after the other app let go. Turn it back up in System Settings > Sound."
    }

    static func restoreAfterChangeFailedMessage(outputName: String) -> String {
        "Notch Sixty muted \(outputName) while it changed your setup and could not turn it back up. Turn it up in System Settings > Sound."
    }

    /// The app name for a pid (main thread).
    @MainActor
    static func appName(pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName
    }
}
