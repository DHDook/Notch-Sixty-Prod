import Foundation

// E30 S2 (`e30.everyday`): correction strength on Room Correction and the setup Correction step.
//
// The value lives on the playback system (`PlaybackSystemState.correctionStrength`, nil is 1). A snapshot
// holds it and a restore puts it back with the correction that was made at it (E30 G41). The core scales the correction (`strength` in
// `n60_correct_design_params` and `n60_correct_preview_params`, correct ABI v12); this file only gathers the value, asks the core for a new design from the stored project off the main actor, and
// publishes it through the normal deploy path (the same swap every deployment uses). Bass alignment, crossovers,
// protection and timing-only designs are not scaled by the core. Strength 0 parks the room-correction stage (it is
// switched off, a bit-exact pass); raising it again re-synthesises and switches it back on. Control plane only.

extension RoomCorrectionProjectController {
    /// The playback system's strength, 1 when unset.
    var correctionStrength: Double { profiles.selectedSystemProfile?.state.effectiveCorrectionStrength ?? 1 }

    /// `parameters` carrying the playback system's strength while `e30.everyday` is on; unchanged when off.
    func withProfileStrength(_ parameters: RoomCorrectionDesignParameters) -> RoomCorrectionDesignParameters {
        guard everydayEnabled else { return parameters }
        var result = parameters
        let strength = correctionStrength
        result.strength = strength == 1 ? nil : strength
        return result
    }

    /// The design that is installed now (the one the stored calibration summary names), if it is in the project.
    var installedDesign: RoomCorrectionDesign? {
        let summary = seatPresetsEnabled
            ? profiles.playingCorrectionCalibration : profiles.selectedSystemProfile?.state.roomCorrectionCalibration
        guard let activeID = summary?.activeDesignID else { return nil }
        return project?.designs.first { $0.id == activeID }
    }

    /// Stores `strength` on the playback system and, when a design is installed, re-synthesises it from the stored
    /// project off the main actor and installs the result. The previous design stays installed until the new one is
    /// ready and verified; a later call replaces an earlier one that is still running. 0 parks the stage at once, also
    /// while an earlier change designs or is verified (E10 G10). A change that fails puts the stored strength back to
    /// what plays, so the control never shows a strength that is not in use and a later raise works (E30 G43).
    func setCorrectionStrength(_ requested: Double) async throws {
        if let change = storeCorrectionStrength(requested) { try await finish(change) }
    }

    /// The first half of `setCorrectionStrength`: stores the value at once (an undo needs that); nil when it is the stored
    /// one already. The caller finishes the change.
    func storeCorrectionStrength(_ requested: Double) -> StrengthChange? {
        guard everydayEnabled, requested.isFinite else { return nil }
        let previous = correctionStrength
        profiles.setSelectedSystemCorrectionStrength(requested)
        guard correctionStrength != previous else { return nil }
        return newChange(from: previous)
    }

    /// E30 G46: the correction was switched on. A design of another strength than the stored one plays until it is made
    /// again at that strength; a failure puts the slider at what plays. A stored 0 would be the Off that was just undone,
    /// so the slider goes to the strength of the design instead and nothing is designed.
    func correctionSwitchedOn() async throws {
        guard everydayEnabled, profiles.selectedSystemProfileID != nil else { return }
        if installedDesign == nil { try? reloadForSelectedPlaybackSystem() }  // no project, nothing to design from
        guard let design = installedDesign, design.effectiveKind != .timingOnly,
              (design.parameters.strength ?? 1) != correctionStrength else { return }
        guard correctionStrength > 0 else { return adoptStrength(of: design) }
        if let change = newChange(from: design.parameters.strength ?? 1) { try await finish(change) }
    }

    /// E30 G46: `design` was deployed, so the slider shows its strength. A change that still designs is replaced: the
    /// deploy is the later choice. A timing-only design has no strength.
    func adoptStrength(of design: RoomCorrectionDesign) {
        let strength = design.parameters.strength ?? 1
        guard everydayEnabled, design.effectiveKind != .timingOnly, strength != correctionStrength,
              profiles.selectedSystemProfileID != nil else { return }
        replaceStrengthChange()
        profiles.setSelectedSystemCorrectionStrength(strength)
    }

    /// E30 G50: another choice (a deploy, the guided setup) takes over from a change that still designs: that one installs
    /// nothing any more, and does not put a strength back.
    func replaceStrengthChange() {
        guard everydayEnabled, let systemID = profiles.selectedSystemProfileID else { return }
        strengthRevision += 1
        strengthResume = nil
        profiles.strengthUnsettled[systemID] = nil
    }

    /// E30 G49: at launch nothing designs, so a strength that differs from the one of a correction that is on was stored by
    /// a change the app did not live to finish. The slider goes to what plays; the sound does not change.
    func settleStoredStrengths() {
        guard everydayEnabled else { return }
        for system in profiles.systemProfiles {
            let state = system.state
            guard state.roomCorrection.enabled, let used = state.roomCorrectionCalibration?.designStrength,
                  used != state.effectiveCorrectionStrength else { continue }
            profiles.putBackCorrectionStrength(used, over: state.effectiveCorrectionStrength, systemID: system.id)
        }
    }

    /// The stored strength as the newest change, with `previous` as what plays.
    private func newChange(from previous: Double) -> StrengthChange? {
        let strength = correctionStrength
        guard let systemID = profiles.selectedSystemProfileID else { return nil }
        strengthRevision += 1
        let restores = profiles.correctionRestores[systemID, default: 0]
        let earlier = profiles.strengthUnsettled[systemID].flatMap { $0.restores == restores ? $0.settled : nil }
        let change = StrengthChange(
            revision: strengthRevision, systemID: systemID, strength: strength, previous: previous, restores: restores)
        profiles.strengthUnsettled[systemID] = .init(changeID: change.id, settled: earlier ?? previous, restores: restores)
        return change
    }

    func finish(_ change: StrengthChange) async throws {
        defer { dropUnnamedSnapshotDesigns() }
        do {
            settle(change, stands: try await apply(change))
        } catch {
            settle(change, stands: false)
            throw error
        }
    }

    /// The last change of a Playback System's strength ends: it stands, or the strength from before the changes that
    /// did not get there comes back. A newer change, or a restore that brought its own strength, is left alone.
    private func settle(_ change: StrengthChange, stands: Bool) {
        guard let unsettled = profiles.strengthUnsettled[change.systemID], unsettled.changeID == change.id else { return }
        profiles.strengthUnsettled[change.systemID] = nil
        guard !stands, profiles.correctionRestores[change.systemID, default: 0] == change.restores else { return }
        profiles.putBackCorrectionStrength(unsettled.settled, over: change.strength, systemID: change.systemID)
    }

    /// Returns false when a newer change replaced this one, true when its strength is the one to keep.
    private func apply(_ change: StrengthChange) async throws -> Bool {
        // Another Playback System gets nothing, nor (seat presets only) this one after leaving it.
        let visit = seatPresetsEnabled ? profiles.systemSwitchRevision : 0
        func requireSameSystem() throws {
            try profiles.requireSystemSelected(change.systemID)
            guard !seatPresetsEnabled || profiles.systemSwitchRevision == visit else {
                throw RoomCorrectionSeatPresetError.systemChanged
            }
        }
        var isNewest: Bool { change.revision == strengthRevision }
        var restored: Bool { profiles.correctionRestores[change.systemID, default: 0] != change.restores }
        if change.strength == 0 {
            // E10 G10: nothing to design, so nothing to wait for. A change that is still running sees the new
            // revision before it installs anything.
            strengthResume = nil
            // E30 G44: an Off for everything that still runs, also when the correction is off or not installed yet.
            profiles.roomCorrectionOffCount += 1
            if installedDesign != nil, profiles.playingCorrection.enabled {
                try profiles.setSelectedSystemRoomCorrectionEnabled(false)
            }
            return true
        }
        // A raise from 0 switches the correction back on. A newer change can replace that raise before it is installed;
        // `strengthResume` hands the task on to it (E30 G42), unless the correction is switched off or the system left
        // meanwhile.
        if change.previous == 0 { strengthResume = .init(visit: visit, offCount: profiles.roomCorrectionOffCount) }
        defer { if isNewest { strengthResume = nil } }
        // An earlier change moves the playing preset to its own design, so this one starts from what that one leaves.
        while strengthChangeRunning { await withCheckedContinuation { strengthWaiters.append($0) } }
        guard isNewest else { return false }
        if restored { return true }
        try requireSameSystem()
        strengthChangeRunning = true
        defer {
            strengthChangeRunning = false
            let waiting = strengthWaiters
            strengthWaiters = []
            waiting.forEach { $0.resume() }
        }
        guard let installed = installedDesign else { return true }
        // E10 S11: after a snapshot restore the playing correction can be another preset's than the stored one.
        let isOn = profiles.playingCorrection.enabled
        // The user switched correction off themselves: keep their choice, the new strength applies to the next design.
        let offCount = profiles.roomCorrectionOffCount
        guard isOn || strengthResume == .init(visit: visit, offCount: offCount) else { return true }
        // An earlier change that is still running stores its design while this one computes, which changes the
        // inputs; try again (a newer call ends this one at once).
        var made: RoomCorrectionDesign?
        for attempt in 0..<3 where made == nil {
            try requireSameSystem()
            try showSeats(of: installed)
            do {
                made = try await generateKindDesign(
                    kind: installed.effectiveKind, parameters: installed.parameters, name: installed.name)
            } catch RoomCorrectionProjectControllerError.designInputsChanged {
                if !isNewest { return false }
                if restored { return true }
                if attempt == 2 { throw RoomCorrectionProjectControllerError.designInputsChanged }
            } catch {
                // A change that was replaced has nothing to say any more, also when it could not have worked.
                if !isNewest { return false }
                if restored { return true }
                throw error
            }
        }
        guard let made else { return true }
        let projectID = project?.id
        func discard() { discardStrengthDesign(made.id, projectID: projectID, selecting: installed.id) }
        // E10 S11: the playing preset follows its weights to the new strength; the others are marked for a redesign.
        var movedPreset: RoomCorrectionSeatPreset?
        do {
            // All waiting is done before the preset moves: a change replaced, parked, switched off or overtaken by a
            // snapshot restore meanwhile installs nothing (E10 G10, G11; E30 G44).
            if isNewest {
                try requireSameSystem()
                let inputs = designInputsRevision
                if !made.effectiveKind.isLaneKind { try await verificationOffMain(for: made) }
                if isNewest, !restored {
                    try requireSameSystem()
                    guard profiles.playingCorrection.enabled || (!isOn && profiles.roomCorrectionOffCount == offCount) else {
                        discard()
                        return true
                    }
                    guard inputs == designInputsRevision, selectedDesign == made else {
                        throw RoomCorrectionProjectControllerError.designInputsChanged
                    }
                }
            }
            guard isNewest, !restored else {
                discard()
                return isNewest
            }
            movedPreset = try moveSeatPreset(from: installed, to: made)
            try deploySelectedDesign()
        } catch {
            putBackSeatPreset(movedPreset, from: made)
            discard()
            if !isNewest { return false }
            if restored { return true }
            throw error
        }
        if made.id != installed.id, seatPreset(for: installed) == nil { retire(installed, preset: movedPreset) }
        return true
    }

    /// Removes a design that is not installed after all. Also after a change of Playback System: the
    /// project is then no longer the selected system's, and the page may hold another one. The design that is still
    /// installed (`previous`) is selected again.
    private func discardStrengthDesign(_ id: UUID, projectID: UUID?, selecting previous: UUID) {
        guard let projectID else { return }
        let held = project?.id == projectID
        guard var stored = held ? project : try? store.load(projectID),
              stored.designs.contains(where: { $0.id == id }) else { return }
        stored.designs.removeAll { $0.id == id }
        if stored.selectedDesignID == id {
            stored.selectedDesignID = stored.designs.contains { $0.id == previous } ? previous : nil
        }
        stored.modifiedAt = Date()
        if held { try? persistAndPublish(stored) } else { _ = try? store.save(stored) }
    }
}
