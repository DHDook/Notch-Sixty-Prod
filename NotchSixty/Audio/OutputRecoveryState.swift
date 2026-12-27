import CoreAudio
import Foundation

/// E23 S4 part 4 (G20): the output-recovery and low-latency-profile state of `AudioIOEngine`, in a box so the
/// recovery extension can change it while no other file can write a field. Fields are `private(set)`; they change
/// only through the intent-named methods, which keep the generation and the retry counters consistent.
///
/// Main actor only. Never touched from an audio callback.
@MainActor
@Observable
final class OutputRecoveryState {
    @ObservationIgnored private(set) var reconfigurationWorkItem: DispatchWorkItem?
    @ObservationIgnored private(set) var recoveryWorkItem: DispatchWorkItem?
    /// Bumped whenever a pending recovery must be discarded; a scheduled attempt carries the value it was made under.
    @ObservationIgnored private(set) var recoveryGeneration: UInt64 = 0
    @ObservationIgnored private(set) var recoveryConsecutiveBuildFailures = 0
    @ObservationIgnored private(set) var resumeAfterWake = false
    /// Restore deferred to the rebuild, so the physical output never changes size under a live tap aggregate.
    @ObservationIgnored private(set) var lowLatencyRestorePending = false
    /// E4 S7: the low-latency output profile Quiet Zone requests.
    private(set) var lowLatencyOutputProfileActive = false
    /// The buffer size the profile set on the current output (nil when off or not applied).
    private(set) var lowLatencyOutputBufferFrames: UInt32?
    /// E38 I13: the user's output buffer size, and what the last build applied (with a note when it differs).
    private(set) var outputBufferPreference: OutputBufferPreference = .auto
    private(set) var outputBufferAppliedFrames: UInt32?
    private(set) var outputBufferNote: String?
    /// E39 S8 (G13): each follower of an output group, by name, with the size it took or why it took another.
    var followerBufferNotes: [String] = []
    private(set) var recoveryAttempts: UInt64 = 0
    private(set) var recoverySuccesses: UInt64 = 0
    private(set) var recoveryFailures: UInt64 = 0
    private(set) var sampleRateChangesHandled: UInt64 = 0
    /// E23 S8 (G73): the device mute or volume to put back when the exclusive hold ends.
    @ObservationIgnored private(set) var exclusiveHoldRestores: [String: ExclusiveOutputAccess.ProtectionRestore] = [:]
    /// E39 S6f (G61): devices are muted between two sessions (`AudioIOEngine+CrossoverGapSilence.swift`). `owned`: a change
    /// will start the session again or end the gap itself.
    @ObservationIgnored var crossoverGap = CrossoverGap()
    /// E39 S6i (G112): recovery waits for a lost group member with these devices muted (or tried); nil when it does not.
    @ObservationIgnored var groupWait: (treated: Set<AudioDeviceID>, message: String?)?
    /// E39 S8 (G117): each group member's name as last built, for the message once it is gone.
    @ObservationIgnored var groupMemberNames: [String: String] = [:]
    /// E39 S8 (Q12): the offset statuses of a group start that stopped the group, for its health light until the next start.
    @ObservationIgnored var groupOffsetStop: [String: OutputGroupOffsetStatus] = [:]
    /// E39 S6f (G98): the same records on disk, for those of a setup change; the app sets it, and nothing is kept without it.
    @ObservationIgnored var muteRecords: SetupMuteRecordStore?
    /// G98: records of the last run whose device is still as that run left it, or was not seen yet: each is checked again
    /// right before its first restore (`AudioIOEngine+MuteRecovery.swift`).
    @ObservationIgnored private(set) var uncheckedMutes: [String: SetupMuteRecordStore.Phase] = [:]
    /// G98: Safe Launch waits for the user's choice, and what the last run muted waits with it.
    @ObservationIgnored var mutesWaitForSafeLaunch = false
    /// G98: the generation of the gap that began with the last run's records, until a launch takes it over.
    @ObservationIgnored var lastRunGap: UInt64?
    /// G98: named once more after the first session is built, which clears the last error, if it is still silent.
    @ObservationIgnored var leftMutedUID: String?
    /// E23 G76: the holder-liveness check of the current hold carries this value; every exit from the hold bumps it.
    @ObservationIgnored private(set) var exclusiveHoldWatchGeneration: UInt64 = 0
    /// E40 S3: the rate each device of the current transport was built at, so a rate change made after the build
    /// read the device's format, but before the rate listeners were back, is still acted on.
    @ObservationIgnored private(set) var builtRates: [AudioDeviceID: Double] = [:]
    /// E39 S5: the output group the profile controller published (nil until it does; the engine falls back to the group
    /// its routing implies), and the control that sets each member's nominal rate. Read only through
    /// `AudioIOEngine.activeOutputGroup`, which gates on `e39.multi-dac`.
    @ObservationIgnored private(set) var publishedOutputGroup: OutputGroup?
    @ObservationIgnored var groupRateController: any OutputSampleRateControlling = CoreAudioOutputSampleRateController()
    /// E39 G14: off-main member-rate steps under way (the crossover gap holds), and the refusal the next build reports.
    @ObservationIgnored var groupRateWritesInFlight = 0
    @ObservationIgnored var groupRateRefusals: [AudioDeviceID: (rate: Double, reason: String)] = [:]

    /// E30 S6: a rate the user chose is on its way to the device (`AudioIOEngine.changeOutputDeviceRate`), so a second one waits.
    @ObservationIgnored private(set) var userRateChangeInFlight = false
    /// E30 G31: which background read of the device list after a stopped rate change is the newest.
    @ObservationIgnored var stoppedRateRead = 0
    func setUserRateChangeInFlight(_ inFlight: Bool) { userRateChangeInFlight = inFlight }

    /// Discards every pending reconfiguration and recovery (Stop, quit). Later attempts see a stale generation.
    func cancelAllPending() {
        recoveryGeneration &+= 1
        reconfigurationWorkItem?.cancel()
        recoveryWorkItem?.cancel()
        reconfigurationWorkItem = nil
        recoveryWorkItem = nil
        groupRateRefusals = [:]
    }

    /// Starts a recovery pass and returns the generation its attempts must carry.
    func beginRecoveryGeneration() -> UInt64 {
        recoveryGeneration &+= 1
        recoveryConsecutiveBuildFailures = 0
        return recoveryGeneration
    }

    func cancelReconfiguration() { reconfigurationWorkItem?.cancel() }
    func scheduleReconfiguration(_ item: DispatchWorkItem) { reconfigurationWorkItem = item }
    func finishReconfiguration() { reconfigurationWorkItem = nil }

    func scheduleRecovery(_ item: DispatchWorkItem) {
        recoveryWorkItem?.cancel()
        recoveryWorkItem = item
    }
    func finishRecovery() { recoveryWorkItem = nil }

    func recordRecoveryAttempt() { recoveryAttempts &+= 1 }
    func recordRecoverySuccess() {
        recoverySuccesses &+= 1
        recoveryConsecutiveBuildFailures = 0
    }
    /// Returns the consecutive failure count after this one.
    func recordRecoveryBuildFailure() -> Int {
        recoveryFailures &+= 1
        recoveryConsecutiveBuildFailures += 1
        return recoveryConsecutiveBuildFailures
    }
    func noteBuiltRates(_ rates: [AudioDeviceID: Double]) { builtRates = rates }
    func recordSampleRateChange() { sampleRateChangesHandled &+= 1 }

    func setResumeAfterWake(_ value: Bool) { resumeAfterWake = value }
    func setExclusiveHoldRestore(_ value: ExclusiveOutputAccess.ProtectionRestore?, for uid: String) {
        exclusiveHoldRestores[uid] = value
        // A record that began with a setup change stays on disk through a hold by another app that follows it.
        guard let muteRecords, value?.forSetupChange == true || muteRecords.entries[uid] != nil else { return }
        var stored = value
        stored?.forSetupChange = true
        muteRecords.set(stored.map { .init(restore: $0) }, for: uid)
    }
    /// G98: on disk before the device is changed.
    func willMute(_ record: ExclusiveOutputAccess.ProtectionRestore) {
        var record = record
        record.forSetupChange = true
        muteRecords?.set(.init(restore: record), for: record.uid)
    }
    /// G98: the device of `uid` is about to be put back, or (`false`) refused it.
    func setRestoring(_ restoring: Bool, for uid: String) {
        endMuteChecks(of: uid)
        guard var entry = muteRecords?.entries[uid] else { return }
        entry.phase = restoring ? .restoring : .muted
        muteRecords?.set(entry, for: uid)
    }
    /// G98: takes over what the last run left, once. False when it left nothing.
    func loadMutesFromLastRun() -> Bool {
        var took = false
        for (uid, entry) in muteRecords?.takeLastRun() ?? [:] where exclusiveHoldRestores[uid] == nil {
            exclusiveHoldRestores[uid] = entry.restore
            uncheckedMutes[uid] = entry.phase
            took = true
        }
        return took
    }
    /// A kept record is checked again until its first restore, because Safe Launch can wait for a long time.
    func noteMuteCheck(of uid: String, keeping record: ExclusiveOutputAccess.ProtectionRestore?) {
        if record == nil { endMuteChecks(of: uid) }
        setExclusiveHoldRestore(record, for: uid)
    }
    /// From here on the device's state is this run's own doing.
    func endMuteChecks(of uid: String) { uncheckedMutes[uid] = nil }
    /// Invalidates any liveness check already scheduled and returns the value the next one must carry.
    func advanceExclusiveHoldWatch() -> UInt64 {
        exclusiveHoldWatchGeneration &+= 1
        return exclusiveHoldWatchGeneration
    }
    func setLowLatencyRestorePending(_ value: Bool) { lowLatencyRestorePending = value }
    func setLowLatencyOutputProfileActive(_ value: Bool) { lowLatencyOutputProfileActive = value }
    func setOutputBufferPreference(_ value: OutputBufferPreference) { outputBufferPreference = value }
    func setOutputBufferApplied(frames: UInt32?, note: String?) {
        outputBufferAppliedFrames = frames
        outputBufferNote = note
    }
    func setPublishedOutputGroup(_ value: OutputGroup?) { publishedOutputGroup = value }
    func setLowLatencyOutputBufferFrames(_ value: UInt32?) { lowLatencyOutputBufferFrames = value }
}

extension AudioIOEngine {
    /// Read-forwarders so callers and the UI keep the old names.
    var recoveryGeneration: UInt64 { recovery.recoveryGeneration }
    var recoveryConsecutiveBuildFailures: Int { recovery.recoveryConsecutiveBuildFailures }
    var resumeAfterWake: Bool { recovery.resumeAfterWake }
    var lowLatencyRestorePending: Bool { recovery.lowLatencyRestorePending }
    var lowLatencyOutputProfileActive: Bool { recovery.lowLatencyOutputProfileActive }
    var lowLatencyOutputBufferFrames: UInt32? { recovery.lowLatencyOutputBufferFrames }
    var outputBufferPreference: OutputBufferPreference { recovery.outputBufferPreference }
    var outputBufferAppliedFrames: UInt32? { recovery.outputBufferAppliedFrames }
    var recoveryAttempts: UInt64 { recovery.recoveryAttempts }
    var recoverySuccesses: UInt64 { recovery.recoverySuccesses }
    var recoveryFailures: UInt64 { recovery.recoveryFailures }
    var sampleRateChangesHandled: UInt64 { recovery.sampleRateChangesHandled }
}

/// E39 S6f: the muted gap between two sessions on speakers that need a crossover.
struct CrossoverGap {
    var active = false
    /// A change holds the gap and ends it itself.
    var owned = false
    var generation = UInt64(0)
    /// G94: the crossover-fed devices of the running session, which a change that is already written no longer names.
    var built: Set<String> = []
    /// G94: devices of this gap that refused to go silent, to say so when it ends.
    var exposed: Set<String> = []
    /// G94: the last note about them that was shown, so a failure right after it keeps it.
    var shownNote: String?
    /// G94: the note a failure carried, which the next start that succeeds says again instead of erasing it.
    var carriedNote: String?
}
