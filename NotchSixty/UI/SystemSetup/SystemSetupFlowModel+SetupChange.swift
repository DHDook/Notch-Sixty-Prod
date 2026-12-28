import Foundation

// E39 S6g: with `e39.multi-dac` on, Full setup changes the speakers through the one setup-change path (S6f,
// `ProductProfileController.writeSetup`), as one complete change:
//   - choosing an output, a leader or the speakers is a choice; Next on Speakers puts them in use, before a test sound plays;
//   - the setup from before the run is saved in the session before the first write;
//   - Cancel, Close and setting a run aside put that setup back through the same path, with its wiring, trims and delays.
//     The session file goes only when that has worked, so opening the setup again can retry;
//   - playback may have to stop and start again: `isChangingSetup` holds every step until it has.
// Control plane, main actor; no maths and no audio-thread code. It never arms live treatment. With the flag off none of this
// runs.

extension SystemSetupFlowModel {
    /// Every step waits: the setup is being changed, or the run is being left.
    var isChangingSetup: Bool { setupChangeText != nil || isLeaving }

    /// The saved run is being set aside and the new one has not begun: there is nothing to cancel or close yet, and the
    /// window must stay for the message when the earlier settings cannot be put back.
    var isSettingAside: Bool { setupChangeText != nil && !isRunning && !isLeaving }

    /// The device of the Output step. The engine still plays through the earlier one until Next on Speakers.
    var chosenOutputDevice: AudioOutputDevice? {
        guard outputGroupsEnabled, isRunning else { return engine.selectedOutputDevice }
        return engine.outputDevices.first { $0.uid == flow.choices.outputUID }
    }

    func connectedOutput(_ uid: String) throws -> AudioOutputDevice {
        guard let device = engine.outputDevices.first(where: { $0.uid == uid }) else {
            throw AudioRouteSelectionError.outputDeviceUnavailable(uid: uid)
        }
        return device
    }

    /// A stored group is played through its leader, whatever is selected now.
    func startOnGroupLeader(_ choices: inout SystemSetupChoices) {
        guard let group = choices.arrangement?.outputs.group, !group.isSingleDevice,
              let leader = engine.outputDevices.first(where: { $0.uid == group.leaderUID }) else { return }
        choices.outputUID = leader.uid
        choices.sampleRate = leader.nominalSampleRate
    }

    // MARK: Next on Speakers

    /// Next on Speakers: the step is left only when the speakers are in use.
    func applySpeakersAndContinue(confirmed: HighPassLowering? = nil) {
        attempt {
            noteCrossoverChoices()
            let waiting = parkedRun.flatMap { Self.sameSpeakers($0.choices, flow.choices) ? $0 : nil }
            try applySpeakers(confirmed: confirmed) { [self] reason in
                if let reason { return message = reason }
                if let waiting { return takeUp(waiting) }
                parkedRun = nil  // measured with other speakers
                attempt { try advance() }
            }
        }
    }

    // MARK: A run that waits for a device (G108)

    private static func sameSpeakers(_ a: SystemSetupChoices, _ b: SystemSetupChoices) -> Bool {
        // The levels and delays of a pair are the run's results, not a choice of speakers.
        func chosen(_ choices: SystemSetupChoices) -> SystemArrangement? {
            var arrangement = choices.arrangement
            arrangement?.stereoAlignment = nil
            return arrangement
        }
        return a.outputUID == b.outputUID && chosen(a) == chosen(b) && a.topology == b.topology
            && a.crossoverHz == b.crossoverHz && a.crossoverSlope == b.crossoverSlope && a.crossoverPhase == b.crossoverPhase
    }

    /// A device the run plays on is not connected.
    private func waitsForDevice(_ choices: SystemSetupChoices) -> Bool {
        let group = choices.arrangement?.outputs.group
        let uids = group.map { $0.isSingleDevice ? [] : $0.deviceUIDs } ?? []
        return !Set(uids + [choices.outputUID].compactMap { $0 }).isSubset(of: engine.outputDevices.map(\.uid))
    }

    /// The speakers of the waiting run are in use again: it goes on where it was, with its measurements and its trial.
    private func takeUp(_ waiting: SystemSetupFlow) {
        var run = waiting
        if let snapshot = flow.snapshot { run.rebase(on: snapshot) }
        run.choices.confirmedLowering = flow.choices.confirmedLowering
        run.choices.arrangement = flow.choices.arrangement  // with the levels in use now
        if let device = chosenOutputDevice {
            run.outputConfigurationChanged(outputUID: device.uid, sampleRate: device.nominalSampleRate)
        }
        parkedRun = nil
        flow = run
        message = nil
        restoreKeptMeasurements()
        finishResume()
        persistSession()
    }

    /// The user confirmed the question about the tweeter's high-pass (G87), a low-pass (G116) or the crossover that stays behind (G114).
    func confirmLowering() {
        let confirmed = askedLowering
        pendingLowering = nil
        askedLowering = nil
        guard let confirmed, flow.phase == .running, flow.step == .topology, !isChangingSetup else { return }
        applySpeakersAndContinue(confirmed: confirmed)
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch SpeakerSetupRefusal.highPassLowered(let lowering) where !lowering.removesFilter {
            message = nil
            askedLowering = lowering
            pendingLowering = lowering
        } catch let refusal as SystemSetupRefusal {
            message = refusal.reason
        } catch {
            message = error.localizedDescription
        }
    }

    /// "Change the sound" starts past Speakers, with the speakers the measurements were taken with.
    func applySpeakersForShortcut(then open: @escaping () throws -> Void) throws {
        try applySpeakers { [self] reason in
            if let reason { message = reason } else { attempt(open) }
        }
    }

    /// Puts the chosen speakers in use. Throws when nothing was changed; else `done` gets nil, or why the earlier speakers
    /// are in use again. `done` is not called when the run was cancelled or closed meanwhile.
    private func applySpeakers(confirmed: HighPassLowering? = nil, then done: @escaping (String?) -> Void) throws {
        try requireOwnSystem()
        guard let change = try speakersChange() else { return done(nil) }
        speakersPending = true  // until the change is in use: a later step must not open after a refusal
        if let question = change.droppedCrossover, question != confirmed {
            throw SpeakerSetupRefusal.highPassLowered(question)
        }
        var confirmed = confirmed
        if confirmed?.kind.isCrossover == true {
            if change.droppedCrossover == nil { confirmed = nil }  // nothing is left behind any more
        } else if let confirmed {
            // The answer is for the drop that was shown; another one by now is asked again.
            do { try profiles.requireHighPassKept(by: change.target.routing.value ?? nil, consent: .ask) } catch
                SpeakerSetupRefusal.highPassLowered(let now) where now == confirmed {}
        }
        let earlier = earlierSetup
        let answered = flow.choices.confirmedLowering
        // Without a question this time the earlier answer stays: a resume from the settings before the run needs it. It
        // counts only for the very same question.
        flow.choices.confirmedLowering = confirmed ?? answered
        // Until the change is accepted the choices stay as made, so a waiting run still knows its speakers (G108).
        let chosen = flow.choices.arrangement
        flow.choices.arrangement = change.arrangement
        earlierSetup?.notePlayed(.capture(engine: engine, profiles: profiles))
        do { try saveBeforeFirstWrite() } catch {
            earlierSetup = earlier
            flow.choices.confirmedLowering = answered
            flow.choices.arrangement = chosen
            throw error
        }
        // The crossover answer says nothing about a high-pass or a low-pass: those are still refused.
        let lowers = confirmed.map { !$0.kind.isCrossover } ?? false
        let run = runRevision
        let failed = { [self] in
            earlierSetup = earlier
            flow.choices.confirmedLowering = answered
            flow.choices.arrangement = chosen
            persistSession()
        }
        let text = "Applying the speakers."
        let ended: (SpeakerSetupCommitResult) -> Void = { [self] result in
            var reason: String?
            switch result.outcome {
            case .committed:
                if change.endsTrial { clearGroupTrial(keepsCorrection: change.keepsCorrection) }
                settingsBeforeAlignment = nil  // of the speakers before these
                speakersPending = false
            case .refused(let why), .rolledBack(let why), .stopped(let why):
                reason = why
                if result.notRestored.isEmpty { earlierSetup = earlier }
            }
            guard run == runRevision else { return }
            if reason != nil { flow.choices.arrangement = chosen }
            persistSession()
            done(reason)
            if reason == nil, let note = change.resetNote { message = note }  // after the next step has opened
        }
        // E36 G67: with the Mac kept silent, speakers on another output move the Mac behind the holding tap.
        let output = change.target.selectedOutputUID.value ?? nil
        guard SilentOutputChange.isNeeded(to: output, engine: engine) else {
            let write: SpeakerSetupWrite
            do { write = try profiles.writeSetup(change.target, lowersHighPass: lowers) } catch {
                failed()
                throw error
            }
            return finish(write, text: text, then: ended)
        }
        // What `writeSetup` would ask about is asked now, while the question can still be shown.
        if !lowers {
            do { try profiles.requireHighPassKept(by: change.target.routing.value ?? nil, consent: .ask) } catch {
                failed()
                throw error
            }
        }
        writeBehindHold(change.target, lowersHighPass: lowers, to: output, text: text, run: run) { [self] result in
            switch result {
            case .success(let committed): ended(committed)
            case .failure(let error):
                guard run == runRevision else { return }  // cancelled or closed meanwhile: that puts things back
                failed()
                done(error.localizedDescription)
            }
        }
    }

    /// E36 G67: one setup change made behind the holding tap. `setupChangeTask` stands for it from the start, so nothing
    /// else is applied meanwhile and Cancel waits; a Cancel or Close that came first leaves it unwritten.
    private func writeBehindHold(
        _ target: SpeakerSetupState, intent: SpeakerSetupPlanner.Intent = .change, storing: SpeakerSetupState? = nil,
        records: PlaybackSystemState? = nil, lowersHighPass: Bool = false, to output: String?, text: String, run: Int,
        then done: @escaping (Result<SpeakerSetupCommitResult, Error>) -> Void
    ) {
        setupChangeText = text
        setupChangeTask = Task {
            let result: Result<SpeakerSetupCommitResult, Error>
            do {
                result = .success(try await SilentOutputChange.perform(to: output, engine: engine, change: {
                    guard run == runRevision else { throw CancellationError() }
                    return try profiles.writeSetup(
                        target, intent: intent, lowersHighPass: lowersHighPass, storing: storing, records: records)
                }, then: { await profiles.finishSetup($0) }))
            } catch { result = .failure(error) }
            setupChangeText = nil
            setupChangeTask = nil
            done(result)
        }
    }

    /// The setup from before the run must be on disk before anything is written: a run that ends without Cancel can then
    /// still put it back, or go on with the crossover it chose.
    func saveBeforeFirstWrite() throws {
        noteCrossoverChoices()
        let earlier = earlierSetup
        earlierSetup?.inEffect = false
        do { try saveSession() } catch {
            earlierSetup = earlier
            throw SystemSetupApplyError(
                "Your progress could not be saved, so nothing was changed: \(error.localizedDescription)")
        }
    }

    private struct SpeakersChange {
        var target: SpeakerSetupState
        /// The chosen speakers with the levels they get.
        var arrangement: SystemArrangement
        /// A group was joined, left or written anew, so a trial on the old speakers ends with this change.
        var endsTrial: Bool
        var keepsCorrection: Bool
        var droppedCrossover: HighPassLowering?
        var resetNote: String?
    }

    /// The chosen speakers as a setup value. Nothing is written.
    private func speakersChange() throws -> SpeakersChange? {
        guard var arrangement = flow.choices.arrangement, let base = flow.snapshot else { return nil }
        guard let device = chosenOutputDevice else {
            throw SystemSetupApplyError(
                "The chosen output device is not connected. Connect it, or choose another one on the Output step.")
        }
        let group: OutputGroup? = arrangement.outputs.group.isSingleDevice ? nil : arrangement.outputs.group
        if group == nil, arrangement.outputs.deviceUID != device.uid {  // an older arrangement can name another device
            arrangement = SystemSetupArrangementPlanner.arrangement(
                deviceUID: device.uid, detectedChannelCount: detectedChannelCount,
                channelsInUse: min(arrangement.outputs.channelsInUse, max(detectedChannelCount, 2)),
                choices: speakerChoices, keeping: arrangement, group: nil)
        }
        let liveGroup = SpeakerSetupState.capture(engine: engine, profiles: profiles).group.value ?? nil
        var speakers = try SpeakerSetupTargets.speakers(
            arrangement, base: base, topologyPreset: topologyPreset, chosenOutput: device.uid, earlier: earlierSetup?.setup,
            played: earlierSetup?.played ?? [], engine: engine, profiles: profiles)
        var target = speakers.target
        if group == nil, let profile = target.outputDeviceProfile.value ?? nil, let trimmed = puttingBackByEarTrims(profile) {
            target.outputDeviceProfile = .captured(trimmed)
        }
        // G199: the pair's trims too; the levels kept from what plays are the earlier ones after a Close.
        if group == nil, (target.outputDeviceProfile.value ?? nil) == nil, (target.routing.value ?? nil)?.enabled != true,
           let trimmed = puttingBackByEarPairTrims(speakers.arrangement) {
            speakers.arrangement = trimmed
            target.arrangement = .captured(trimmed)
            if var feeds = target.stereoAlignment.value ?? nil, let trims = trimmed.stereoAlignment {
                (feeds.left.trimDB, feeds.right.trimDB) = (trims.left.trimDB, trims.right.trimDB)
                target.stereoAlignment = .captured(feeds)
            }
        }
        // E38 S53: and the drivers of a group or an active crossover, for the same reason.
        // G140: a crossover left behind in an earlier run. Only the flag's setup moves the wiring between devices.
        let forgotten = outputGroupsEnabled ? speakers.earlierCrossover : nil
        if let routing = target.routing.value ?? nil,
           let trimmed = puttingBackByEarRoutingTrims(routing, layout: speakers.arrangement.layout) {
            target.routing = .captured(trimmed)
        }
        let routing = target.routing.value ?? nil

        let before = Set(liveGroup?.deviceUIDs ?? [])
        let after = Set(group?.deviceUIDs ?? [])
        guard !before.isEmpty || !after.isEmpty else {
            return SpeakersChange(
                target: target, arrangement: speakers.arrangement, endsTrial: false, keepsCorrection: true,
                droppedCrossover: speakers.droppedCrossover ?? forgotten, resetNote: speakers.resetNote)
        }
        // E39 S6b: a correction stays when it was made for the same devices and lanes, without the bass step's grids.
        let fits = roomOnlyInstall.map { room in
            guard let routing else { return false }
            // The correction counts the layout's lanes, the LFE included (S6c, G23).
            let lanes = routing.playedLayout(profile: target.outputDeviceProfile.value ?? nil).roles.count
            return lanes == room.programLaneCount && SpeakerSetupState.subLaneCount(routing) == room.subwooferCount
        } ?? true
        let keeps = flow.choices.correctionApplied && before == after && fits
        if keeps, bassLanePlan != nil, let room = roomOnlyInstall {
            target.roomCorrection = .captured(RoomCorrectionConfiguration(enabled: true, lanes: room))
            target.roomCorrectionCalibration = .captured(nil)
        } else if !keeps, bassLanePlan != nil || roomOnlyInstall != nil || flow.choices.correctionApplied {
            target.roomCorrection = .captured(base.roomCorrection)
            target.roomCorrectionCalibration = .captured(base.roomCorrectionCalibration)
        }
        return SpeakersChange(
            target: target, arrangement: speakers.arrangement, endsTrial: true, keepsCorrection: keeps,
            droppedCrossover: speakers.droppedCrossover ?? forgotten, resetNote: speakers.resetNote)
    }

    /// Ends a setup change: at once, or after playback has started again.
    private func finish(
        _ write: SpeakerSetupWrite, text: String, then done: @escaping (SpeakerSetupCommitResult) -> Void
    ) {
        if let result = profiles.finishSetupIfNothingToStart(write) { return done(result) }
        setupChangeText = text
        setupChangeTask = Task {
            let result = await profiles.finishSetup(write)
            setupChangeText = nil
            setupChangeTask = nil
            done(result)
        }
    }

    // MARK: Putting the earlier setup back

    private enum PutBack {
        /// The earlier settings are in place; the text is something the user should still know.
        case done(String?)
        case failed(String)
    }

    /// Puts the setup from before a run back, with every part tried.
    private func putBack(
        _ snapshot: PlaybackSystemState, _ before: SystemSetupEarlierSetup?, then done: @escaping (PutBack) -> Void
    ) {
        if let restoreOverride { return done(restoreOverride(snapshot).map(PutBack.failed) ?? .done(nil)) }
        if before?.inEffect == true { return done(.done(nil)) }
        forgetTrialValues(keepsCorrection: false)
        if let startingSystem, profiles.selectedSystemProfileID != startingSystem.id {
            return done(storeEarlierSettings(snapshot, for: startingSystem, before: before).map(PutBack.failed) ?? .done(nil))
        }
        let live = SpeakerSetupState.capture(engine: engine, profiles: profiles)
        var note: String?
        var target: SpeakerSetupState
        if let before { target = before.setup } else { (target, note) = Self.earlierSetup(from: snapshot, live: live) }
        // A correction that only plays must not be stored by a setup that did not touch it.
        if target.roomCorrection == live.roomCorrection, target.roomCorrectionCalibration == live.roomCorrectionCalibration {
            target.roomCorrection = .notCaptured
            target.roomCorrectionCalibration = .notCaptured
        }
        let text = "Putting your earlier settings back."
        func failed(_ error: Error) {
            done(.failed("Restoring the previous settings failed: \(error.localizedDescription) " + Self.keptForRetry))
        }
        let ended: (SpeakerSetupCommitResult) -> Void = { [self] result in
            if !result.notRestored.isEmpty {
                // A missing part keeps audio off until the system is loaded again; setup is refused meanwhile.
                return done(.failed("Not everything could be put back: \(result.notRestored.joined(separator: ", ")). "
                    + (profiles.storedCrossoverBlock == nil ? Self.keptForRetry : Self.keptForRetryAfterLoading)))
            }
            switch result.outcome {
            case .committed: done(.done(note))
            case .stopped(let reason): done(.done("Playback could not start again: \(reason)"))
            case .refused(let reason), .rolledBack(let reason):
                done(.failed("Restoring the previous settings failed: \(reason) " + Self.keptForRetry))
            }
        }
        // E36 G67: with the Mac kept silent, Cancel takes the Mac's output back behind the holding tap too.
        let output = target.selectedOutputUID.value ?? nil
        guard SilentOutputChange.isNeeded(to: output, engine: engine) else {
            do {
                let write = try profiles.writeSetup(target, intent: .restore, storing: before?.stored, records: snapshot)
                finish(write, text: text, then: ended)
            } catch { failed(error) }
            return
        }
        writeBehindHold(
            target, intent: .restore, storing: before?.stored, records: snapshot, to: output, text: text, run: runRevision
        ) { result in
            switch result {
            case .success(let result): ended(result)
            case .failure(let error): failed(error)
            }
        }
    }

    private static let keptForRetry = "This setup was kept: try again now, or open Set Up My System later and cancel it."
    private static let keptForRetryAfterLoading = "Audio stays off until this has worked. This setup was kept: try again"
        + " now, or load the Playback System again on the Speakers & Room page, then open Set Up My System and cancel it."

    /// "Try again" in the alert (G107). A missing part refuses every setup change, so the Playback System is loaded first.
    func retryRestore() {
        guard let retry = restoreRetry, !isLeaving else { return }
        // An older run that is being set aside: the new one begins in this window, so nothing is being left.
        let settingAside = !isRunning && flow.snapshot == nil
        if settingAside { setupChangeText = "Putting your earlier settings back." } else { isLeaving = true }
        restoreRetry = nil
        restoreFailure = nil
        Task {
            try? await Task.sleep(for: .milliseconds(250))  // the alert closes first, or a second one would not open
            var refused: String?
            if outputGroupsEnabled, profiles.storedCrossoverBlock != nil,
               startingSystem == nil || startingSystem?.id == profiles.selectedSystemProfileID {
                refused = await loadStoredCrossoverForRetry()
            }
            if settingAside { setupChangeText = nil }  // only now: loading can wait for the holding tap (E36 G67)
            if let refused { return left(.failed("\(refused) " + Self.keptForRetryAfterLoading), retry: retry) }
            isLeaving = false
            retry()
        }
    }

    /// E36 G67: the stored system may be saved for another output, so a Mac kept silent moves behind the holding tap.
    private func loadStoredCrossoverForRetry() async -> String? {
        do {
            return try await SilentOutputChange.perform(
                to: profiles.outputASwitchWouldSelect(profiles.selectedSystemProfile?.state), engine: engine
            ) { profiles.loadStoredCrossoverAgain() }
        } catch { return error.localizedDescription }
    }

    /// G43: a session saved before S6g does not know the wiring it started with, so the wiring stays as it is now and
    /// everything else goes back. The bass switch and the profile belong to a wiring that stays.
    private static func earlierSetup(
        from snapshot: PlaybackSystemState, live: SpeakerSetupState
    ) -> (SpeakerSetupState, note: String?) {
        var target = SpeakerSetupState()
        let routing = live.routing.value ?? nil
        let group = live.group.value ?? nil
        target.routing = live.routing
        target.group = live.group
        target.selectedOutputUID = live.selectedOutputUID
        target.associatedOutputUID = live.associatedOutputUID
        target.roomCorrection = .captured(snapshot.roomCorrection)
        target.roomCorrectionCalibration = .captured(snapshot.roomCorrectionCalibration)
        var bass = snapshot.bassManagement
        if let routing, routing.enabled {
            bass.enabled = SpeakerSetupState.subLaneCount(routing) > 0
        } else {
            target.outputDeviceProfile = .captured(snapshot.outputDeviceProfile)
        }
        target.bass = .captured(bass)
        if group == snapshot.storedOutputGroup {
            target.arrangement = .captured(snapshot.systemArrangement)
            if let arrangement = snapshot.systemArrangement, let compiled = try? SystemArrangementCompiler.compile(
                arrangement, preserving: snapshot.outputDeviceProfile, allowsOutputGroups: true).get() {
                target.stereoAlignment = .captured(compiled.stereoAlignment)
            } else {
                target.stereoAlignment = .captured(nil)
            }
        }
        let changedWiring = group != nil || snapshot.storedOutputGroup != nil || routing != snapshot.speakerRouting
        return (target, changedWiring ? "Wiring was left as it is now, because this setup was saved by an earlier version of"
            + " Notch Sixty. Check the Speakers page before you play." : nil)
    }

    /// Waits for a change that is still starting playback, then goes on. At once when there is none.
    private func whenSettled(_ work: @escaping () -> Void) {
        guard let pending = setupChangeTask else { return work() }
        Task {
            await pending.value
            work()
        }
    }

    /// Cancel. What Close keeps is noted first: a Cancel that fails, or is cut off, can then be continued like a closed run.
    func cancelAsSetupChange() {
        guard !isLeaving else { return }
        endRun()
        endComparison()
        guard flow.phase == .running, let snapshot = flow.snapshot else { return }
        keepForResume()
        persistSession()
        isLeaving = true
        whenSettled { [self] in cancelRun(snapshot, earlierSetup) }
    }

    private func cancelRun(_ snapshot: PlaybackSystemState, _ before: SystemSetupEarlierSetup?) {
        isLeaving = true
        putBack(snapshot, before) { [self] outcome in
            if case .done = outcome {
                sessions.delete(key: sessionKey)
                discardKeptMeasurements()
            }
            _ = try? flow.cancel()
            left(outcome) { [weak self] in self?.cancelRun(snapshot, before) }
        }
    }

    /// "Close and continue later": the same, and the session stays.
    func closeAsSetupChange() {
        guard !isLeaving, let snapshot = flow.snapshot else { return }
        endRun()
        selectedSystemWatch = nil
        endComparison()
        keepForResume()
        persistSession()
        isLeaving = true
        whenSettled { [self] in closeRun(snapshot) }
    }

    private func closeRun(_ snapshot: PlaybackSystemState) {
        isLeaving = true
        putBack(snapshot, earlierSetup) { [self] outcome in
            if case .done = outcome {
                earlierSetup = SystemSetupEarlierSetup(
                    setup: earlierSetup?.setup ?? SpeakerSetupState(), stored: earlierSetup?.stored, inEffect: true,
                    played: earlierSetup?.played)
                persistSession()
            }
            left(outcome) { [weak self] in self?.closeRun(snapshot) }
        }
    }

    private func left(_ outcome: PutBack, retry: @escaping () -> Void) {
        switch outcome {
        case .done(let note):
            earlierSettingsAreBack = note != nil
            restoreFailure = note
        case .failed(let reason):
            restoreRetry = retry
            restoreFailure = reason
        }
        isLeaving = false
    }

    /// A saved unfinished run of the other preset is set aside the way Cancel does it, then `start` begins the new run. When
    /// its settings cannot be put back no run is started: it would replace the only record of them.
    func setAsideAsSetupChange(then start: @escaping (String?) -> Void) {
        guard let session = sessions.load(key: sessionKey), session.flow.phase == .running,
              let snapshot = session.flow.snapshot else { return start(nil) }
        flow = SystemSetupFlow()
        let run = runRevision
        let key = sessionKey
        putBack(snapshot, earlierSetup(of: session)) { [self] outcome in
            switch outcome {
            case .failed(let reason):
                restoreRetry = { [weak self] in self?.setAsideAsSetupChange(then: start) }
                restoreFailure = reason
            case .done(let note):
                sessions.delete(key: key)
                discardKeptMeasurements()
                guard run == runRevision else { return }
                start(note ?? "Your unfinished \(session.flow.preset == .simple ? "simple" : "full") setup was set aside.")
            }
        }
    }

    // MARK: Resume

    /// The setup a run starts from, with nothing written yet.
    func captureEarlierSetup() -> SystemSetupEarlierSetup {
        SystemSetupEarlierSetup(
            setup: .capture(engine: engine, profiles: profiles),
            stored: (profiles.selectedSystemProfile?.state).map(SpeakerSetupState.init(stored:)), inEffect: true)
    }

    /// What a saved session puts back. One saved before S6g and closed has put its settings back already.
    private func earlierSetup(of session: SystemSetupSession) -> SystemSetupEarlierSetup? {
        if let before = session.before { return before }
        guard let snapshot = session.flow.snapshot else { return nil }
        let now = profiles.captureSystemState()
        let same = now.systemArrangement == snapshot.systemArrangement && now.bassManagement == snapshot.bassManagement
            && now.outputDeviceProfile == snapshot.outputDeviceProfile && now.roomCorrection == snapshot.roomCorrection
            && now.speakerRouting == snapshot.speakerRouting
        return same ? SystemSetupEarlierSetup(setup: SpeakerSetupState(), inEffect: true) : nil
    }

    /// Continues a saved run with the output and speakers it chose (G32). A run past Speakers whose speakers are not in use
    /// puts them in use first; when that is refused it goes back to the Speakers step.
    func resumeAsSetupChange(_ session: SystemSetupSession) {
        var saved = session.flow
        earlierSetup = earlierSetup(of: session)
        let settingsWereBack = earlierSetup?.inEffect == true
        if settingsWereBack {
            // The system may have been changed since; Cancel returns to it as it is now.
            let played = earlierSetup?.played
            earlierSetup = captureEarlierSetup()
            earlierSetup?.played = played
            saved.rebase(on: profiles.captureSystemState())
        }
        parkedRun = session.parked
        if let waiting = session.parked, Self.sameSpeakers(waiting.choices, saved.choices), !waitsForDevice(waiting.choices) {
            // Its devices are back: the run goes on where it was before it had to wait.
            let snapshot = saved.snapshot
            saved = waiting
            if let snapshot { saved.rebase(on: snapshot) }
            parkedRun = nil
        }
        if saved.choices.outputUID == nil { saved.choices.outputUID = engine.selectedOutputDevice?.uid }
        let device = engine.outputDevices.first { $0.uid == saved.choices.outputUID }
        if let device { saved.outputConfigurationChanged(outputUID: device.uid, sampleRate: device.nominalSampleRate) }
        resumeSpeakerChoices(&saved, device: device)
        flow = saved
        yieldByEarTrimsToLaterEdits(since: session.flow.snapshot)
        let pastSpeakers = flow.step.index > SystemSetupStep.topology.index
        guard pastSpeakers, settingsWereBack || flow.choices.keptMeasurements == true || !speakersAreInUse else {
            speakersPending = !pastSpeakers && flow.completed.contains(.topology)
            if pastSpeakers, flow.choices.crossoverHz == nil {  // an older session: what plays is what it chose
                let playing = SystemSetupTopologyPreset.current(from: profiles.captureSystemState())
                if playing.topology != .stereo {
                    (topologyPreset.crossoverHz, topologyPreset.slope, topologyPreset.phase) =
                        (playing.crossoverHz, playing.slope, playing.phase)
                }
                noteCrossoverChoices()
            }
            restoreKeptMeasurements()
            return finishResume()
        }
        noteTrialToReapply()
        let goBack: (String, Bool) -> Void = { [self] reason, asks in
            if asks {  // one answer is missing: Next asks, and the run goes on
                noteCrossoverChoices()
                parkedRun = flow
                flow.resumeAtSpeakers(note: "\(reason) Your measurements are kept: press Next to answer and go on where you"
                    + " were.")
            } else if !waitsForDevice(flow.choices) {
                flow.resumeAtSpeakers(note: reason)  // the measurements were taken with speakers that cannot be used now
            } else {  // G108: the speakers are only not there now, so the run waits for them
                noteCrossoverChoices()
                parkedRun = flow
                flow.resumeAtSpeakers(note: "\(reason) Your measurements are kept: when the device is connected, press"
                    + " Next to go on where you were.")
            }
            flow.choices.keptMeasurements = nil
            flow.choices.trialToReapply = nil
            speakersPending = true
            finishResume()
            persistSession()
        }
        do {
            try applySpeakers(confirmed: flow.choices.confirmedLowering) { [self] reason in
                if let reason { return goBack(reason, false) }
                restoreKeptMeasurements()
                finishResume()
            }
        } catch SpeakerSetupRefusal.highPassLowered(let lowering) where !lowering.removesFilter {
            goBack(lowering.message, true)
        } catch { goBack(error.localizedDescription, false) }
    }

    /// False after a Cancel that was cut off, or when the system was changed behind the run.
    private var speakersAreInUse: Bool {
        guard let arrangement = flow.choices.arrangement else { return true }
        let live = SpeakerSetupState.capture(engine: engine, profiles: profiles)
        let leader = arrangement.outputs.group.isSingleDevice ? flow.choices.outputUID : arrangement.outputs.group.leaderUID
        guard (live.arrangement.value ?? nil) == arrangement, (live.selectedOutputUID.value ?? nil) == leader else { return false }
        guard flow.choices.crossoverHz != nil, let bass = live.bass.value, bass.enabled else { return true }
        var chosen = bass
        topologyPreset.writeCrossover(to: &chosen)
        return chosen == bass
    }
}
