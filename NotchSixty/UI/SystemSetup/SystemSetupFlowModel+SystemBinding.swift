import Combine
import Foundation

// E39 S6f part 3 (G103, G104): a setup run belongs to the Playback System it started with. Follow macOS output, a Shortcut
// or the API can select another one while the window is open. Until the run's own system is selected again:
//   - every step that writes, measures or plays is refused with a plain message, and Next and Save are off;
//   - Cancel and Close still work: they put the earlier settings back into the run's own stored system and leave the
//     engine, which plays the other system, alone;
//   - a design that finishes, or a trial that is being put back, writes nothing.
// Control plane, main actor; no maths, nothing armed, no flag.

/// A setup step was used while another Playback System is selected.
struct SetupSystemChangedError: LocalizedError, Equatable {
    var systemName: String
    var deleted = false
    var errorDescription: String? {
        if deleted {
            return "This setup is for “\(systemName)”, which has been deleted, so nothing was changed. Cancel the setup and start"
                + " again."
        }
        return "This setup is for “\(systemName)”. Another Playback System is selected now, so nothing was changed. Select"
            + " “\(systemName)” again to continue, or cancel the setup."
    }
}

/// The setup was cancelled or closed while a design for it was still being worked out.
struct SetupEndedError: LocalizedError, Equatable {
    var errorDescription: String? { "The setup was closed while this was being worked out, so it was not applied." }
}

/// The run's own system is selected again, but what was being worked out can hold the other one's data.
struct SetupSystemSwitchedMeanwhileError: LocalizedError, Equatable {
    var errorDescription: String? {
        "Another Playback System was selected while this was being worked out, so it was not applied. Try again."
    }
}

extension SystemSetupFlowModel {
    /// The Playback System a run started with. `id` is nil when none was selected.
    struct StartingSystem: Equatable {
        var id: UUID?
        var name: String
    }

    /// Taken before a wait and checked after it.
    struct RunToken: Equatable {
        fileprivate var revision: Int
        fileprivate var systemID: UUID?
        /// A sweep that heard another system, or a design that read it, is worthless even when the run's own is back.
        fileprivate var awayCount: Int
    }

    /// True while a run is open and another Playback System is selected.
    var anotherSystemIsSelected: Bool {
        guard isRunning, let startingSystem else { return false }
        return profiles.selectedSystemProfileID != startingSystem.id
    }

    /// The refusal for `system`, by the name it has now.
    func changedError(_ system: StartingSystem) -> SetupSystemChangedError {
        let profile = profiles.systemProfiles.first { $0.id == system.id }
        return SetupSystemChangedError(systemName: profile?.name ?? system.name, deleted: system.id != nil && profile == nil)
    }

    var anotherSystemReason: String? {
        guard anotherSystemIsSelected, let startingSystem else { return nil }
        return changedError(startingSystem).localizedDescription
    }

    /// Asked first by everything that writes a setting, measures or plays.
    func requireOwnSystem() throws {
        if let setupChangeText { throw SystemSetupApplyError(setupChangeText) }
        guard anotherSystemIsSelected, let startingSystem else { return }
        throw changedError(startingSystem)
    }

    /// `requireOwnSystem()` for an action that shows its refusal itself; also refused while the setup is being changed.
    func refusedForAnotherSystem() -> Bool {
        guard let reason = anotherSystemReason ?? setupChangeText else { return false }
        message = reason
        return true
    }

    func runToken() -> RunToken {
        RunToken(revision: runRevision, systemID: isRunning ? startingSystem?.id : profiles.selectedSystemProfileID, awayCount: awayCount)
    }

    /// After the last wait, right before a design is written.
    func requireSameRun(_ token: RunToken) throws {
        try requireSameSystem(token)
        guard token.awayCount == awayCount else { throw SetupSystemSwitchedMeanwhileError() }
    }

    private func requireSameSystem(_ token: RunToken) throws {
        guard token.revision == runRevision else { throw SetupEndedError() }
        try requireOwnSystem()
        try profiles.requireSystemSelected(token.systemID)
    }

    func isSameRevision(_ token: RunToken) -> Bool { token.revision == runRevision }

    /// The run goes on and its own system is selected; another one can have been in between.
    func isSameRun(_ token: RunToken) -> Bool { (try? requireSameSystem(token)) != nil }

    /// `isSameRun`, and no other system was selected in between.
    func stayedOnOwnSystem(since token: RunToken) -> Bool { (try? requireSameRun(token)) != nil }

    /// Cancel or Close while another system plays: the run's own system gets the parts a setup writes back from
    /// `snapshot`, in its stored state only. Returns what remains to be done when that fails, or nil. A deleted system has
    /// nothing to put back.
    func storeEarlierSettings(
        _ snapshot: PlaybackSystemState, for system: StartingSystem, before: SystemSetupEarlierSetup? = nil,
        byEarTrims: [SystemSetupByEarTrim] = []
    ) -> String? {
        guard let id = system.id, let stored = profiles.systemProfiles.first(where: { $0.id == id })?.state else { return nil }
        var state = stored
        state.outputDeviceProfile = snapshot.outputDeviceProfile
        state.bassManagement = snapshot.bassManagement
        state.systemArrangement = snapshot.systemArrangement
        state.roomCorrection = snapshot.roomCorrection
        state.roomCorrectionCalibration = snapshot.roomCorrectionCalibration
        // A setup writes the routing only when it makes, changes or leaves an output group.
        if stored.storedOutputGroup != nil || snapshot.storedOutputGroup != nil { state.speakerRouting = snapshot.speakerRouting }
        if let before {  // E39 S6g: taken together with `snapshot`, so its routing (also one behind a legacy routing) is right
            state.speakerRouting = snapshot.speakerRouting
            if case .captured(let uid) = before.setup.associatedOutputUID { state.associatedOutputUID = uid }
            if let own = before.stored { state.takeSetup(from: own) }
        }
        state.takeSetupRecords(from: snapshot)  // G109
        if let routing = state.speakerRouting {  // E38 S53: by-ear trims of a crossover's drivers go back too
            state.speakerRouting = Self.undoingByEarRoutingTrims(
                // E39 S6c (G23): a group's routing carries its own layout; the profile alone would read it as stereo.
                routing, layout: routing.playedLayout(profile: state.outputDeviceProfile), trims: byEarTrims)
        }
        do {
            try profiles.storeSystemState(state, for: id, keepOnFailure: false)
            return nil
        } catch {
            return "“\(system.name)” still has the settings of this setup, because its earlier ones could not be saved:"
                + " \(error.localizedDescription) Before you play it again, select it and check its settings."
        }
    }

    /// Told of every selection, just before it is stored.
    func watchSelectedSystem() -> AnyCancellable {
        let selection = profiles.$selectedSystemProfileID.sink { [weak self] id in
            MainActor.assumeIsolated { self?.selectedSystemWillBe(id) }
        }
        let removal = profiles.crossoverRemovedByUser.sink { [weak self] in
            MainActor.assumeIsolated { self?.noteRemovedCrossover() }
        }
        return AnyCancellable {
            selection.cancel()
            removal.cancel()
        }
    }

    /// E39 S8 (G141): the state without the filter is the newest one on its device, also when the output is picked
    /// outside the setup before the run changes anything itself.
    private func noteRemovedCrossover() {
        guard isRunning, !anotherSystemIsSelected, earlierSetup != nil else { return }
        earlierSetup?.notePlayed(.capture(engine: engine, profiles: profiles))
        persistSession()
    }
}
