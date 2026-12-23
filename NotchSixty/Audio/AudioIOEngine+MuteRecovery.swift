import Foundation

// E39 S6f part 2 (G98): the launch after a crash or a force-quit in the gap between two sessions. The device still carries
// the engine's mute, and `SetupMuteRecordStore` says what it was. The records become this run's own, inside a gap that is
// already open, so they come off by the rules of every other gap: once the next session runs, or once it is clear that
// none follows (`AudioIOEngine+CrossoverGapSilence.swift`). A tweeter is therefore protected as in an ordinary change.
// After a crash the app opens in Safe Launch, where nothing starts until the user chooses; the records wait for that too.
//
// A record is acted on only where the device still is as the engine left it, checked when the device is first seen (at
// launch, or when it is plugged in later) and again right before it is put back, because Safe Launch can wait for long.
// Anything else is the user's own setting and stays:
//   - unmuted, or not at zero any more: nothing to do;
//   - muted, but at another volume than when the engine muted it: someone changed it since;
//   - a crash while it was being put back: the mute could be either's.
// The last two are left muted, and the user is told. One case cannot be seen: a user who unmutes and mutes the device again
// at the same volume before it is put back.
// A device that returns after the launch is put back at once, as after any other replug, before a session runs on it.
//
// Main actor; nothing here runs on an audio callback. It reads no flag.
extension AudioIOEngine {
    /// Before the first device is read, so the engine's mute is never taken for the user's.
    /// True when the last run left some; a later call takes nothing and leaves the gap alone.
    @discardableResult
    func loadMutesFromLastRun() -> Bool {
        guard recovery.loadMutesFromLastRun() else { return false }
        recovery.crossoverGap.active = true
        recovery.crossoverGap.generation &+= 1
        recovery.lastRunGap = recovery.crossoverGap.generation
        scheduleCrossoverGapLimit(recovery.crossoverGap.generation)
        return true
    }

    /// The launch decides whether a session starts. `launch` may leave a silent start running, which ends the gap itself.
    /// The main window's task runs again when the window is opened again, so this never ends a gap of a later change.
    func holdingMutesFromLastRun(_ launch: () async -> Void) async {
        guard recovery.crossoverGap.active, let gap = recovery.lastRunGap, gap == recovery.crossoverGap.generation else {
            return await launch()
        }
        recovery.lastRunGap = nil
        recovery.crossoverGap.owned = true
        await launch()
        if !transport.processingOffStartInFlight { endCrossoverGap(ifStill: gap) }
        // Loading the profile or the start itself may have cleared it. A session that is still to come shows it once more.
        if lastErrorDescription == nil, let message = leftMutedMessage { setLastError(message) }
        if recovery.mutesWaitForSafeLaunch {
            recovery.lastRunGap = gap  // for the answer
        } else if !transport.processingOffStartInFlight {
            recovery.leftMutedUID = nil
        }
    }

    /// Every device of the last run's records that is here now: keep the record or drop it. One that cannot be read waits.
    /// Returns the ones kept.
    @discardableResult
    func checkMutesFromLastRun() -> Set<String> {
        var checked = Set<String>()
        for (uid, phase) in recovery.uncheckedMutes.sorted(by: { $0.key < $1.key }) {
            guard let device = outputDevices.first(where: { $0.uid == uid }),
                  let now = try? masterVolumeController.inspect(deviceID: device.deviceID) else { continue }
            let record = recovery.exclusiveHoldRestores[uid]
            let kept = phase == .muted ? record.flatMap { ExclusiveOutputAccess.stillOurs($0, now: now) } : nil
            recovery.noteMuteCheck(of: uid, keeping: kept)
            if kept != nil {
                checked.insert(uid)
            } else if Self.isSilent(now), record?.userMuted != true {
                recovery.leftMutedUID = uid
                setLastError(ExclusiveOutputAccess.leftMutedMessage(outputName: device.name))
            }
        }
        return checked
    }

    /// The device that was left muted, while it still is.
    var leftMutedMessage: String? {
        guard let uid = recovery.leftMutedUID, let device = outputDevices.first(where: { $0.uid == uid }),
              let now = try? masterVolumeController.inspect(deviceID: device.deviceID), Self.isSilent(now) else { return nil }
        return ExclusiveOutputAccess.leftMutedMessage(outputName: device.name)
    }

    private static func isSilent(_ now: MasterVolumeDeviceSnapshot) -> Bool {
        now.muted == true || (now.level ?? 1) <= ExclusiveOutputAccess.silentLevel
    }
}

extension ExclusiveOutputAccess {
    /// The last run's record as far as the device still shows it, or nil when the device is no longer as the engine left it.
    /// A choice the user made in the app during the gap is kept only where it is quieter.
    static func stillOurs(_ record: ProtectionRestore, now: MasterVolumeDeviceSnapshot) -> ProtectionRestore? {
        let muted = record.unmute && now.muted == true
        var kept = record
        if let volume = record.volume {
            guard let level = now.level, (now.loudestLevel ?? level) <= silentLevel else { return nil }
            kept = ProtectionRestore(uid: record.uid, unmute: muted, volume: min(volume, record.userLevel ?? volume))
        } else {
            guard muted else { return nil }
            let level = now.loudestLevel ?? now.level
            if let then = record.levelWhenMuted, let level, abs(level - then) > sameLevel { return nil }
            kept = ProtectionRestore(uid: record.uid, unmute: true, volume: nil)
            if let user = record.userLevel, let level, user < level { kept.userLevel = user }
        }
        if record.userMuted == true { kept.userMuted = true }
        kept.forSetupChange = true
        kept.levelWhenMuted = record.levelWhenMuted
        return kept
    }

    /// Two reads of a level nobody changed; a volume key moves it by 1/16 or, in fine steps, 1/64.
    static let sameLevel = 0.005

    static func leftMutedMessage(outputName: String) -> String {
        "\(outputName) is muted or at zero volume. Notch Sixty closed during a change to your setup and may have done this, "
            + "but it cannot tell, so it left \(outputName) as it is. Turn it up when you are ready."
    }
}
