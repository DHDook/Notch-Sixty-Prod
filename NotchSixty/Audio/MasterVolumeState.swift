import Foundation

/// E23 S4 part 4 (G20): the master volume of `AudioIOEngine`: level and mute, what the selected output can do, the
/// media-key step and the output whose stored volume was last restored. Fields are `private(set)`; they change only
/// through these methods, called from `AudioIOEngine+MasterVolume.swift`, the output selection and the key-step setter.
///
/// Main actor only. The render path never reads it; the engine publishes the resulting gain through the graph.
@MainActor
@Observable
final class MasterVolumeState {
    private(set) var configuration = MasterVolumeConfiguration()
    private(set) var capabilities = MasterVolumeDeviceCapabilities.softwareOnly
    private(set) var softwareVolumeKeyStep = MasterVolumeKeyStep.fraction(denominator: 16)
    /// Output whose stored software volume has already been restored. A sync for the same output (external change,
    /// device-list refresh) never overwrites the user's current level.
    @ObservationIgnored private(set) var synchronizedOutputUID: String?
    /// E39 S8 (G145): the devices app volume covers; nil while the selected output's own controls apply.
    private(set) var groupVolumeUIDs: Set<String>?
    /// The group the built session plays; nil for a single device.
    @ObservationIgnored private(set) var builtGroupUIDs: Set<String>?
    /// What the groups left on their members' own volumes (G148, G149). Once `connect` has a store it is read from and
    /// written to it each time, so erasing the stored data is not undone by a copy kept here.
    private(set) var memory: GroupVolumeMemory {
        get { memoryStore?.storedGroupVolumeMemory() ?? unstoredMemory }
        set {
            guard newValue != memory else { return }
            if let memoryStore { memoryStore.storeGroupVolumeMemory(newValue) } else { unstoredMemory = newValue }
        }
    }
    @ObservationIgnored private var unstoredMemory = GroupVolumeMemory()
    @ObservationIgnored private var memoryStore: (any GroupVolumePersisting)?
    /// Devices a group covered that have not taken its level onto their own controls yet, with the level and Mute owed.
    var owedGroupVolume: [String: MasterVolumeConfiguration] { memory.owed.mapValues(\.configuration) }
    /// The last try to hand each owed device the level that did not work, so a retry never takes it off twice.
    var failedHandovers: [String: FailedHandover] { memory.failed }
    func setFailedHandover(_ value: FailedHandover?, for uid: String) { memory.failed[uid] = value }
    var turnedDownDevices: [String: TurnedDownDevice] { memory.turnedDown }
    func setTurnedDown(_ value: TurnedDownDevice?, for uid: String) { memory.turnedDown[uid] = value }
    func connect(_ store: any GroupVolumePersisting) {
        if memoryStore == nil { memoryStore = store }
    }
    /// Devices whose own mute the app's Mute stands for, taken off again on unmute.
    @ObservationIgnored private(set) var groupMutedUIDs: Set<String> = []
    /// Those the user has unmuted in the app that have not taken it yet: absent, held or refusing.
    @ObservationIgnored private(set) var groupUnmutePending: Set<String> = []
    func setGroupUnmutePending(_ uids: Set<String>) { groupUnmutePending = uids }
    /// Only a device app volume is playing on keeps a mute the app's Mute stands for.
    func keepGroupMutes(on uids: Set<String>) {
        groupMutedUIDs.formIntersection(uids)
        groupUnmutePending.formIntersection(uids)
    }
    /// E30 S4: the seat level calibration per output and the device volume it is combined with.
    let seatLevel = SeatLevelState()
    /// E30 S5: the maximum level, the full-level warning and the volume each Playback System remembers.
    let volumeSafety = VolumeSafetyState()

    func setConfiguration(_ value: MasterVolumeConfiguration) { configuration = value }
    func setCapabilities(_ value: MasterVolumeDeviceCapabilities) { capabilities = value }
    /// Ignores a step that is not valid, so the stored step is always usable.
    func setSoftwareVolumeKeyStep(_ step: MasterVolumeKeyStep) {
        guard step.isValid else { return }
        softwareVolumeKeyStep = step
    }
    func setSynchronizedOutputUID(_ uid: String?) { synchronizedOutputUID = uid }
    func setGroupVolumeUIDs(_ uids: Set<String>?) {
        // A member that drops out of a group that stays one is owed too.
        if let old = groupVolumeUIDs, let uids {
            for uid in old.subtracting(uids) { owe(configuration, to: uid, from: old) }
        }
        if groupVolumeUIDs != uids { groupVolumeUIDs = uids }
        guard let uids else { groupMutedUIDs = []; groupUnmutePending = []; return }
        for uid in uids { setOwedGroupVolume(nil, for: uid) }
    }
    /// Notes what a member that left is owed, also while its volume cannot be settled yet: a quit must not forget it.
    func owe(_ value: MasterVolumeConfiguration, to uid: String, from group: Set<String>) {
        memory.owed[uid] = OwedGroupVolume(level: value.level, muted: value.muted, group: group)
    }
    /// Changes what a device already owed is owed, or clears it.
    func setOwedGroupVolume(_ value: MasterVolumeConfiguration?, for uid: String) {
        guard let value else {
            memory.owed[uid] = nil
            memory.failed[uid] = nil
            return
        }
        memory.owed[uid]?.level = value.level
        memory.owed[uid]?.muted = value.muted
    }
    /// The group is gone: every member it covered now owes `value`.
    func endGroupVolume(owing value: MasterVolumeConfiguration) {
        if let group = groupVolumeUIDs { for uid in group { owe(value, to: uid, from: group) } }
        setGroupVolumeUIDs(nil)
    }
    func setBuiltGroupUIDs(_ uids: Set<String>?) { builtGroupUIDs = uids }
    func addGroupMutedUID(_ uid: String) { groupMutedUIDs.insert(uid) }
    func removeGroupMutedUID(_ uid: String) {
        groupMutedUIDs.remove(uid)
        groupUnmutePending.remove(uid)
    }
}

extension AudioIOEngine {
    /// Read-forwarders so callers and the UI keep the old names.
    var masterVolumeConfiguration: MasterVolumeConfiguration { masterVolume.configuration }
    var masterVolumeCapabilities: MasterVolumeDeviceCapabilities { masterVolume.capabilities }
    var softwareVolumeKeyStep: MasterVolumeKeyStep { masterVolume.softwareVolumeKeyStep }
    var masterVolumeSynchronizedOutputUID: String? { masterVolume.synchronizedOutputUID }
}
