import Foundation

// E30 S2 (`e30.everyday`): correction strength on Room Correction and the setup Correction step.
//
// The value lives on the playback system (`PlaybackSystemState.correctionStrength`, nil is 1). A snapshot
// holds it, but a restore does not put it back yet (E30 G41). The core scales the correction (`strength` in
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
    /// ready and verified; a later call replaces an earlier one that is still running. 0 parks the stage; with seat
    /// presets it does so at once, also while an earlier change designs or is verified (E10 G10).
    func setCorrectionStrength(_ requested: Double) async throws {
        guard everydayEnabled, requested.isFinite else { return }
        let previous = correctionStrength
        profiles.setSelectedSystemCorrectionStrength(requested)
        let strength = correctionStrength
        guard strength != previous else { return }
        strengthRevision += 1
        let revision = strengthRevision
        // The system this change is for; another one, or this one after leaving it, gets nothing (seat presets only).
        let systemID = profiles.selectedSystemProfileID, visit = profiles.systemSwitchRevision
        func requireSameSystem() throws {
            guard seatPresetsEnabled else { return }
            try profiles.requireSystemSelected(systemID)
            guard profiles.systemSwitchRevision == visit else { throw RoomCorrectionSeatPresetError.systemChanged }
        }
        // A raise from 0 switches the correction back on. A newer change can replace that raise before it is installed;
        // `strengthResume` hands the task on to it, unless the correction is switched off or the system left meanwhile.
        if seatPresetsEnabled {
            if strength == 0 {
                // E10 G10: nothing to design, so nothing to wait for. A change that is still running sees the new
                // revision before it installs anything.
                strengthResume = nil
                if installedDesign != nil, profiles.playingCorrection.enabled {
                    try profiles.setSelectedSystemRoomCorrectionEnabled(false)
                }
                return
            }
            if previous == 0 { strengthResume = .init(visit: visit, offCount: profiles.roomCorrectionOffCount) }
        }
        defer { if seatPresetsEnabled, revision == strengthRevision { strengthResume = nil } }
        // An earlier change moves the playing preset to its own design, so this one starts from what that one leaves.
        if seatPresetsEnabled {
            while strengthChangeRunning { await withCheckedContinuation { strengthWaiters.append($0) } }
            guard revision == strengthRevision else { return }
            try requireSameSystem()
            strengthChangeRunning = true
        }
        defer {
            if seatPresetsEnabled {
                strengthChangeRunning = false
                let waiting = strengthWaiters
                strengthWaiters = []
                waiting.forEach { $0.resume() }
            }
        }
        guard let state = profiles.selectedSystemProfile?.state, let installed = installedDesign else { return }
        // E10 S11: after a snapshot restore the playing correction can be another preset's than the stored one.
        let isOn = seatPresetsEnabled ? profiles.playingCorrection.enabled : state.roomCorrection.enabled
        if strength == 0 {
            if isOn { try profiles.setSelectedSystemRoomCorrectionEnabled(false) }
            return
        }
        // The user switched correction off themselves: keep their choice, the new strength applies to the next design.
        let offCount = profiles.roomCorrectionOffCount
        let resumes = seatPresetsEnabled
            ? strengthResume == .init(visit: visit, offCount: offCount) : previous == 0
        if !isOn && !resumes { return }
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
                if revision != strengthRevision { return }
                if attempt == 2 { throw RoomCorrectionProjectControllerError.designInputsChanged }
            }
        }
        guard let made else { return }
        let projectID = project?.id
        guard revision == strengthRevision else {
            discardStrengthDesign(made.id, projectID: projectID, selecting: installed.id)
            return
        }
        // E10 S11: the playing preset follows its weights to the new strength; the others are marked for a redesign.
        var movedPreset: RoomCorrectionSeatPreset?
        do {
            if seatPresetsEnabled {
                // All waiting is done before the preset moves: a change replaced, parked or switched off meanwhile
                // installs nothing (E10 G10, G11).
                try requireSameSystem()
                let inputs = designInputsRevision
                if !made.effectiveKind.isLaneKind { try await verificationOffMain(for: made) }
                try requireSameSystem()
                let staysOn = profiles.playingCorrection.enabled
                    || (!isOn && profiles.roomCorrectionOffCount == offCount)
                guard revision == strengthRevision, staysOn else {
                    discardStrengthDesign(made.id, projectID: projectID, selecting: installed.id)
                    return
                }
                guard inputs == designInputsRevision, selectedDesign == made else {
                    throw RoomCorrectionProjectControllerError.designInputsChanged
                }
                movedPreset = try moveSeatPreset(from: installed, to: made)
                try deploySelectedDesign()
            } else {
                try await deploySelectedDesignOffMain()
            }
        } catch {
            putBackSeatPreset(movedPreset, from: made)
            discardStrengthDesign(made.id, projectID: projectID, selecting: installed.id)
            throw error
        }
        if made.id != installed.id, seatPreset(for: installed) == nil { try? deleteDesign(id: installed.id) }
    }

    /// Removes a design that is not installed after all. With seat presets also after a change of Playback System: the
    /// project is then no longer the selected system's, and the page may hold another one. The design that is still
    /// installed (`previous`) is selected again.
    private func discardStrengthDesign(_ id: UUID, projectID: UUID?, selecting previous: UUID) {
        guard seatPresetsEnabled, let projectID else {
            try? deleteDesign(id: id)
            return
        }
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
