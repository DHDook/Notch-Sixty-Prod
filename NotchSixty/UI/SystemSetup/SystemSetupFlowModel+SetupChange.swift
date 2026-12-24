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
            try applySpeakers(confirmed: confirmed) { [self] reason in
                if let reason { message = reason } else { attempt { try advance() } }
            }
        }
    }

    /// The user confirmed the question about the tweeter's high-pass (G87).
    func confirmLowering() {
        let confirmed = askedLowering
        pendingLowering = nil
        askedLowering = nil
        guard let confirmed, flow.phase == .running, flow.step == .topology, !isChangingSetup else { return }
        applySpeakersAndContinue(confirmed: confirmed)
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch SpeakerSetupRefusal.highPassLowered(let lowering) where !lowering.removesHighPass {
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
        if let confirmed {
            // The answer is for the drop that was shown; another one by now is asked again.
            do { try profiles.requireHighPassKept(by: change.target.routing.value ?? nil, consent: .ask) } catch
                SpeakerSetupRefusal.highPassLowered(let now) where now == confirmed {}
        }
        let earlier = earlierSetup
        try saveBeforeFirstWrite()
        let write: SpeakerSetupWrite
        do { write = try profiles.writeSetup(change.target, lowersHighPass: confirmed != nil) } catch {
            earlierSetup = earlier
            persistSession()
            throw error
        }
        let run = runRevision
        finish(write, text: "Applying the speakers.") { [self] result in
            var reason: String?
            switch result.outcome {
            case .committed:
                if change.endsTrial { clearGroupTrial(keepsCorrection: change.keepsCorrection) }
                trialDevices = nil
                speakersPending = false
            case .refused(let why), .rolledBack(let why), .stopped(let why):
                reason = why
                if result.notRestored.isEmpty { earlierSetup = earlier }
            }
            guard run == runRevision else { return }
            persistSession()
            done(reason)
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
        /// A group was joined, left or written anew, so a trial on the old speakers ends with this change.
        var endsTrial: Bool
        var keepsCorrection: Bool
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
            flow.choices.arrangement = arrangement
        }
        let live = SpeakerSetupState.capture(engine: engine, profiles: profiles)
        let liveGroup = live.group.value ?? nil
        let played = [live, earlierSetup?.setup].compactMap { $0 }.map(Self.calibrations)
        if group == nil, liveGroup != nil, arrangement.outputs.channelsInUse == 2 {
            arrangement.stereoAlignment = Self.keeping(played, in: arrangement.stereoAlignment, on: device.uid)
            flow.choices.arrangement = arrangement
        }
        let (compiled, state) = try SystemArrangementApplier.target(
            for: arrangement, base: base, topologyPreset: topologyPreset, allowsOutputGroups: true)
        let leader = group?.leaderUID ?? device.uid

        var target = SpeakerSetupState()
        target.arrangement = .captured(arrangement)
        target.group = .captured(group)
        target.selectedOutputUID = .captured(leader)
        let sameSingleDevice = group == nil && liveGroup == nil && (live.selectedOutputUID.value ?? nil) == leader
        target.associatedOutputUID = sameSingleDevice ? live.associatedOutputUID : .captured(leader)
        target.stereoAlignment = .captured(compiled.stereoAlignment)
        let routing = group == nil
            ? keptRouting(on: leader, live: live.routing.value ?? nil, leavesGroup: liveGroup != nil)
            : Self.keeping(played, in: compiled.speakerRouting)
        target.routing = .captured(routing)
        var bass = state.bassManagement
        var profile = state.outputDeviceProfile
        if group == nil, liveGroup != nil { profile = Self.keeping(played, in: profile) }
        if group == nil, let routing, routing.enabled {
            // A kept crossover plays, not the profile: it decides the bass switch (G39), and the profile must fit it.
            bass.enabled = SpeakerSetupState.subLaneCount(routing) > 0
            profile = [profile, live.outputDeviceProfile.value ?? nil].compactMap { $0 }.first {
                !$0.enabled || (try? $0.validateStructure(bassManagementEnabled: bass.enabled)) != nil
            }
        }
        target.bass = .captured(bass)
        target.outputDeviceProfile = .captured(profile)

        let before = trialDevices ?? Set(liveGroup?.deviceUIDs ?? [])
        let after = Set(group?.deviceUIDs ?? [])
        guard !before.isEmpty || !after.isEmpty else {
            return SpeakersChange(target: target, endsTrial: false, keepsCorrection: true)
        }
        // E39 S6b: a correction stays when it was made for the same devices and lanes, without the bass step's grids.
        let fits = roomOnlyInstall.map { room in
            guard let routing else { return false }
            let mains = Set(routing.speakers.filter { $0.source.kind == .program }.map(\.source.index)).count
            return mains == room.programLaneCount && SpeakerSetupState.subLaneCount(routing) == room.subwooferCount
        } ?? true
        let keeps = flow.choices.correctionApplied && before == after && fits
        if keeps, bassLanePlan != nil, let room = roomOnlyInstall {
            target.roomCorrection = .captured(RoomCorrectionConfiguration(enabled: true, lanes: room))
            target.roomCorrectionCalibration = .captured(nil)
        } else if !keeps, bassLanePlan != nil || roomOnlyInstall != nil || flow.choices.correctionApplied {
            target.roomCorrection = .captured(base.roomCorrection)
            target.roomCorrectionCalibration = .captured(base.roomCorrectionCalibration)
        }
        return SpeakersChange(target: target, endsTrial: true, keepsCorrection: keeps)
    }

    // MARK: Trims that stay

    /// The trim, delay and polarity one speaker or subwoofer plays with, in whichever form its setup holds them.
    private struct PlayedCalibration {
        var source: RoutingSource
        var endpoint: PhysicalOutputEndpoint
        var trimDB = 0.0
        var delayMilliseconds = 0.0
        var polarityInverted = false
    }

    private static func calibrations(of setup: SpeakerSetupState) -> [PlayedCalibration] {
        if let routing = setup.routing.value ?? nil, routing.enabled {
            return routing.speakers.filter { $0.ways.count == 1 }.map { speaker in
                let way = speaker.ways[0]
                return PlayedCalibration(
                    source: speaker.source, endpoint: way.endpoint, trimDB: way.trimDB,
                    delayMilliseconds: way.delayMilliseconds, polarityInverted: way.polarityInverted)
            }
        }
        if let profile = setup.outputDeviceProfile.value ?? nil, profile.enabled {
            let mains = profile.speakerAssignments.compactMap { main -> PlayedCalibration? in
                guard let lane = lane(of: main.role, in: profile) else { return nil }
                let own = main.calibration ?? SemanticSpeakerCalibration()
                return PlayedCalibration(
                    source: RoutingSource(kind: .program, index: lane), endpoint: main.destination, trimDB: own.trimDB,
                    delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted)
            }
            return mains + profile.subwooferAssignments.map { sub in
                let own = sub.calibration ?? PhysicalSubwooferCalibration()
                return PlayedCalibration(
                    source: RoutingSource(kind: .sub, index: Int(sub.index)), endpoint: sub.destination, trimDB: own.gainDB,
                    delayMilliseconds: own.delayMilliseconds, polarityInverted: own.polarityInverted)
            }
        }
        guard let uid = setup.selectedOutputUID.value ?? nil else { return [] }
        let feeds = (setup.stereoAlignment.value ?? nil) ?? StereoBassAlignment()
        return [feeds.left, feeds.right].enumerated().map { lane, feed in
            PlayedCalibration(
                source: RoutingSource(kind: .program, index: lane),
                endpoint: PhysicalOutputEndpoint(deviceUID: uid, channelIndex: UInt32(lane)),
                trimDB: feed.trimDB, delayMilliseconds: feed.delayMs, polarityInverted: feed.polarityInverted)
        }
    }

    private static func lane(of role: OutputProgramRole, in profile: OutputDeviceProfileConfiguration) -> Int? {
        profile.programLayout.roles.filter { $0 != .lowFrequencyEffects }.firstIndex(of: role)
    }

    /// A setup that joins or leaves a group is compiled without trims. A speaker keeps the ones it plays with, else the ones
    /// from before the run, as one device's profile does, so pressing Next never makes an output louder; the Alignment step
    /// replaces them. On another output only a trim that turns it down stays. Nil for a speaker that did not play.
    private static func kept(
        _ played: [[PlayedCalibration]], _ source: RoutingSource, at endpoint: PhysicalOutputEndpoint
    ) -> PlayedCalibration? {
        let own = played.compactMap { $0.first { $0.source == source } }
        if let same = own.first(where: { $0.endpoint == endpoint }) { return same }
        return own.first.map { PlayedCalibration(source: source, endpoint: endpoint, trimDB: min($0.trimDB, 0)) }
    }

    private static func keeping(
        _ played: [[PlayedCalibration]], in compiled: SpeakerRoutingConfiguration?
    ) -> SpeakerRoutingConfiguration? {
        guard var routing = compiled else { return nil }
        for s in routing.speakers.indices where routing.speakers[s].ways.count == 1 {
            let way = routing.speakers[s].ways[0]
            guard let kept = kept(played, routing.speakers[s].source, at: way.endpoint) else { continue }
            routing.speakers[s].ways[0].trimDB = kept.trimDB
            routing.speakers[s].ways[0].delayMilliseconds = kept.delayMilliseconds
            routing.speakers[s].ways[0].polarityInverted = kept.polarityInverted
        }
        return routing
    }

    private static func keeping(
        _ played: [[PlayedCalibration]], in compiled: OutputDeviceProfileConfiguration?
    ) -> OutputDeviceProfileConfiguration? {
        guard var profile = compiled, profile.enabled else { return compiled }
        for i in profile.speakerAssignments.indices {
            let main = profile.speakerAssignments[i]
            guard let lane = lane(of: main.role, in: profile),
                  let kept = kept(played, RoutingSource(kind: .program, index: lane), at: main.destination) else { continue }
            var own = main.calibration ?? SemanticSpeakerCalibration()
            own.trimDB = within(kept.trimDB, SemanticSpeakerCalibration.trimRangeDB)
            own.delayMilliseconds = within(kept.delayMilliseconds, SemanticSpeakerCalibration.delayRangeMilliseconds)
            own.polarityInverted = kept.polarityInverted
            if main.calibration != nil || own != SemanticSpeakerCalibration() { profile.speakerAssignments[i].calibration = own }
        }
        for i in profile.subwooferAssignments.indices {
            let sub = profile.subwooferAssignments[i]
            guard let kept = kept(played, RoutingSource(kind: .sub, index: Int(sub.index)), at: sub.destination) else { continue }
            var own = sub.calibration ?? PhysicalSubwooferCalibration()
            own.gainDB = within(kept.trimDB, PhysicalSubwooferCalibration.gainRangeDB)
            own.delayMilliseconds = within(kept.delayMilliseconds, PhysicalSubwooferCalibration.delayRangeMilliseconds)
            own.polarityInverted = kept.polarityInverted
            if sub.calibration != nil || own != PhysicalSubwooferCalibration() { profile.subwooferAssignments[i].calibration = own }
        }
        return profile
    }

    private static func keeping(
        _ played: [[PlayedCalibration]], in stored: StereoBassAlignment?, on uid: String
    ) -> StereoBassAlignment? {
        var alignment = stored ?? StereoBassAlignment()
        func feed(_ lane: Int) -> SpeakerFeedCalibration? {
            let endpoint = PhysicalOutputEndpoint(deviceUID: uid, channelIndex: UInt32(lane))
            return kept(played, RoutingSource(kind: .program, index: lane), at: endpoint).map {
                SpeakerFeedCalibration(
                    trimDB: within($0.trimDB, SpeakerFeedCalibration.trimRangeDB),
                    delayMs: within($0.delayMilliseconds, SpeakerFeedCalibration.delayRangeMs),
                    polarityInverted: $0.polarityInverted)
            }
        }
        if let left = feed(0) { alignment.left = left }
        if let right = feed(1) { alignment.right = right }
        return stored == nil && alignment.isStandard ? nil : alignment
    }

    private static func within(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// The crossover one device keeps: the one that plays, or, when a group is left, the one from before it. A routing with
    /// an output on another device cannot stay; the setup change then refuses when a driver would lose its filters (G37).
    private func keptRouting(on uid: String, live: SpeakerRoutingConfiguration?, leavesGroup: Bool) -> SpeakerRoutingConfiguration? {
        var candidates = [live]
        if leavesGroup {
            // Without a crossover the group's own routing is only how a group plays; one device does not need it.
            let hasCrossover = live?.speakers.contains { $0.ways.count > 1 } == true
            candidates = [earlierSetup?.setup.routing.value ?? nil, hasCrossover ? live : nil]
        }
        let kept = candidates.compactMap { $0 }.first { routing in
            let outputs = routing.speakers.flatMap { $0.ways.map(\.endpoint) } + routing.matrix.map(\.output)
            return !routing.enabled || outputs.allSatisfy { $0.deviceUID == uid }
        }
        guard var kept else { return nil }
        if kept.outputGroup != nil { kept.outputGroup = nil }
        return kept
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
        settingsBeforeAlignment = nil
        trialDevices = nil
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
        do {
            let write = try profiles.writeSetup(target, intent: .restore, storing: before?.stored)
            finish(write, text: "Putting your earlier settings back.") { [self] result in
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
        } catch {
            done(.failed("Restoring the previous settings failed: \(error.localizedDescription) " + Self.keptForRetry))
        }
    }

    private static let keptForRetry = "This setup was kept: open Set Up My System again and cancel it to try once more."
    private static let keptForRetryAfterLoading = "Audio stays off until you load the Playback System again on the Speakers"
        + " & Room page. This setup was kept: open Set Up My System after that and cancel it to try once more."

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
        whenSettled { [self] in
            putBack(snapshot, earlierSetup) { [self] outcome in
                if case .done = outcome {
                    sessions.delete(key: sessionKey)
                    discardKeptMeasurements()
                }
                _ = try? flow.cancel()
                left(outcome)
            }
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
        whenSettled { [self] in
            putBack(snapshot, earlierSetup) { [self] outcome in
                if case .done = outcome {
                    earlierSetup = SystemSetupEarlierSetup(
                        setup: earlierSetup?.setup ?? SpeakerSetupState(), stored: earlierSetup?.stored, inEffect: true)
                    persistSession()
                }
                left(outcome)
            }
        }
    }

    private func left(_ outcome: PutBack) {
        switch outcome {
        case .done(let note):
            earlierSettingsAreBack = note != nil
            restoreFailure = note
        case .failed(let reason):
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
            case .failed(let reason): restoreFailure = reason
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
            earlierSetup = captureEarlierSetup()
            saved.rebase(on: profiles.captureSystemState())
        }
        if saved.choices.outputUID == nil { saved.choices.outputUID = engine.selectedOutputDevice?.uid }
        let device = engine.outputDevices.first { $0.uid == saved.choices.outputUID }
        if let device { saved.outputConfigurationChanged(outputUID: device.uid, sampleRate: device.nominalSampleRate) }
        resumeSpeakerChoices(&saved, device: device)
        flow = saved
        let pastSpeakers = flow.step.index > SystemSetupStep.topology.index
        guard pastSpeakers, settingsWereBack || flow.choices.keptMeasurements == true || !speakersAreInUse else {
            speakersPending = !pastSpeakers && flow.completed.contains(.topology)
            restoreKeptMeasurements()
            return finishResume()
        }
        noteTrialToReapply()
        let goBack: (String) -> Void = { [self] reason in
            flow.resumeAtSpeakers(note: reason)  // the measurements were taken with speakers that cannot be used now
            flow.choices.keptMeasurements = nil
            flow.choices.trialToReapply = nil
            speakersPending = true
            finishResume()
            persistSession()
        }
        do {
            try applySpeakers { [self] reason in
                if let reason { return goBack(reason) }
                restoreKeptMeasurements()
                finishResume()
            }
        } catch { goBack(error.localizedDescription) }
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
