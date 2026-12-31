import CoreAudio
import Foundation

// E39 S5: the output group in the live transport (design note 5). With `e39.multi-dac` on and a group of more than one
// device, the leader is the reference device (G7), every member opens at the common rate and buffer size (G5), and the
// whole group stops and waits when any member leaves, changes rate, or the Mac sleeps. Control plane only, main actor:
// nothing here runs in an audio callback, allocates for one, or changes the realtime graph. With the flag off, or for a
// group of one, `activeOutputGroup` is nil and every path below is a no-op, so E37's keep-playing satellites and
// today's single-device recovery are unchanged. Nothing here arms ANC or MIMO.

enum OutputGroupTransportError: Error, Equatable, LocalizedError {
    /// The common-rate resolver refused the group (no common rate, or a member missing).
    case refused(OutputGroupRateIssue)
    /// A member would not take the common rate.
    case rateNotApplied(device: String, rate: Double, reason: String)

    var errorDescription: String? {
        switch self {
        case .refused(let issue):
            return issue.errorDescription
        case .rateNotApplied(let device, let rate, let reason):
            return "\(device) did not switch to \(OutputSampleRateList.label(rate)), so the output group cannot start. \(reason)"
        }
    }
}

/// E39 G14: the member rates a group build needs set first.
struct OutputGroupRateWrites: Equatable, Sendable {
    let rate: Double
    let deviceIDs: [AudioDeviceID]
}

/// Which group the transport plays. Pure.
enum OutputGroupTransportPlanner {
    /// The published group when it covers every device the routing writes to, otherwise the routing's own group (its
    /// stored `outputGroup`, else the one its wired endpoints imply with `selectedUID` as leader). nil for one device.
    static func group(
        published: OutputGroup?, routing: SpeakerRoutingConfiguration?, selectedUID: String?
    ) -> OutputGroup? {
        let wired = routing?.enabled == true ? routing?.outputEndpoints ?? [] : []
        let wiredUIDs = Set(wired.map(\.deviceUID))
        let candidate: OutputGroup?
        if let published, wiredUIDs.isSubset(of: Set(published.deviceUIDs)) {
            candidate = published
        } else if let routing, routing.enabled {
            candidate = routing.outputGroup.map { OutputSetupDocument.merging(wired, into: $0) }
                ?? OutputGroup.implied(by: wired, leaderCandidates: [selectedUID])
        } else {
            candidate = nil
        }
        guard let candidate, candidate.members.count > 1 else { return nil }
        return candidate
    }
}

extension AudioOutputDevice {
    /// The same device reporting `rate` (after the group set it).
    func runningAt(_ rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: deviceID, uid: uid, name: name, nominalSampleRate: rate,
            availableSampleRateRanges: availableSampleRateRanges, outputChannelCount: outputChannelCount,
            transport: transport, physicalFormats: physicalFormats, clockDomain: clockDomain)
    }
}

extension AudioIOEngine {
    /// The group the transport plays; nil with the flag off or for a single device.
    var activeOutputGroup: OutputGroup? {
        guard FeatureFlags().isEnabled(.multiDAC) else { return nil }
        return OutputGroupTransportPlanner.group(
            published: recovery.publishedOutputGroup, routing: speakerRoutingConfiguration,
            selectedUID: routeConfiguration.selectedOutputUID)
    }

    /// What the Dashboard calls the output: the device's name, or "<clock leader> Group" for a group.
    var outputDisplayName: String? {
        selectedOutputDevice.map { activeOutputGroup == nil ? $0.name : "\($0.name) Group" }
    }

    /// G7: the device the transport references. nil means the selected output.
    var outputGroupReferenceUID: String? { activeOutputGroup?.leaderUID }

    /// The profile controller publishes the document's group (nil clears it). A change while running rebuilds the
    /// session with the shutdown fade; stopped, it is only stored.
    func setOutputGroup(_ group: OutputGroup?) {
        let before = activeOutputGroup
        recovery.setPublishedOutputGroup(group)
        if activeOutputGroup != before { recovery.groupOffsetStop = [:] }
        resyncVolumeAfterGroupChange(from: before)
        guard lifecycle.state == .running, activeOutputGroup != before else { return }
        scheduleSampleRateReconfiguration(countsAsSampleRateChange: false, fadeOut: true, settleDelay: 0.03)
    }

    /// UIDs of group members the last device list does not have (empty without a group).
    func absentGroupMemberUIDs() -> [String] {
        guard let group = activeOutputGroup else { return [] }
        let present = Set(outputDevices.map(\.uid))
        return group.orderedForTransport.map(\.deviceUID).filter { !present.contains($0) }
    }

    /// What recovery shows while a member is missing; nil when none is.
    func outputGroupWaitMessage() -> String? {
        let absent = absentGroupMemberUIDs()
        guard !absent.isEmpty else { return nil }
        // G117: the name it had while it was last here; only a device never seen in this run is named by its identifier.
        let names = absent.map { recovery.groupMemberNames[$0] ?? $0 }
        return "Waiting for \(names.formatted(.list(type: .and))) to return. The whole output group is stopped."
    }

    /// Start refuses, naming the first missing member, instead of playing part of a group.
    func requireOutputGroupPresent() throws {
        guard let uid = absentGroupMemberUIDs().first else { return }
        let error = AudioRouteSelectionError.outputDeviceUnavailable(uid: uid)
        setLastError(error.localizedDescription)
        throw error
    }

    /// True when the group's leader is still there, so losing another member can fade out before the stop.
    var groupLossCanFade: Bool {
        guard let leader = outputGroupReferenceUID else { return false }
        return outputDevices.contains { $0.uid == leader }
    }

    /// G5: at every build (start, Stop/Start, rate change, wake, recovery). Resolves the common rate with the leader's
    /// current rate preferred, sets it on every member that differs (never resampling), applies the user's buffer size
    /// to every other member (the build applies the leader's), and returns the leader as it now runs.
    func prepareOutputGroup(for output: AudioOutputDevice) throws -> AudioOutputDevice {
        guard let group = activeOutputGroup else { return output }
        let rate: Double
        switch OutputGroupRateResolver.resolve(group: group, devices: outputDevices) {
        case .success(let common): rate = common
        case .failure(let issue): throw OutputGroupTransportError.refused(issue)
        }
        let byUID = Dictionary(outputDevices.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        recovery.groupOffsetStop = [:]
        var running: [AudioOutputDevice] = []
        for member in group.orderedForTransport {
            guard let device = byUID[member.deviceUID] else {
                throw OutputGroupTransportError.refused(.deviceUnavailable(member.deviceUID))
            }
            if device.nominalSampleRate != rate {
                // G14: a member that refused off the main actor is not asked (and waited for) a second time here.
                if let refused = recovery.groupRateRefusals.removeValue(forKey: device.deviceID), refused.rate == rate {
                    throw OutputGroupTransportError.rateNotApplied(device: device.name, rate: rate, reason: refused.reason)
                }
                do { try recovery.groupRateController.setNominalRate(rate, deviceID: device.deviceID) } catch {
                    throw OutputGroupTransportError.rateNotApplied(
                        device: device.name, rate: rate, reason: error.localizedDescription)
                }
            }
            running.append(device.runningAt(rate))
            recovery.groupMemberNames[device.uid] = device.name
        }
        var notes: [String] = []
        for follower in running.dropFirst() {
            applyLowLatencyOutputProfile(to: follower)
            applyUserOutputBuffer(to: follower)
            // G13: each follower's applied size, and why it differs, is shown under the leader's.
            if let note = recovery.outputBufferNote {
                notes.append("\(follower.name): \(note)")
            } else if let frames = recovery.outputBufferAppliedFrames {
                notes.append("\(follower.name) uses \(frames) frames.")
            }
        }
        recovery.followerBufferNotes = notes
        return running.first ?? output
    }

    // MARK: G14: member rates off the main actor

    /// The members the next group build would have to set to the common rate, or nil when there is none (no group, every
    /// member there already, a resolver refusal the build reports, or an output another app holds: never fought, E23 S8).
    func pendingOutputGroupRates() -> OutputGroupRateWrites? {
        guard let group = activeOutputGroup, !recovery.userRateChangeInFlight,
              case .success(let rate) = OutputGroupRateResolver.resolve(group: group, devices: outputDevices) else { return nil }
        let members = group.orderedForTransport.compactMap { member in outputDevices.first { $0.uid == member.deviceUID } }
        let differing = members.filter { $0.nominalSampleRate != rate }
        guard !differing.isEmpty, !members.contains(where: { exclusiveHolder(of: $0) != nil }) else { return nil }
        return OutputGroupRateWrites(rate: rate, deviceIDs: differing.map(\.deviceID))
    }

    /// Sets the rates off the main actor (each device can take 3 s), one device after the other on the rate queue, so two
    /// starts never write at once and the synchronous build that follows finds them set. `stillWanted` is asked before
    /// every write: a Stop, Quit or newer build ends the step. A refusal is kept for the build to report. The crossover
    /// gap, if one is active, holds through the wait.
    func setOutputGroupRates(_ writes: OutputGroupRateWrites, stillWanted: @MainActor () -> Bool) async {
        // A measurement or test signal that has the devices keeps them; the build then does as it did before.
        guard let use = try? OutputDeviceUse.shared.beginRateChange(writes.deviceIDs) else { return }
        recovery.groupRateWritesInFlight += 1
        defer {
            recovery.groupRateWritesInFlight -= 1
            use.release()
        }
        // A refusal an earlier start has not read yet stays for a device that is written again (G14).
        recovery.groupRateRefusals = recovery.groupRateRefusals.filter { writes.deviceIDs.contains($0.key) }
        let controller = recovery.groupRateController
        let rate = writes.rate
        for deviceID in writes.deviceIDs {
            guard stillWanted() else { return }
            let refusal: String? = await withCheckedContinuation { done in
                Self.userRateChangeQueue.async {
                    guard (try? controller.nominalRate(deviceID: deviceID)) != rate else { return done.resume(returning: nil) }
                    do {
                        try controller.setNominalRate(rate, deviceID: deviceID)
                        done.resume(returning: nil)
                    } catch {
                        done.resume(returning: error.localizedDescription)
                    }
                }
            }
            if refusal == nil { recovery.groupRateRefusals[deviceID] = nil }
            if let refusal, stillWanted() {
                recovery.groupRateRefusals[deviceID] = (rate, refusal)
                return
            }
        }
    }

    /// Before a start from idle or `failed` (`ProductController`). Returns false when a Stop, Quit, a task that took the
    /// device or a start that got there first overtook the wait: the caller then starts nothing. A silent processing-off
    /// start that got there first is not such a start: the caller goes on and resumes it.
    func prepareOutputGroupRatesForNextStartOffMain() async -> Bool {
        guard lifecycle.state == .idle || lifecycle.state == .failed, activeOutputGroup != nil else { return true }
        _ = try? refreshOutputDevices()
        guard let writes = pendingOutputGroupRates() else { return true }
        let stops = transport.userStops
        let takes = transport.processingOffTakeGeneration
        let generation = recoveryGeneration
        let startedFrom = lifecycle.state
        let notOvertaken: @MainActor () -> Bool = {
            self.transport.userStops == stops && self.transport.processingOffTakeGeneration == takes
                && self.recoveryGeneration == generation && !Task.isCancelled
        }
        let stillWanted: @MainActor () -> Bool = { self.lifecycle.state == startedFrom && notOvertaken() }
        await setOutputGroupRates(writes, stillWanted: stillWanted)
        guard stillWanted() || (notOvertaken() && processingOffHoldBuilt) else { return false }
        _ = try? refreshOutputDevices()
        return true
    }

    /// Clears a `failed` engine inside a start. A member's refused rate, noted by the step above for this same start,
    /// survives it, so the build reports it without writing to the device again on the main actor (G14).
    func stopFailedBeforeStart() {
        let refusals = recovery.groupRateRefusals
        stop(cause: .stop)
        recovery.groupRateRefusals = refusals
    }

    /// After `monitorSampleRate` on the leader: a rate change on any other member rebuilds the group too.
    func monitorOutputGroupMembers() throws {
        guard let group = activeOutputGroup else { return }
        let byUID = Dictionary(outputDevices.map { ($0.uid, $0.deviceID) }, uniquingKeysWith: { first, _ in first })
        try eventMonitor.monitorMemberSampleRates(
            of: group.orderedForTransport.dropFirst().compactMap { byUID[$0.deviceUID] })
    }
}

// E39 S7: the shared-clock gate for Quiet Zone and live MIMO (design note 7, Q4). Read-only; never arms anything.
extension AudioIOEngine {
    /// The named reason live ANC and MIMO treatment are refused on the active output group, or nil (flag off, one
    /// device, or every member on the leader's clock or in E37 BYPASS).
    var outputGroupClockRefusal: String? {
        guard let group = activeOutputGroup else { return nil }
        let bypass = Set(
            (nChannelTransportSession?.satelliteOutput?.latencySnapshot().satellites ?? [])
                .filter { $0.followerState == N60_CLOCK_STATE_BYPASS }.map(\.uid))
        let facts = group.deviceUIDs.map { uid -> OutputGroupClockFacts in
            let device = outputDevices.first { $0.uid == uid }
            return OutputGroupClockFacts(
                uid: uid, name: device?.name ?? uid, clockDomain: device?.clockDomain ?? 0,
                satelliteBypass: bypass.contains(uid))
        }
        guard let reason = OutputGroupClockGate.refusal(group: group, facts: facts) else { return nil }
        // BYPASS is measured on a running satellite (60 s settle), so it is unknown while audio is stopped.
        return lifecycle.state == .running
            ? reason : reason + " If they share a clock, start audio and wait for the shared-clock lock."
    }
}
