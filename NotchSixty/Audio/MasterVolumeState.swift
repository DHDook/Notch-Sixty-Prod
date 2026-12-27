import Foundation

/// E23 S4 part 4 (G20): the master volume of `AudioIOEngine`: level and mute, what the selected output can do, the
/// media-key step and the output whose stored volume was last restored. Fields are `private(set)`; they change only
/// through these methods, called from `AudioIOEngine+MasterVolume.swift`, the output selection and the key-step setter.
///
/// Main actor only. The render path never reads it; the engine publishes the resulting gain through the graph.
/// E39 S8: a handover the device did not take, in dB of its own volume.
struct FailedHandover: Equatable, Codable, Sendable {
    /// What it read before the first try: the level the app volume was playing over.
    var baselineDB: Double
    /// What it read after the last try.
    var readDB: Double
    /// What was asked of it.
    var goalDB: Double
}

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
    /// Devices a group covered that have not taken its level onto their own controls yet, with the level and Mute owed.
    /// For this run of the app.
    @ObservationIgnored private(set) var owedGroupVolume: [String: MasterVolumeConfiguration] = [:]
    /// The last try to hand each owed device the level that did not work, so a retry never takes it off twice.
    @ObservationIgnored private(set) var failedHandovers: [String: FailedHandover] = [:]
    func setFailedHandover(_ value: FailedHandover?, for uid: String) { failedHandovers[uid] = value }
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
    /// E30 S5: the maximum level, the crash gate and the volume each Playback System remembers.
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
            for uid in old.subtracting(uids) { owedGroupVolume[uid] = configuration }
        }
        if groupVolumeUIDs != uids { groupVolumeUIDs = uids }
        guard let uids else { groupMutedUIDs = []; groupUnmutePending = []; return }
        for uid in uids { setOwedGroupVolume(nil, for: uid) }
    }
    func setOwedGroupVolume(_ value: MasterVolumeConfiguration?, for uid: String) {
        owedGroupVolume[uid] = value
        if value == nil { failedHandovers[uid] = nil }
    }
    /// The group is gone: every member it covered now owes `value`.
    func endGroupVolume(owing value: MasterVolumeConfiguration) {
        for uid in groupVolumeUIDs ?? [] { owedGroupVolume[uid] = value }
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
