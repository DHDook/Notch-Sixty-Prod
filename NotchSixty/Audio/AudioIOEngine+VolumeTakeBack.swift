import CoreAudio
import Foundation

// E30 G24: a Playback System switch gave a device a louder volume of its own and the start that followed was refused. That
// volume has to come down again, but the device may be away, muted for a change, or refuse. `VolumeSafetyState.returnsToUndo`
// holds what is still owed per output, until the app quits. `ReturnToUndo.owes` alone decides, always from what the device reads:
//  - settled: nothing is louder than the quieter level, or it plays at a level the app did not leave there. A level chosen
//    in the app settles it too, once the device was seen to follow.
//  - owed: it is written down, never up. A device that does not follow keeps the entry and a message on screen, and is
//    asked again when it returns, before a start and when the maximum level is lowered: a device may report each refused
//    write as a change, so not at every reading.
// When a reading leaves it open, the entry and the message stay.
//
// Every connected output is taken back, also one that is not selected: it may play as a member of an output group or a
// routing (G54). A device may follow late or ramp down, so for a while after each write a level between the old one and the
// one asked for is "on the way" and not anybody's choice (G56, `Settling`). One that stops above it is asked for less, once. `lookAtReturns` reads it again when that ends.

extension VolumeSafetyState {
    /// A volume that still has to come down.
    struct ReturnToUndo: Equatable {
        /// The system whose start was refused.
        var systemID: UUID
        /// The level before the switch, or a lower one asked for since that the device did not follow. Never goes up.
        var target: Double
        /// The levels the app itself left there: restored, as reported, and where a refusal kept it.
        var appLevels: [Double]
        var asksAgain = true
        /// It was asked and did not come down.
        var refused = false
        /// The last write, while its result may still be coming (G56).
        var settling: Settling?

        /// `loudest` is louder than `goal`, at a level nobody chose.
        func owes(_ loudest: Double, mean: Double? = nil, goal: Double) -> Bool {
            loudest > goal + deviceTolerance && appLevels.contains { level in
                abs(level - loudest) <= deviceTolerance || mean.map { abs(level - $0) <= deviceTolerance } ?? false
            }
        }
    }

    /// E30 G56: a device that was asked to go from `from` to `goal` and may take a while.
    struct Settling: Equatable {
        /// How long a device may stay at one level before that counts as where it ends, and the longest a ramp may take.
        static let still = 1.0, longest = 5.0
        var from: Double, goal: Double
        /// The user asked for `goal`; otherwise it is the quieter level taken back.
        var chosen: Bool
        var started: TimeInterval
        private(set) var lowest: Double
        private(set) var until: TimeInterval
        /// It stopped above `goal` and was asked for less once.
        var askedForLess = false

        init(from: Double, goal: Double, chosen: Bool, now: TimeInterval) {
            (self.from, self.goal, self.chosen, started, lowest, until) = (from, goal, chosen, now, from, now + Self.still)
        }

        /// `loudest` lies between the two and the device was asked, or still came down, a moment ago.
        mutating func isOnTheWay(_ loudest: Double, now: TimeInterval) -> Bool {
            guard loudest > goal + deviceTolerance, loudest < from - deviceTolerance, now < started + Self.longest else { return false }
            let falling = loudest < lowest - deviceTolerance
            if falling {
                lowest = loudest
                until = now + Self.still
            }
            return falling || now < until
        }

        /// It moved and then stayed above `goal`: its steps are coarse, or it rounds up. Worth one round of lower writes.
        func stoppedAbove(_ loudest: Double) -> Bool {
            !askedForLess && loudest > goal + deviceTolerance && loudest < from - deviceTolerance
        }

        /// The device ended at the quieter level, or a rounding step above it, because of the app's own writes.
        func endedHere(_ loudest: Double, now: TimeInterval) -> Bool {
            !chosen && loudest <= goal + roundingStep + deviceTolerance && now < started + Self.longest + Self.still
        }
    }
}

extension AudioIOEngine {
    /// The message while an output of the setup does not come down, the selected one first; nil otherwise. A success elsewhere
    /// does not clear it.
    var refusedReturnMessage: String? {
        guard volumeSafety.isEnabled, volumeSafety.returnsToUndo.contains(where: { $0.value.refused }),
              let output = ([selectedOutputDevice].compactMap { $0 } + otherSetupOutputs)
                  .first(where: { volumeSafety.returnsToUndo[$0.uid]?.refused == true }) else { return nil }
        return Self.refusedReturnMessage(output)
    }

    private static func refusedReturnMessage(_ output: AudioOutputDevice) -> String {
        "\(output.name) is still at the louder volume of a Playback System that did not start, and did not accept a lower one. Turn it down on the device."
    }

    /// What `output` owes and the level it goes to, at most the maximum level; nil when it owes nothing.
    private func owedReturn(_ output: AudioOutputDevice) -> (entry: VolumeSafetyState.ReturnToUndo, goal: Double)? {
        guard volumeSafety.isEnabled, let entry = volumeSafety.returnsToUndo[output.uid] else { return nil }
        guard let cap = volumeLimitLevel(output: output, controlMode: .device) else { return (entry, entry.target) }
        return (entry.adding(cap), min(entry.target, cap))  // a level at the limit is the app's own write too
    }

    /// Adds what a switch restored to what `uid` owes. The quietest level before any of them counts.
    func oweReturn(of uid: String, change: VolumeSafetyState.VolumeSwitch, systemID: UUID) {
        var entry = volumeSafety.returnsToUndo[uid]
            ?? .init(systemID: systemID, target: change.before.level, appLevels: [])
        entry.systemID = systemID
        entry.target = min(entry.target, change.before.level)
        entry.appLevels += [change.restored.level, change.reported.level].filter { !entry.appLevels.contains($0) }
        entry.asksAgain = true
        volumeSafety.returnsToUndo[uid] = entry
    }

    func askReturnAgain(of uid: String?) {
        if let uid { volumeSafety.returnsToUndo[uid]?.asksAgain = true }
    }

    /// The device as read, with an owed volume turned down. While a mute of the engine is on it only what is put back
    /// afterwards is lowered (`loweringHeldVolume` lowers the device itself before the mute goes).
    func takingBackReturnedVolume(_ snapshot: MasterVolumeDeviceSnapshot, output: AudioOutputDevice) -> MasterVolumeDeviceSnapshot {
        guard let (entry, goal) = owedReturn(output), let level = snapshot.level,
              snapshot.capabilities.controlMode == .device else { return snapshot }
        let loudest = snapshot.loudestLevel ?? level
        let owes = entry.owes(loudest, mean: level, goal: goal)
        if let record = recovery.exclusiveHoldRestores[output.uid] {
            let lowered = lowering(record, entry: entry, goal: goal)
            if lowered != record { recovery.setExclusiveHoldRestore(lowered, for: output.uid) }
            guard owes, isMutedForCrossoverGap(output.uid) else { return snapshot }
            var after = snapshot
            (after.level, after.loudestLevel, after.levelDB) = (goal, goal, nil)
            return after
        }
        guard output.uid != selectedOutputDevice?.uid || !exclusiveHoldProtectsSelectedOutput else { return snapshot }
        let now = volumeSafety.now()
        var settling = entry.settling
        let onTheWay = settling?.isOnTheWay(loudest, now: now) ?? false
        let stoppedAbove = !onTheWay && settling?.stoppedAbove(loudest) == true
        let endedHere = settling?.endedHere(loudest, now: now) == true
        guard owes || (stoppedAbove && endedHere) else {
            if onTheWay {
                volumeSafety.returnsToUndo[output.uid]?.settling = settling
            } else {
                settleReturn(of: output, leaving: endedHere || abs(loudest - goal) <= VolumeSafetyState.deviceTolerance ? level : nil)
            }
            return snapshot
        }
        guard entry.asksAgain || stoppedAbove else {
            volumeSafety.returnsToUndo[output.uid]?.settling = settling
            return snapshot
        }
        // A level the user asked for that the device only came near to is still the one to reach, unless it is asked anew.
        let chosen = entry.asksAgain ? nil : settling.flatMap { $0.chosen ? $0.goal : nil }
        let aim = max(goal, chosen ?? goal)
        // Before the writes: a device may report them at once.
        volumeSafety.returnsToUndo[output.uid]?.asksAgain = false
        var asked = VolumeSafetyState.Settling(
            from: max(loudest, settling?.from ?? loudest), goal: aim, chosen: chosen != nil, now: now)
        asked.askedForLess = stoppedAbove
        volumeSafety.returnsToUndo[output.uid]?.settling = asked
        let after = bringingDown(snapshot, to: aim, output: output, onlyIfNear: !stoppedAbove)
        guard volumeSafety.returnsToUndo[output.uid] != nil else { return after }
        if (after.loudestLevel ?? after.level ?? 1) <= aim + VolumeSafetyState.deviceTolerance {
            settleReturn(of: output, leaving: chosen == nil ? after.level : nil)
        } else {
            keepReturn(of: output, at: after)
        }
        return after
    }

    /// Before the engine's own mute is taken off `output`: a louder volume under it goes down first, and is not put back.
    /// A level chosen in the app meanwhile stands.
    func loweringHeldVolume(
        _ record: ExclusiveOutputAccess.ProtectionRestore, output: AudioOutputDevice
    ) -> ExclusiveOutputAccess.ProtectionRestore {
        guard let (entry, goal) = owedReturn(output) else { return record }
        if let now = try? masterVolumeController.inspect(deviceID: output.deviceID), let level = now.level,
           entry.owes(now.loudestLevel ?? level, mean: level, goal: goal) {
            _ = bringingDown(now, to: goal, output: output, onlyIfNear: true)
        }
        return lowering(record, entry: entry, goal: goal)
    }

    private func lowering(
        _ record: ExclusiveOutputAccess.ProtectionRestore, entry: VolumeSafetyState.ReturnToUndo, goal: Double
    ) -> ExclusiveOutputAccess.ProtectionRestore {
        func allowed(_ level: Double) -> Double { entry.owes(level, goal: goal) ? goal : level }
        return ExclusiveOutputAccess.ProtectionRestore(
            uid: record.uid, unmute: record.unmute, volume: record.volume.map(allowed), userLevel: record.userLevel.map(allowed),
            userMuted: record.userMuted, forSetupChange: record.forSetupChange, levelWhenMuted: record.levelWhenMuted)
    }

    /// Writes `level` to `output` while a volume is owed there; returns the level it then plays at, or nil when nothing is
    /// owed and the ordinary write applies. `chosen`: the user or a system switch asked for this level; otherwise only the
    /// maximum level moved it, and the owed volume comes down instead. A choice settles the debt when the device was seen
    /// to move and is no louder than it.
    func writingOverReturn(_ level: Double, chosen: Bool, output: AudioOutputDevice) throws -> Double? {
        guard owedReturn(output) != nil else { return nil }
        let before = try? masterVolumeController.inspect(deviceID: output.deviceID)
        guard chosen else {
            askReturnAgain(of: output.uid)
            guard let before else { return masterVolumeConfiguration.level }
            return enforcingVolumeLimit(takingBackReturnedVolume(before, output: output), output: output).level
        }
        let tolerance = VolumeSafetyState.deviceTolerance
        func loudness(_ snapshot: MasterVolumeDeviceSnapshot?) -> Double? { snapshot?.loudestLevel ?? snapshot?.level }
        let earlier = volumeSafety.returnsToUndo[output.uid]?.settling
        volumeSafety.returnsToUndo[output.uid]?.settling = loudness(before).map {
            .init(from: max($0, earlier?.from ?? $0), goal: level, chosen: true, now: volumeSafety.now())
        }
        do { try masterVolumeController.setVolume(level, deviceID: output.deviceID) } catch {
            volumeSafety.returnsToUndo[output.uid]?.settling = earlier  // nothing was asked for
            throw error
        }
        var after = try? masterVolumeController.inspect(deviceID: output.deviceID)
        var moved = false
        if let old = loudness(before), let now = loudness(after) { moved = abs(now - old) > tolerance }
        if moved, let now = after, let loudest = loudness(now), loudest > level + tolerance {
            after = bringingDown(now, to: level, output: output, onlyIfNear: true)  // it rounds up
        }
        guard volumeSafety.returnsToUndo[output.uid] != nil else { return after?.level ?? level }
        let notLouder = loudness(after).map { $0 <= level + tolerance } ?? false
        if moved, notLouder {
            settleReturn(of: output, leaving: nil)
            return after?.level
        }
        if let target = volumeSafety.returnsToUndo[output.uid]?.target {
            volumeSafety.returnsToUndo[output.uid]?.target = min(target, level)
        }
        if after == nil { askReturnAgain(of: output.uid) }
        keepReturn(of: output, at: notLouder ? nil : after)
        return after?.level ?? masterVolumeConfiguration.level
    }

    /// Nothing is owed any more. `leaving`: the level the app brought it to, which is not remembered as the system's own.
    private func settleReturn(of output: AudioOutputDevice, leaving level: Double?) {
        guard let entry = volumeSafety.returnsToUndo.removeValue(forKey: output.uid) else { return }
        if volumeSafety.refusedDeviceLevel?.outputUID == output.uid { volumeSafety.refusedDeviceLevel = nil }
        // Another output's message, also one about the maximum level, stays.
        if output.uid == selectedOutputDevice?.uid || volumeSafety.shownMessage == Self.refusedReturnMessage(output) {
            clearVolumeSafetyMessage()
        }
        guard let level else { return }
        volumeSafety.undoneSystems[output.uid] = (entry.systemID, SystemVolumeRecord(
            outputUID: output.uid, controlMode: MasterVolumeControlMode.device.rawValue, level: level))
    }

    /// It did not come down (or cannot be read): the entry stays and the message shows.
    private func keepReturn(of output: AudioOutputDevice, at snapshot: MasterVolumeDeviceSnapshot?) {
        guard var entry = volumeSafety.returnsToUndo[output.uid] else { return }
        entry.refused = true
        if let stayed = snapshot?.loudestLevel ?? snapshot?.level { entry = entry.adding(stayed) }
        volumeSafety.returnsToUndo[output.uid] = entry
        scheduleReturnLook()
        // An output that is neither selected nor part of the setup plays nothing of ours: it has no message.
        guard let message = refusedReturnMessage else { return }
        // The selected output refuses the maximum level: that message stays, the Volume card names this one.
        if output.uid != selectedOutputDevice?.uid, volumeSafety.refusedDeviceLevel != nil, volumeSafetyMessageShown { return }
        volumeSafety.shownMessage = message
        setLastError(message)
    }

    // MARK: - Outputs that are not selected, and late ones (G54, G56)

    /// Turns down every connected output that still owes something, besides the selected one, which every volume reading
    /// looks at. One that was away is asked again.
    func takeBackOtherReturns() {
        guard volumeSafety.isEnabled, !volumeSafety.returnsToUndo.isEmpty else { return }
        for uid in volumeSafety.returnsToUndo.keys.sorted() where uid != selectedOutputDevice?.uid {
            guard let output = outputDevices.first(where: { $0.uid == uid }) else {
                askReturnAgain(of: uid)
                continue
            }
            guard let snapshot = try? masterVolumeController.inspect(deviceID: output.deviceID) else { continue }
            _ = takingBackReturnedVolume(snapshot, output: output)
        }
        scheduleReturnLook()
    }

    /// Reads the owed outputs again. It writes only where a write is still due.
    func lookAtReturns() {
        guard let selected = selectedOutputDevice?.uid, volumeSafety.returnsToUndo[selected] != nil,
              masterVolumeSynchronizedOutputUID == selected, !exclusiveRestorePendingForSelectedOutput,
              !exclusiveHoldProtectsSelectedOutput else { return takeBackOtherReturns() }
        try? synchronizeMasterVolumeFromSelectedDevice()
        takeBackOtherReturns()
    }

    /// Looks again soon while a device may still be coming down, and every few seconds while an output that is not selected
    /// refuses: nothing reports its volume. The selected one reports its own changes.
    private func scheduleReturnLook() {
        let now = volumeSafety.now()
        let present = Set(outputDevices.map(\.uid))
        let owed = volumeSafety.returnsToUndo.filter { present.contains($0.key) }
        let soon = owed.contains { $0.value.settling.map { now < $0.started + VolumeSafetyState.Settling.longest } ?? false }
        let refusing = owed.contains { $0.key != selectedOutputDevice?.uid && $0.value.refused }
        guard volumeSafety.returnLook == nil, soon || refusing else { return }
        volumeSafety.returnLook = Task { [weak self] in
            try? await Task.sleep(for: .seconds(soon ? VolumeSafetyState.Settling.still + 0.05 : 3))
            guard let self, !Task.isCancelled else { return }
            volumeSafety.returnLook = nil
            lookAtReturns()
            scheduleReturnLook()
        }
    }
}

private extension VolumeSafetyState.ReturnToUndo {
    func adding(_ level: Double) -> Self {
        var entry = self
        if !entry.appLevels.contains(level) { entry.appLevels.append(level) }
        return entry
    }
}
