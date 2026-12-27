import CoreAudio
import Foundation

// E39 S6i (G112): an output group stops when one of its devices is lost (E39 S5). The others are still there, and macOS may
// play other apps to one of them without the crossover its drivers need. Those devices are muted for as long as recovery
// waits, with the mute, the records and the crash recovery of a setup change (`AudioIOEngine+CrossoverGapSilence.swift`).
//
//   - It begins when recovery starts with a member missing, or finds one missing later (after sleep), and it also takes in
//     a device that comes back while another one is still away.
//   - It ends when the group plays again, and on Stop, Quit, a failure or another app's exclusive hold. While the returned
//     group is still being built, with its retries, the mute stays.
//   - A setup change that stops the wait takes the mute over and ends it itself.
//   - Each device is muted once. A user who unmutes it outside the app keeps it so, and the message then warns instead.
//   - A device that cannot be muted is named with the same warning.
//
// Control plane, main actor; nothing here runs on an audio callback. Without a group nothing here does anything.
extension AudioIOEngine {
    /// A member is missing, or (G118) every member is here and the group waits for its program source.
    private var waitsForGroupMember: Bool {
        guard lifecycle.state == .recoveringOutput else { return false }
        if !absentGroupMemberUIDs().isEmpty { return true }
        guard activeOutputGroup != nil, let output = selectedOutputDevice,
              case .waitForSource = programFoldBuildDecision(for: output) else { return false }
        return true
    }

    /// Before the teardown that follows the loss, so the session mutes the devices after its fade.
    func beginGroupWait() {
        guard recovery.groupWait == nil, waitsForGroupMember, !crossoverFedDeviceUIDs.isEmpty else { return }
        recovery.groupWait = (treated: [], message: nil)
    }

    /// Mutes each device of the crossover that is here and was not tried yet. Called after the teardown, at each look for
    /// the lost device and at each change of the device list.
    func holdGroupWaitMutes() {
        guard waitsForGroupMember else { return }
        beginGroupWait()
        guard var wait = recovery.groupWait else { return }
        let fed = crossoverFedDeviceUIDs
        let here = outputDevices.filter { fed.contains($0.uid) && exclusiveHolder(of: $0) == nil }
        let new = here.filter { !wait.treated.contains($0.deviceID) && !isMutedForCrossoverGap($0.uid) }
        if !new.isEmpty { beginCrossoverGap(Set(new.map(\.uid))) }
        wait.treated.formUnion(here.map(\.deviceID))
        recovery.groupWait = wait
    }

    /// What the user reads while a member is missing; nil when none is.
    func groupWaitStatus() -> String? { outputGroupWaitMessage().map(withGroupMuteText) }

    /// Adds which devices are muted, and which could not be. Also for a group that is back and waits for its source.
    func withGroupMuteText(_ waiting: String) -> String {
        guard recovery.groupWait != nil else { return waiting }
        let fed = crossoverFedDeviceUIDs
        var silent: [String] = [], open: [String] = []
        // One whose crossover was edited away meanwhile is still muted, and still named.
        for device in outputDevices where fed.contains(device.uid) || isMutedForCrossoverGap(device.uid) {
            let now = try? masterVolumeController.inspect(deviceID: device.deviceID)
            if now.map(Self.isSilent) == true { silent.append(device.name) } else { open.append(device.name) }
        }
        var message = waiting
        if !silent.isEmpty {
            message += " \(silent.formatted(.list(type: .and))) \(silent.count == 1 ? "is" : "are") muted until then, because "
                + "other apps would play there without the crossover. Stop ends the mute."
        }
        if !open.isEmpty {
            message += " Other apps can play to \(open.formatted(.list(type: .and))) without the crossover."
                + " Turn the amplifier down or pause them."
        }
        recovery.groupWait?.message = message
        return message
    }

    /// `setLifecycle` calls this for each new state: every way out of the wait except a session that runs, which ends it
    /// once it does, and a setup change, which owns the mute from its stop on.
    func endGroupWaitIfLeft(for state: AudioLifecycleState) {
        guard let wait = recovery.groupWait, state != .recoveringOutput, state != .running else { return }
        recovery.groupWait = nil
        if let message = wait.message, lastErrorDescription == message { setLastError(nil) }
        guard !recovery.crossoverGap.owned else { return }
        let failed = state == .failed ? lastErrorDescription : nil
        let restored = endCrossoverGap()
        if let failed, restored, let warning = crossoverExposureWarning { setLastError("\(failed) \(warning)") }
    }
}
