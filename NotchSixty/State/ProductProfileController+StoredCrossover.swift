import Foundation

// E39 S6d (G44): the Playback System's side of the stored crossover. The stored state decides whether playback may start;
// `replaceSelectedSystemSpeakerRouting` (ProductProfiles.swift) is the one writer that sets the engine and the store.

extension PlaybackSystemState {
    /// The routing this state puts in the engine. An enabled legacy physical routing wins, and the engine refuses both,
    /// so the routing migrated from it is stored but not applied.
    var activeSpeakerRouting: SpeakerRoutingConfiguration? {
        outputRouting?.enabled == true ? nil : speakerRouting
    }

    /// The enabled legacy routing whose outputs are separate drivers (low, mid or high), or nil.
    var legacyCrossover: MultiOutputRoutingConfiguration? {
        guard let routing = outputRouting, routing.enabled,
              routing.routes.contains(where: { $0.enabled && $0.bus.isCrossoverWay }) else { return nil }
        return routing
    }

    /// The devices this state feeds through a crossover.
    var crossoverDeviceUIDs: Set<String> {
        if let legacyCrossover { return Set(legacyCrossover.routes.filter(\.enabled).map(\.destination.deviceUID)) }
        return activeSpeakerRouting.map(ActiveSpeakerFailsafe.crossoverDeviceUIDs) ?? []
    }

    /// For a file written before E39 S6d, which never stored a crossover set by the user: the only routing it can hold
    /// that is still in use was migrated from an enabled legacy routing, or belongs to an output group. Any other copy is
    /// left over from a legacy routing since switched off, and loading it would change what the outputs play.
    func droppingLeftoverSpeakerRouting() -> PlaybackSystemState {
        guard outputRouting?.enabled != true, systemArrangement?.outputs.group.isSingleDevice != false,
              speakerRouting?.outputGroup == nil else { return self }
        var copy = self
        copy.speakerRouting = nil
        return copy
    }
}

private extension SpeakerOutputBus {
    var isCrossoverWay: Bool {
        switch self {
        case .leftLow, .rightLow, .leftMid, .rightMid, .leftHigh, .rightHigh: true
        case .leftFullRange, .rightFullRange, .subMono: false
        }
    }
}

extension ProductProfileController {
    /// Why playback must not start now, or nil. The engine asks on every way in.
    var storedCrossoverBlock: StoredCrossoverMissingError? {
        if !missingSetupParts.isEmpty {
            return StoredCrossoverMissingError(
                systemName: selectedSystemProfileName, restoreFailure: systemRestoreFailure, missingParts: missingSetupParts)
        }
        guard let profile = selectedSystemProfile else { return unmappedCrossoverBlock }
        guard storedCrossoverIsMissing(profile.state) else { return nil }
        return StoredCrossoverMissingError(systemName: profile.name, restoreFailure: systemRestoreFailure)
    }

    /// A system restored from a backup with a device missing is not selected until it is reviewed. If it feeds the
    /// current output through a crossover, those speakers are most likely still wired for it.
    private var unmappedCrossoverBlock: StoredCrossoverMissingError? {
        guard let output = engine.routeConfiguration.selectedOutputUID,
              engine.multiOutputRoutingConfiguration?.enabled != true,
              !(engine.speakerRoutingConfiguration.map(ActiveSpeakerFailsafe.crossoverDeviceUIDs) ?? []).contains(output),
              let profile = systemProfiles.first(where: {
                  hardwareMappingRequirement(for: $0.id) != nil && $0.state.crossoverDeviceUIDs.contains(output)
              }) else { return nil }
        return StoredCrossoverMissingError(systemName: profile.name, needsReview: true)
    }

    private func storedCrossoverIsMissing(_ state: PlaybackSystemState) -> Bool {
        if let legacy = state.legacyCrossover {
            let bass = engine.bassManagementConfiguration
            return engine.multiOutputRoutingConfiguration != legacy || bass.enabled != state.bassManagement.enabled
                || bass.physicalOutputMode != state.bassManagement.physicalOutputMode
        }
        guard let stored = state.activeSpeakerRouting,
              !ActiveSpeakerFailsafe.crossoverDeviceUIDs(stored).isEmpty else { return false }
        return engine.speakerRoutingConfiguration != stored
    }

    /// While the stored crossover is missing, an edit may put a crossover in its place but never leave none, so an
    /// editor, an undo or a restore cannot erase it on the way. Removing it is `removeStoredCrossover`.
    func requireCrossoverKept(by configuration: SpeakerRoutingConfiguration?) throws {
        guard let block = storedCrossoverBlock else { return }
        let replaces = configuration.map { !ActiveSpeakerFailsafe.crossoverDeviceUIDs($0).isEmpty } ?? false
        if !replaces || selectedSystemProfile?.state.legacyCrossover != nil { throw block }
    }

    /// The routing an editor shows and an undo goes back to: the engine's, or the stored one while the engine lacks it.
    var speakerRoutingForEditing: SpeakerRoutingConfiguration? {
        guard storedCrossoverBlock != nil, let state = selectedSystemProfile?.state, state.legacyCrossover == nil else {
            return engine.speakerRoutingConfiguration
        }
        return state.activeSpeakerRouting
    }

    /// E36 S14: refuses a Playback System that would leave a separately wired driver of what plays now without its
    /// filter. Asked before a switch the user or Follow starts, never before a rollback or the launch restore.
    func requireSeparateDriversKept(by state: PlaybackSystemState) throws {
        var target = SpeakerSetupState()
        target.routing = .captured(state.activeSpeakerRouting)
        target.outputDeviceProfile = .captured(state.outputDeviceProfile)
        let associated = ignoresAssociatedOutput() ? nil : outputToSelect(state)
        target.selectedOutputUID = .captured(associated ?? engine.routeConfiguration.selectedOutputUID)
        // While the stored crossover is missing from the engine, the drivers are still wired for it.
        let liveLegacy = engine.multiOutputRoutingConfiguration
        let storedLegacy = storedCrossoverBlock == nil ? nil : selectedSystemProfile?.state.legacyCrossover
        try SpeakerSetupPlanner.checkSeparateDriversKept(
            from: speakerRoutingForEditing, legacy: liveLegacy?.enabled == true ? liveLegacy : storedLegacy,
            mode: engine.bassManagementConfiguration.physicalOutputMode, target: target,
            targetLegacy: state.outputRouting)
    }

    /// The state to store on a Save As. While the stored crossover is missing, the engine holds neutral settings or
    /// another system's, so the copy is of what the selected system stores, whole: mixing the two could make a system the
    /// next launch drops (G67).
    func systemStateForSaving() -> PlaybackSystemState {
        guard storedCrossoverBlock != nil, let saved = selectedSystemProfile?.state else { return captureSystemState() }
        return saved
    }

    /// The Speakers page's first way out of a block: loads the selected system again. Returns why it was refused, or nil.
    func loadStoredCrossoverAgain() -> String? {
        // Some parts only change while stopped, and a refused rebuild leaves `failed`.
        if engine.lifecycleState == .failed { engine.stop() }
        guard let id = selectedSystemProfileID else { return storedCrossoverBlock?.localizedDescription }
        if case .refused(let reason) = selectSystemProfile(id) { return reason }
        return nil
    }

    /// E39 S6f (G90): the way out when the missing parts cannot be put back, for example because the system no longer
    /// loads. The page asks first. A crossover that is missing still refuses every start.
    func playWithoutMissingParts() {
        missingSetupParts = []
        clearError()
    }

    /// The Speakers page's way out of a block when the speakers no longer need a crossover. The page asks first.
    func removeStoredCrossover(defaults: UserDefaults = ProductProcessEnvironment.preferences) throws {
        if engine.lifecycleState == .failed { engine.stop() }
        if selectedSystemProfile?.state.legacyCrossover != nil {
            var routing = selectedSystemProfile?.state.outputRouting
            routing?.enabled = false
            try replaceSelectedSystemOutputRouting(routing, removingMissingCrossover: true)
        } else {
            try replaceSelectedSystemSpeakerRouting(nil, removingMissingCrossover: true)
        }
        // Asked and answered: the upgrade notice must not come up for a crossover the user removed.
        dismissLostCrossoverNotice(defaults: defaults)
    }

    /// The crossover the launch warning guards: the engine's, or the stored one when the engine does not hold it.
    var crossoverToGuard: SpeakerRoutingConfiguration? {
        if let live = engine.speakerRoutingConfiguration, live.enabled { return live }
        return selectedSystemProfile?.state.activeSpeakerRouting ?? engine.speakerRoutingConfiguration
    }

    // MARK: Upgrade notice

    static let lostCrossoverNoticeKey = "e39.lostCrossoverNoticeDismissed"

    /// Before E39 S6d a crossover was never saved, so a user who had one starts this version without it. The driver
    /// checks they confirmed were saved, per output device: a confirmed tweeter or midrange on the selected output, with
    /// no Playback System storing a crossover, means one was in use. A notice only; it never blocks a start.
    func lostCrossoverNotice(defaults: UserDefaults = ProductProcessEnvironment.preferences) -> String? {
        guard !defaults.bool(forKey: Self.lostCrossoverNoticeKey),
              let output = engine.selectedOutputDevice,
              !systemProfiles.contains(where: { $0.state.speakerRouting != nil || $0.state.outputRouting?.enabled == true }),
              engine.speakerRoutingConfiguration?.enabled != true,
              let known = engine.commissioningConfirmations.byDevice[output.uid],
              known.values.contains(where: { $0.role == .tweeter || $0.role == .midrange }) else { return nil }
        return "\(output.name) was set up with a crossover for separate drivers. Earlier versions did not save it, so it is"
            + " not active now. If your speakers still need it, set it again on the Speakers & Room page before you play."
    }

    func dismissLostCrossoverNotice(defaults: UserDefaults = ProductProcessEnvironment.preferences) {
        defaults.set(true, forKey: Self.lostCrossoverNoticeKey)
        objectWillChange.send()
    }
}
