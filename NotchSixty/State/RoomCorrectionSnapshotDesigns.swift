import Foundation

// E30 G41 (`e30.everyday`): the strength slider replaces the installed design and removes the earlier one. While a saved
// configuration snapshot names the earlier design it is kept instead, so that snapshot can still be restored. A kept
// design is not in the page's design list; it goes when no snapshot names it any more, and one made again with the same
// content is not kept twice, so the number kept is bounded by the snapshots (the automatic ones are limited to ten).
// Main actor, control plane only.

/// A design kept only because a snapshot names it, with the seat preset it belonged to as it was then, so a restore asks
/// the same questions as for a preset (recordings, weights, arrangement).
struct RoomCorrectionSnapshotDesign: Codable, Equatable, Sendable {
    var designID: UUID
    var preset: RoomCorrectionSeatPreset?
}

/// The corrections the saved snapshots name: by the design in their calibration summary, and by content.
struct SnapshotCorrectionNames: Equatable, Sendable {
    var designIDs: Set<UUID> = []
    var sha256: Set<String> = []

    init(_ snapshots: [ConfigurationSnapshot] = []) {
        for snapshot in snapshots {
            guard let correction = snapshot.correction else { continue }
            sha256.insert(correction.sha256)
            if let id = snapshot.system.roomCorrectionCalibration?.activeDesignID { designIDs.insert(id) }
        }
    }
}

extension RoomCorrectionProject {
    var storedSeatPresets: [RoomCorrectionSeatPreset] { seatPresets ?? [] }

    /// E30 G52: the seat presets as they stand at `strength`. A restore brings back an earlier strength with the design made
    /// at it, while the preset is stored with the design of the later strength. When a kept design was that same preset at
    /// `strength` (the same seats, settings, source and target), the preset stands for it: nothing is designed again, and
    /// the name goes with what plays. Nothing is stored, so a restore that is rolled back needs no second step.
    func seatPresets(atStrength strength: Double) -> [RoomCorrectionSeatPreset] {
        func design(_ id: UUID?) -> RoomCorrectionDesign? { designs.first { $0.id == id } }
        return storedSeatPresets.map { preset in
            guard let own = design(preset.designID), (own.parameters.strength ?? 1) != strength else { return preset }
            let kept = snapshotDesigns?.last { entry in
                guard let was = entry.preset, let made = design(entry.designID) else { return false }
                return was.id == preset.id && (made.parameters.strength ?? 1) == strength && was.seats == preset.seats
                    && was.kind == preset.kind && was.parameters == preset.parameters
                    && was.magnitudeSourceID == preset.magnitudeSourceID && made.target == own.target
            }
            guard let kept, let was = kept.preset else { return preset }
            var standing = preset
            standing.designID = kept.designID
            standing.stamp = was.stamp
            return standing
        }
    }
}

extension RoomCorrectionProjectController {
    /// The designs the page lists: all but the kept ones, unless a kept one plays or is selected.
    var listedDesigns: [RoomCorrectionDesign] {
        guard let kept = project?.snapshotDesigns, !kept.isEmpty else { return designs }
        let hidden = Set(kept.map(\.designID)).subtracting([installedDesign?.id, project?.selectedDesignID].compactMap(\.self))
        return designs.filter { !hidden.contains($0.id) }
    }

    /// `store` says which designs snapshots name, now and whenever its list changes.
    func connectSnapshots(_ store: ConfigurationSnapshotStore) {
        guard everydayEnabled else { return }
        snapshotCorrectionNames = { [weak store] in SnapshotCorrectionNames(store?.snapshots ?? []) }
        // `$snapshots` sends before the list has changed, so the check waits for the next turn.
        snapshotListObservation = store.$snapshots.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.dropUnnamedSnapshotDesigns() }
        }
        profiles.snapshotDesignLookup = { [weak self] in self?.keptSnapshotCorrection($0) }
    }

    /// The end of a replaced design: kept while a snapshot names it (`preset`: the preset it was, before that moved to the
    /// new strength), otherwise removed.
    func retire(_ design: RoomCorrectionDesign, preset: RoomCorrectionSeatPreset?) {
        guard everydayEnabled, isNamedBySnapshot(design, names: snapshotCorrectionNames()), var updated = project,
              updated.designs.contains(where: { $0.id == design.id }) else {
            try? deleteDesign(id: design.id)
            return
        }
        var kept = updated.snapshotDesigns ?? []
        if let index = kept.firstIndex(where: { $0.designID == design.id }) {
            if let preset { kept[index].preset = preset }
        } else {
            kept.append(RoomCorrectionSnapshotDesign(designID: design.id, preset: preset))
        }
        guard withoutCopies(kept, in: updated, names: snapshotCorrectionNames()).contains(where: { $0.designID == design.id }) else {
            try? deleteDesign(id: design.id)
            return
        }
        updated.snapshotDesigns = kept
        updated.modifiedAt = Date()
        try? persistAndPublish(updated)
    }

    /// `kept` without the designs that repeat another one: a strength moved away and back is designed again with the same
    /// content. One a snapshot names by its own ID stays.
    private func withoutCopies(
        _ kept: [RoomCorrectionSnapshotDesign], in project: RoomCorrectionProject, names: SnapshotCorrectionNames
    ) -> [RoomCorrectionSnapshotDesign] {
        func content(_ entry: RoomCorrectionSnapshotDesign) -> String? {
            guard let design = project.designs.first(where: { $0.id == entry.designID }), let hash = snapshotHash(of: design) else { return nil }
            return hash + (entry.preset?.id.uuidString ?? "")
        }
        var seen = Set(kept.filter { names.designIDs.contains($0.designID) }.compactMap(content))
        return kept.filter { entry in
            guard !names.designIDs.contains(entry.designID), let content = content(entry) else { return true }
            return seen.insert(content).inserted
        }
    }

    /// Removes the kept designs no snapshot names any more. One that plays or is selected becomes an ordinary design again.
    /// Not while something designs or is checked: it compares the project, and the next list change, strength change or
    /// load asks again.
    func dropUnnamedSnapshotDesigns() {
        guard everydayEnabled, !isDesigning, !isVerifying, !strengthChangeRunning, !seatPresetInProgress,
              var updated = project, let kept = updated.snapshotDesigns, !kept.isEmpty else { return }
        let names = snapshotCorrectionNames()
        let inUse = Set(profiles.systemProfiles.compactMap(\.state.roomCorrectionCalibration?.activeDesignID)
            + [profiles.playingCorrectionCalibration?.activeDesignID, updated.selectedDesignID].compactMap(\.self)
            + (updated.seatPresets ?? []).compactMap(\.designID))
        // G52: one a preset stands for now stays until the strength moves on, so at most one for each preset.
        let standing = Set(standingSeatPresets(updated).compactMap(\.designID))
        let left = withoutCopies(kept.filter { entry in
            standing.contains(entry.designID)
                || updated.designs.first { $0.id == entry.designID }.map { isNamedBySnapshot($0, names: names) } ?? false
        }, in: updated, names: names)
        guard left != kept else { return }
        let gone = Set(kept.map(\.designID)).subtracting(left.map(\.designID)).subtracting(inUse)
        updated.designs.removeAll { gone.contains($0.id) }
        updated.snapshotDesigns = left.isEmpty ? nil : left
        updated.modifiedAt = Date()
        try? persistAndPublish(updated)
    }

    private func isNamedBySnapshot(_ design: RoomCorrectionDesign, names: SnapshotCorrectionNames) -> Bool {
        if names.designIDs.contains(design.id) { return true }
        guard !names.sha256.isEmpty, let hash = snapshotHash(of: design) else { return false }
        return names.sha256.contains(hash)
    }

    /// The hash a snapshot of `design`'s correction holds; designs never change once stored, so it is made once.
    func snapshotHash(of design: RoomCorrectionDesign) -> String? {
        if let known = seatPresetHashes[design.id] { return known }
        guard let configuration = design.deploymentConfiguration else { return nil }
        let hash = ConfigurationSnapshotHash.hash(configuration)
        seatPresetHashes[design.id] = hash
        return hash
    }

    /// The design a snapshot's correction names, in the selected Playback System's project: a kept one, or one that is still
    /// in the page's list. The seat-preset lookup goes first and refuses one whose preset no longer fits.
    private func keptSnapshotCorrection(_ reference: ConfigurationSnapshotCorrection) -> RoomCorrectionConfiguration? {
        guard let source = selectedSystemProject() else { return nil }
        for design in source.designs where snapshotHash(of: design) == reference.sha256 {
            guard let found = design.deploymentConfiguration,
                  ConfigurationSnapshotHash.reference(of: found)?.kind == reference.kind else { continue }
            return found
        }
        return nil
    }
}
