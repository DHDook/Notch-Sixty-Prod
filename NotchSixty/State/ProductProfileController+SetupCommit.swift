import Foundation

// E39 S6f: the one way a speaker setup changes (design note, items 3 and 4). `commit` asks `SpeakerSetupPlanner`, stops
// playback when the plan says so, writes the engine once through `applySystemEngineState` (one published graph), saves the
// profile file once, and starts playback again. The file is the commit point: a change that fails before it, or whose
// start fails after it, is undone completely, so the end state is the whole earlier or the whole new setup. When a part of
// the earlier setup cannot be put back, playback stays stopped and the result names the part.
//
// Control plane, main actor; nothing here runs on an audio callback. It never arms live treatment: a stop drops the arm of
// live ANC and live MIMO as Stop does, and nothing here sets it again. A snapshot restore uses it with every flag off (G93);
// changes of the group itself are behind `e39.multi-dac`.

struct SpeakerSetupCommitResult: Equatable {
    enum Outcome: Equatable {
        case committed
        /// Nothing was changed.
        case refused(String)
        /// It was tried and undone; the earlier setup is in place.
        case rolledBack(String)
        /// Playback is stopped and something is not as asked; `notRestored` names what could not be put back.
        case stopped(String)
    }

    var outcome: Outcome
    /// It was playing before and is not now.
    var processingWasStopped = false
    var droppedLiveTreatment = false
    var notRestored: [String] = []
    /// Devices of the setup that are not connected (a restore only).
    var unavailableDevices: [String] = []
}

extension SpeakerSetupCommitResult {
    /// Why the setup is not as asked, or nil.
    var failure: String? {
        switch outcome {
        case .refused(let reason), .rolledBack(let reason), .stopped(let reason): return reason
        case .committed:
            return notRestored.isEmpty ? nil : "These settings could not be put back: \(notRestored.joined(separator: ", "))."
        }
    }
}

/// The last change a page made, for every page that shows the setup.
struct SetupChangeStatus: Equatable {
    var revision = 0
    /// Why the setup is not the one that was asked for, when that came out after playback had to start again.
    var failure: String?
}

struct SetupChangeFailedError: LocalizedError, Equatable {
    var reason: String
    var errorDescription: String? { reason }
}

/// The earlier setup could not be put back completely.
struct SetupPartsNotRestoredError: LocalizedError, Equatable {
    var reason: String
    var parts: [String]
    var errorDescription: String? {
        "\(reason) These settings could not be put back: \(parts.joined(separator: ", ")). Check them before you play."
    }
}

/// A change that has been written but not started again yet. `finishSetup` ends it, always.
@MainActor
struct SpeakerSetupWrite {
    fileprivate struct Earlier {
        var systemID: UUID?
        var engineState: PlaybackSystemState
        var stored: PlaybackSystemState
        var selectedOutputUID: String?
        var routing: SpeakerRoutingConfiguration?
        /// Only when the change writes the content too (a snapshot restore).
        var content: ContentPresetState?
        /// G106: the corners the high-passes were compared with.
        var noted: ProductProfileController.NotedHighPasses
    }

    fileprivate var earlier: Earlier
    /// An undo: what cannot be put back is named, and nothing goes back to the setup it undoes.
    fileprivate var bestEffort: Bool
    fileprivate var wasPlaying = false
    fileprivate var wasHeldSilent = false
    fileprivate var stopped = false
    fileprivate var droppedLiveTreatment = false
    fileprivate var userStops = 0
    /// The gain as written, to see whether the user changed it while playback started again.
    fileprivate var writtenGain = DSPGainConfiguration()
    /// The stored system as written, to see what a page stored in it meanwhile (G88).
    fileprivate var writtenState: PlaybackSystemState?
    fileprivate var unavailableDevices: [String] = []
    /// Why the write was undone, or nil when the change is in the engine and in the file.
    fileprivate(set) var failure: Error?
    /// A failure of the write is thrown by the caller (a snapshot restore), so it is not also shown as this controller's.
    fileprivate var callerThrowsFailure = false
    fileprivate(set) var notRestored: [String] = []

    /// A part of the engine is not as it must be, so nothing plays. (A file that could not be written does not stop playback.)
    fileprivate var mustStayStopped: Bool { !missingParts.isEmpty }
    fileprivate var missingParts: [String] { notRestored.filter { $0 != Self.fileStep } }
    fileprivate static let fileStep = "saved Playback System"
}

extension AudioIOEngine {
    /// Tests record the setter order here and make a step fail; it does nothing in a release build.
    func observeSetupWrite(_ step: String) throws {
        #if DEBUG
        try transport.setupWriteObserverForTesting?(step)
        #endif
    }

    /// A setup change owns the setup until playback has started again: an edit in between would be lost in a rollback, or
    /// would change what is about to start.
    func requireNoSetupChange() throws {
        if transport.setupChangeRunning { throw SpeakerSetupRefusal.changeRunning }
    }

    /// The routing step of a setup change: live on a running session (which keeps its outputs and sub lanes, or the plan
    /// would have stopped it), else stored. The rule is asked with the bass switch the change ends with, because a switch
    /// that goes off is set after the routing.
    func setSetupRouting(_ routing: SpeakerRoutingConfiguration?, bassOn: Bool) throws {
        if transportSessionBuilt { return try replaceSpeakerRoutingConfiguration(routing) }
        if let routing, routing.enabled {
            try routing.requireActivation(
                bassOn: bassOn, headphoneProfileOn: headphoneDeviceProfileConfiguration?.enabled == true,
                legacyRoutingOn: multiOutputRoutingConfiguration?.enabled == true)
        }
        restoreSpeakerRoutingConfiguration(routing)
    }
}

extension PlaybackSystemState {
    /// The stored output group (the arrangement's, else the routing's), or nil for a single device.
    var storedOutputGroup: OutputGroup? {
        guard let group = systemArrangement?.outputs.group ?? activeSpeakerRouting?.outputGroup,
              !group.isSingleDevice else { return nil }
        return group
    }
}

extension ProductProfileController {
    private static var setupChangesEnabled: Bool { FeatureFlags().isEnabled(.multiDAC) }

    // MARK: Commit

    /// Changes the speaker setup to `to`. Parts `to` did not capture stay as they are. With `.restore` (undo, Cancel) every
    /// part is tried and the ones that could not be put back are named instead of undoing the rest. `lowersHighPass`: the
    /// user confirmed a `SpeakerSetupRefusal.highPassLowered` (G87).
    @discardableResult
    func commit(
        _ to: SpeakerSetupState, intent: SpeakerSetupPlanner.Intent = .change, lowersHighPass: Bool = false
    ) async -> SpeakerSetupCommitResult {
        do { return await finishSetup(try writeSetup(to, intent: intent, lowersHighPass: lowersHighPass)) } catch {
            reportSetupFailure(error)
            return SpeakerSetupCommitResult(outcome: .refused(error.localizedDescription))
        }
    }

    /// The change of a page that edits in place (E39 S6h): checked and written at once, so a refusal is thrown with nothing
    /// changed. When playback has to start again, that ends in `setupChangeTask`; `setupChangeStatus` then says that the
    /// pages must read the setup again, and why when the earlier setup was put back.
    func changeSetup(
        _ to: SpeakerSetupState, intent: SpeakerSetupPlanner.Intent = .change, lowersHighPass: Bool = false
    ) throws {
        let previous = engine.speakerRoutingConfiguration
        let write = try writeSetup(to, intent: intent, lowersHighPass: lowersHighPass)
        let noteRemoval = { [self] in
            if lowersHighPass { noteCrossoverRemoval(from: previous, to: engine.speakerRoutingConfiguration) }
        }
        if let result = finishSetupIfNothingToStart(write) {
            setupChangeStatus = SetupChangeStatus(revision: setupChangeStatus.revision + 1)
            if let failure = result.failure { throw SetupChangeFailedError(reason: failure) }
            noteRemoval()
            return
        }
        setupChangeTask = Task {
            let result = await finishSetup(write)
            setupChangeTask = nil
            if result.failure == nil { noteRemoval() }
            setupChangeStatus = SetupChangeStatus(revision: setupChangeStatus.revision + 1, failure: result.failure)
        }
    }

    /// What is true now, for the planner.
    var setupFacts: SpeakerSetupFacts {
        var facts = SpeakerSetupFacts()
        facts.playback = engine.processingOffHoldBuilt ? .heldSilent : engine.transportActive ? .running : .idle
        facts.devices = engine.outputDevices
        facts.liveANC = engine.activeQuietZoneRuntimeTarget.active
        facts.liveMIMO = engine.mimoGraphTreatment.isArmed
        facts.changeRunning = engine.transport.setupChangeRunning || engine.transport.outputSwitchInProgress
        facts.legacyRoutingOn = engine.multiOutputRoutingConfiguration?.enabled == true
        facts.headphoneProfileOn = engine.headphoneDeviceProfileConfiguration?.enabled == true
        facts.takesLiveSpeakerTrims = engine.takesLiveSpeakerTrims(from: engine.outputDeviceProfileConfiguration)
        return facts
    }

    /// The first half of `commit`: checks, stops when needed, writes the engine and the file. Throws only when nothing was
    /// changed. A write that failed has been undone and carries its `failure`. The caller must call `finishSetup`.
    /// `storing`: what the file gets instead of `to`, when the two were different before the change that is undone.
    /// `records` (G109): the state whose correction strength and calibration record are stored with it.
    func writeSetup(
        _ to: SpeakerSetupState, intent: SpeakerSetupPlanner.Intent = .change, lowersHighPass: Bool = false,
        storing own: SpeakerSetupState? = nil, records: PlaybackSystemState? = nil
    ) throws -> SpeakerSetupWrite {
        var stored = try requireSetupChangePossible()
        let from = SpeakerSetupState.capture(engine: engine, profiles: self)
        let to = givingGroupAnArrangement(to, from: from)
        var facts = setupFacts
        facts.highPassLoweringConfirmed = lowersHighPass
        facts.highPassReferences = selectedHighPassReferences
        let plan = try SpeakerSetupPlanner.plan(from: from, to: to, facts: facts, intent: intent).get()
        let target = plan.target
        // Another correction ends a strength change that still designs, so the strength from before it stays (E30 G43).
        if target.roomCorrection != from.roomCorrection { stored.correctionStrength = settledCorrectionStrength }
        // Only what the change touches is written, so a part another page owns can never be reset on the way.
        // E36 S14 (G84): the old routing's driver settings go with its crossover mode (the planner drops that).
        let dropsOldDriverSettings = intent != .restore && !facts.legacyRoutingOn
            && SpeakerSetupPlanner.savesSpeakerSetup(from: from, target: target)
        func merge(into state: inout PlaybackSystemState, _ asked: SpeakerSetupState?) {
            if dropsOldDriverSettings { state.speakerDriverProcessing = nil }
            if intent == .restore, let drivers = target.driverProcessing.value ?? nil {
                state.speakerDriverProcessing = drivers
            }
            if target.arrangement != from.arrangement || asked?.arrangement.isCaptured == true {
                state.systemArrangement = target.arrangement.value ?? nil
            }
            if target.routing != from.routing { state.speakerRouting = target.routing.value ?? nil }
            if let bass = target.bass.value, target.bass != from.bass || asked?.bass.isCaptured == true {
                state.bassManagement = bass
            }
            if target.outputDeviceProfile != from.outputDeviceProfile || asked?.outputDeviceProfile.isCaptured == true {
                state.outputDeviceProfile = target.outputDeviceProfile.value ?? nil
            }
            // E10 G12: the correction and its summary stay a pair; one that only plays is not stored by another change.
            let writesRoom = target.roomCorrection != from.roomCorrection || asked?.roomCorrection.isCaptured == true
                || target.roomCorrectionCalibration != from.roomCorrectionCalibration
                || asked?.roomCorrectionCalibration.isCaptured == true
            if writesRoom, let room = target.roomCorrection.value { state.roomCorrection = room }
            if writesRoom {
                state.roomCorrectionCalibration = target.roomCorrectionCalibration.value ?? nil
            }
            state.associatedOutputUID = target.associatedOutputUID.value ?? nil
        }
        var next = captureSystemState()
        merge(into: &next, nil)
        // Noted first, so that the corners go to the file in the same write (G106); a write that fails puts them back.
        let noted = notedHighPasses
        noteHighPasses(from: from.routing.value ?? nil, to: target.routing.value ?? nil, references: noted.corners,
                       consent: intent == .restore ? .goingBack : lowersHighPass ? .confirmed : .ask)
        let written = try write(
            plan, engineState: next, content: nil, stored: stored, bestEffort: intent == .restore, noted: noted
        ) { live in
            var state = stored
            if let records { state.takeSetupRecords(from: records) }
            if let own {
                state.takeSetup(from: own)
                return state
            }
            merge(into: &state, to)
            if [stored, live].contains(where: Self.usesRouting) { Self.copyWiring(from: live, to: &state) }
            return state
        }
        if written.failure == nil {
            if target.roomCorrection != from.roomCorrection, let room = target.roomCorrection.value { noteCorrectionPut(room) }
        }
        return written
    }

    /// A configuration snapshot restore as one setup change (G36, G79): its setup parts go through the plan, and its other
    /// settings and content are part of the same write, so a refusal of any of them undoes all of it. What the selected
    /// system stores afterwards is what a restore stored before: the wiring, and with a group the arrangement and leader.
    func writeSnapshot(content: ContentPresetState, system: PlaybackSystemState) throws -> SpeakerSetupWrite {
        var stored = try requireSetupChangePossible()
        // What a failed start goes back to: the strength of the correction that plays now, not one that still designs.
        stored.correctionStrength = settledCorrectionStrength
        let from = SpeakerSetupState.capture(engine: engine, profiles: self)
        var to = SpeakerSetupState()
        to.arrangement = .captured(system.systemArrangement)
        to.routing = .captured(system.activeSpeakerRouting)
        to.bass = .captured(system.bassManagement)
        to.outputDeviceProfile = .captured(system.outputDeviceProfile)
        to.roomCorrection = .captured(system.roomCorrection)
        // Flag off, a stored group is not in use: the restore leaves it, and the selected output, as they are.
        let group = Self.setupChangesEnabled ? system.storedOutputGroup : nil
        if Self.setupChangesEnabled { to.group = .captured(group) }
        to.selectedOutputUID = .captured(group?.leaderUID ?? engine.routeConfiguration.selectedOutputUID)
        let plan = try SpeakerSetupPlanner.plan(from: from, to: to, facts: setupFacts, intent: .restore).get()
        let keepsGroup = Self.setupChangesEnabled && (system.storedOutputGroup != nil || stored.storedOutputGroup != nil)
        let writesArrangement = Self.restoreWritesArrangement(of: system, over: stored)
            && system.systemArrangement != stored.systemArrangement
        var written = try write(plan, engineState: system, content: content, stored: stored, bestEffort: false) { live in
            var state = stored
            if live.outputRouting?.enabled != true { state.speakerRouting = system.speakerRouting }
            if [stored, live].contains(where: Self.usesRouting) { Self.copyWiring(from: live, to: &state) }
            state.correctionStrength = system.correctionStrength
            if keepsGroup { state.associatedOutputUID = live.associatedOutputUID }
            if writesArrangement {
                state.systemArrangement = system.systemArrangement
                Self.copyWiring(from: live, to: &state)
            }
            // The group's alignment and joint bass belong together (G57), and so do a correction and its strength (E30 G41).
            let hasCorrection = system.roomCorrection.filter != nil || system.roomCorrection.lanes != nil
            let settingsMoved = writesArrangement || system.correctionStrength != stored.correctionStrength
            if keepsGroup || (hasCorrection && settingsMoved) {
                state.roomCorrection = system.roomCorrection
                state.roomCorrectionCalibration = system.roomCorrectionCalibration
            }
            return state
        }
        written.callerThrowsFailure = written.failure != nil
        if written.failure == nil { noteCorrectionPut(system.roomCorrection) }
        return written
    }

    /// E30 G44: a restore or an undo put `correction` in place, so what still designs for the earlier one installs nothing.
    private func noteCorrectionPut(_ correction: RoomCorrectionConfiguration) {
        if let id = selectedSystemProfileID { correctionRestores[id, default: 0] += 1 }
        if !correction.enabled { roomCorrectionOffCount += 1 }
    }

    /// Without a stored group a restore brings the arrangement (E30 G41); a group only while groups are in use.
    private static func restoreWritesArrangement(of system: PlaybackSystemState, over stored: PlaybackSystemState) -> Bool {
        setupChangesEnabled || (system.storedOutputGroup == nil && stored.storedOutputGroup == nil)
    }

    /// E10 S11: the arrangement the selected system has after `system` is restored.
    func arrangementAfterRestoring(_ system: PlaybackSystemState) -> SystemArrangement? {
        guard let stored = selectedSystemProfile?.state else { return nil }
        return Self.restoreWritesArrangement(of: system, over: stored) ? system.systemArrangement : stored.systemArrangement
    }

    private static func usesRouting(_ state: PlaybackSystemState) -> Bool {
        state.outputRouting?.enabled == true || state.speakerRouting?.enabled == true
    }

    /// E39 S6d (G66): with a routing in use the wiring parts must fit together, or the next launch drops the system.
    private static func copyWiring(from live: PlaybackSystemState, to state: inout PlaybackSystemState) {
        state.outputRouting = live.outputRouting
        state.bassManagement = live.bassManagement
        state.speakerRouting = live.speakerRouting
        state.outputDeviceProfile = live.outputDeviceProfile
        state.headphoneDeviceProfile = live.headphoneDeviceProfile
        state.speakerDriverProcessing = live.speakerDriverProcessing
    }

    private func requireSetupChangePossible() throws -> PlaybackSystemState {
        try engine.requireNoSetupChange()
        if engine.transport.outputSwitchInProgress { throw SpeakerSetupRefusal.changeRunning }  // E36 S10
        // E30 G45: with processing stopped too, or the change is built for a rate the output is about to leave.
        if engine.recovery.userRateChangeInFlight { throw OutputSampleRateError.rateChanging }
        guard let stored = selectedSystemProfile?.state else { throw ProductProfileError.selectedSystemProfileRequired }
        if let block = storedCrossoverBlock { throw block }
        return stored
    }

    /// A group is stored in the arrangement, else in the routing. Plain stereo has neither, so it gets the arrangement it
    /// already plays, with the group in it; otherwise the group would be gone at the next launch.
    private func givingGroupAnArrangement(_ to: SpeakerSetupState, from: SpeakerSetupState) -> SpeakerSetupState {
        let target = to.overlaid(on: from)
        guard let group = to.group.value ?? nil, !group.isSingleDevice, (target.arrangement.value ?? nil) == nil,
              (target.routing.value ?? nil) == nil else { return to }
        var state = captureSystemState()
        if let bass = target.bass.value { state.bassManagement = bass }
        state.outputDeviceProfile = target.outputDeviceProfile.value ?? nil
        state.associatedOutputUID = group.leaderUID
        guard var arrangement = SystemArrangementMigration.derive(from: state) else { return to }
        arrangement.outputs = SystemOutputs(group: group)
        var result = to
        result.arrangement = .captured(arrangement)
        // The arrangement only carries the group; what plays now stays.
        if !result.routing.isCaptured { result.routing = target.routing }
        if !result.bass.isCaptured { result.bass = target.bass }
        if !result.outputDeviceProfile.isCaptured { result.outputDeviceProfile = target.outputDeviceProfile }
        return result
    }

    // MARK: Write

    private func write(
        _ plan: SpeakerSetupPlan, engineState: PlaybackSystemState, content: ContentPresetState?,
        stored: PlaybackSystemState, bestEffort: Bool, noted: NotedHighPasses? = nil, storing: (PlaybackSystemState) -> PlaybackSystemState
    ) throws -> SpeakerSetupWrite {
        let earlier = SpeakerSetupWrite.Earlier(
            systemID: selectedSystemProfileID, engineState: captureSystemState(), stored: stored,
            selectedOutputUID: engine.routeConfiguration.selectedOutputUID, routing: engine.speakerRoutingConfiguration,
            content: content == nil ? nil : captureContentState(), noted: noted ?? notedHighPasses)
        var write = SpeakerSetupWrite(earlier: earlier, bestEffort: bestEffort)
        write.unavailableDevices = plan.unavailableDevices
        write.wasHeldSilent = engine.processingOffHoldBuilt
        write.wasPlaying = !write.wasHeldSilent && engine.transportActive && engine.lifecycleState != .failed
        write.userStops = engine.transport.userStops
        engine.transport.setupChangeRunning = true
        if plan.playback == .stopFirst {
            // Fades out as Stop does. The hold's own teardown keeps processing off for the user.
            write.droppedLiveTreatment = plan.dropsLiveTreatment
            engine.stopForSetupChange(cause: write.wasHeldSilent ? .reconfiguration : .stop)
            write.stopped = true
        }
        do {
            // One published graph for the whole change. A failure in here is undone in the same batch, so it is never heard.
            let refused = try engine.batchingGraphPublishes { () throws -> [String] in
                do {
                    var refused: [String] = []
                    do { try selectSetupOutput(plan.target.selectedOutputUID.value ?? nil) } catch {
                        guard bestEffort else { throw error }
                        refused.append("output device")
                    }
                    refused += try applySystemEngineState(engineState, bestEffort: bestEffort, setupChange: true)
                    if let content { try applyContentState(content) }
                    return refused
                } catch {
                    write.notRestored = putBackEngine(earlier)
                    throw error
                }
            }
            write.notRestored = refused
            let state = storing(captureSystemState())
            do {
                try storeSelectedSystemState(
                    state, keepOnFailure: bestEffort,
                    highPassReferencesChanged: selectedSystemProfile?.highPassReferences != earlier.noted.stored)
            } catch {
                guard bestEffort else { throw error }
                write.notRestored.append(SpeakerSetupWrite.fileStep)
            }
            clearError()
        } catch {
            write.failure = error
            putBack(earlier.noted)
            // A failed publish or save comes here with the new setup in the engine; after an undo above this changes nothing.
            write.notRestored = (try? engine.batchingGraphPublishes { putBackEngine(earlier) }) ?? ["speaker setup"]
            putBackRouting(earlier.routing, &write)
        }
        if bestEffort, write.failure == nil { putBackRouting(engineState.speakerRouting, &write) }
        write.writtenGain = engine.gainConfiguration
        write.writtenState = selectedSystemProfile?.state
        if write.mustStayStopped, engine.transportActive {
            engine.stop(cause: write.wasHeldSilent ? .reconfiguration : .stop)
            write.stopped = true
        }
        return write
    }

    private func selectSetupOutput(_ uid: String?) throws {
        guard uid != engine.routeConfiguration.selectedOutputUID else { return }
        try engine.observeSetupWrite("output device")
        // `selectOutput` is refused to everyone else while the change runs.
        engine.transport.setupChangeRunning = false
        defer { engine.transport.setupChangeRunning = true }
        try engine.selectOutput(uid: uid)
        // The engine takes an output only while it is stopped, and says nothing when it does not.
        guard engine.routeConfiguration.selectedOutputUID == uid else {
            throw ProductProfileError.outputChangeRequiresIdle(profile: selectedSystemProfile?.name ?? "")
        }
    }

    /// Every part of the earlier setup, each tried whatever happened to the others. Returns the ones that were refused.
    private func putBackEngine(_ earlier: SpeakerSetupWrite.Earlier) -> [String] {
        var refused: [String] = []
        do { try selectSetupOutput(earlier.selectedOutputUID) } catch { refused.append("output device") }
        refused += (try? applySystemEngineState(earlier.engineState, bestEffort: true, setupChange: true)) ?? ["speaker setup"]
        if let content = earlier.content {
            do { try applyContentState(content) } catch { refused.append("sound preset") }
        }
        return refused
    }

    /// A crossover is never left out of the engine: if the running session refused it, playback stops and it is stored for
    /// the next start, which checks it again.
    private func putBackRouting(_ routing: SpeakerRoutingConfiguration?, _ write: inout SpeakerSetupWrite) {
        guard engine.multiOutputRoutingConfiguration?.enabled != true,
              engine.speakerRoutingConfiguration != routing else { return }
        engine.stopForSetupChange(cause: write.wasHeldSilent ? .reconfiguration : .stop)
        write.stopped = true
        engine.restoreSpeakerRoutingConfiguration(routing)
    }

    // MARK: Finish

    /// The second half of `commit`: playback again when it was playing. A start that fails puts the whole earlier setup back
    /// and starts that; when that fails too, or a part of it is missing, playback stays stopped (Q16).
    @discardableResult
    func finishSetup(_ write: SpeakerSetupWrite) async -> SpeakerSetupCommitResult {
        var write = write
        if let result = finishSetupIfNothingToStart(write) { return result }
        defer {
            engine.transport.setupChangeRunning = false
            engine.endCrossoverGap()  // a start has ended it already; a change that stays stopped ends it here (G61)
            engine.transport.setupChangeEnded?()
        }
        if write.failure == nil { engine.extendCrossoverGap() }  // G94: the outputs only the new setup feeds
        do {
            try await startAfterSetup(write)
            return result(of: write)
        } catch {
            if userStopped(since: write) { return result(of: write) }
            if engine.transportActive { engine.stopForSetupChange(cause: .stop) }
            // The write had already been undone, or it is an undo itself: there is no other setup to go back to.
            guard write.failure == nil, !write.bestEffort else { return result(of: write, startFailure: error) }
            write.failure = error
        }
        let earlier = write.earlier
        let gain = engine.gainConfiguration
        write.notRestored = (try? engine.batchingGraphPublishes { putBackEngine(earlier) }) ?? ["speaker setup"]
        if !keepLoweredGain(gain, written: write.writtenGain) { write.notRestored.append("gain") }
        putBackRouting(earlier.routing, &write)
        putBack(earlier.noted)
        // By id: another system must never get this one's setup. The changes that move the selection are refused meanwhile.
        do { try storeSystemState(keepingEdits(in: earlier.stored, since: write), for: earlier.systemID, keepOnFailure: true) } catch {
            write.notRestored.append(SpeakerSetupWrite.fileStep)
        }
        if selectedSystemProfileID != earlier.systemID { write.notRestored.append("selected Playback System") }
        guard !write.mustStayStopped else { return result(of: write) }
        do {
            try await startAfterSetup(write)
            return result(of: write)
        } catch {
            if userStopped(since: write) { return result(of: write) }
            if engine.transportActive { engine.stop(cause: .stop) }
            return result(of: write, startFailure: error)
        }
    }

    /// Ends the change at once when playback does not have to be started again for it; nil when `finishSetup` must do that.
    func finishSetupIfNothingToStart(_ write: SpeakerSetupWrite) -> SpeakerSetupCommitResult? {
        let startsAgain = write.wasPlaying && write.stopped && !write.mustStayStopped
        guard !startsAgain else { return nil }
        engine.transport.setupChangeRunning = false
        if write.wasHeldSilent, write.stopped, !write.mustStayStopped, let restart = engine.transport.processingOffRestart {
            engine.extendCrossoverGap()  // G94: the silent session starts later; the restart ends the gap
            restart()
        } else if write.stopped {  // a gap this change did not begin belongs to a restart that still loads
            engine.endCrossoverGap()
        }
        engine.transport.setupChangeEnded?()
        return result(of: write)
    }

    /// A gain the user turned down while playback started again stays down after the rollback; nothing gets louder.
    private func keepLoweredGain(_ gain: DSPGainConfiguration, written: DSPGainConfiguration) -> Bool {
        var kept = engine.gainConfiguration
        for part in [\DSPGainConfiguration.inputPreampDB, \.headroomAttenuationDB, \.outputGainDB]
        where gain[keyPath: part] != written[keyPath: part] {
            kept[keyPath: part] = min(kept[keyPath: part], gain[keyPath: part])
        }
        guard kept != engine.gainConfiguration else { return true }
        return (try? engine.replaceGainConfiguration(kept)) != nil
    }

    /// What a page stored in the system while playback started again, and no setup change writes, stays (G88).
    private func keepingEdits(in earlier: PlaybackSystemState, since write: SpeakerSetupWrite) -> PlaybackSystemState {
        guard let written = write.writtenState,
              let now = systemProfiles.first(where: { $0.id == write.earlier.systemID })?.state else { return earlier }
        var state = earlier
        if now.correctionStrength != written.correctionStrength { state.correctionStrength = now.correctionStrength }
        if now.calibrationRecord != written.calibrationRecord { state.calibrationRecord = now.calibrationRecord }
        if now.ambientCompensation != written.ambientCompensation { state.ambientCompensation = now.ambientCompensation }
        if now.activeQuietZone != written.activeQuietZone { state.activeQuietZone = now.activeQuietZone }
        return state
    }

    private func startAfterSetup(_ write: SpeakerSetupWrite) async throws {
        guard !userStopped(since: write) else { return }
        guard selectedSystemProfileID == write.earlier.systemID else { throw SpeakerSetupRefusal.changeRunning }
        try await engine.transport.setupChangeStart?(write.userStops)
    }

    /// G70: a Stop during the change is final.
    private func userStopped(since write: SpeakerSetupWrite) -> Bool { engine.transport.userStops != write.userStops }

    /// Reads the end state and sets the message the pages show.
    private func result(of write: SpeakerSetupWrite, startFailure: Error? = nil) -> SpeakerSetupCommitResult {
        let playing = engine.transportActive && engine.lifecycleState != .failed
        var result = SpeakerSetupCommitResult(
            outcome: .committed, processingWasStopped: write.wasPlaying && !playing,
            droppedLiveTreatment: write.droppedLiveTreatment, notRestored: write.notRestored,
            unavailableDevices: write.unavailableDevices)
        var error = write.failure
        if missingSetupParts != write.missingParts { missingSetupParts = write.missingParts }  // G90: every start asks
        if let startFailure {
            // E36 G56: it should be playing and no rule keeps it stopped, so the driver path falls back to the tap.
            engine.noteSetupLeftStopped(write.wasPlaying && !write.mustStayStopped && write.notRestored.isEmpty)
            error = startFailure
            result.outcome = .stopped(startFailure.localizedDescription)
        } else if let failure = write.failure {
            result.outcome = .rolledBack(failure.localizedDescription)
        }
        if !write.notRestored.isEmpty {
            let named = SetupPartsNotRestoredError(
                reason: error?.localizedDescription ?? "The earlier setup was put back only in part.", parts: write.notRestored)
            if write.mustStayStopped { result.outcome = .stopped(named.localizedDescription) }
            error = named
        }
        let thrown = write.callerThrowsFailure && startFailure == nil && write.notRestored.isEmpty
        if let error, !thrown { reportSetupFailure(error) }  // a refused start has already taken a louder volume back (E30 S5)
        return result
    }

    // MARK: Launch and system switch (G35, G41)

    /// The output a Playback System plays through: a stored group's leader, else the output it remembers.
    func outputToSelect(_ state: PlaybackSystemState) -> String? {
        guard Self.setupChangesEnabled, let group = state.storedOutputGroup else { return state.associatedOutputUID }
        return group.leaderUID
    }

    /// Whether applying `state` plays through another group of devices, which stops playback first.
    func changesOutputGroup(_ state: PlaybackSystemState) -> Bool {
        guard Self.setupChangesEnabled else { return false }
        // The group each would play: a system with no stored group still plays the one its wiring implies (E39 S8).
        return OutputGroupTransportPlanner.group(
            published: state.storedOutputGroup, routing: state.activeSpeakerRouting,
            selectedUID: engine.routeConfiguration.selectedOutputUID) != engine.activeOutputGroup
    }

    /// The rollback of a switch names what it could not put back (flag off: the switch's own error, as before).
    func namingPartsNotRestored(_ parts: [String], after error: Error) -> Error {
        guard Self.setupChangesEnabled, !parts.isEmpty else { return error }
        missingSetupParts = parts  // G90: nothing plays, or starts again after the switch, until a system is applied whole
        return SetupPartsNotRestoredError(reason: error.localizedDescription, parts: parts)
    }

    // MARK: Crossover editor (G77)

    static let reloadOnSpeakersPage = "Loading it would change the output while Notch Sixty keeps your Mac silent, so "
        + "nothing was changed."

    /// While the stored crossover is not loaded the engine holds neutral settings, and an edit that put only a crossover
    /// back would play with the wrong gain, correction and profile. The whole system is loaded first; when it is refused
    /// the edit is too.
    func loadStoredSystemBeforeEdit() throws {
        guard let block = storedCrossoverBlock else { return }
        // E36 G71: an edit cannot wait for the hold, so a load that would change the output of a Mac kept silent is
        // left to the Speakers page's button, which loads behind it. Inside such a change the hold is up already.
        if let hold = engine.transport.macOutputHold, !hold.isHolding || hold.isKeeping,
           SilentOutputChange.isNeeded(
               to: outputASwitchWouldSelect(selectedSystemProfile?.state), engine: engine) {
            throw StoredCrossoverMissingError(
                systemName: block.systemName, restoreFailure: Self.reloadOnSpeakersPage, editRefused: true)
        }
        if let reason = loadStoredCrossoverAgain() {
            throw StoredCrossoverMissingError(systemName: block.systemName, restoreFailure: reason)
        }
    }
}
