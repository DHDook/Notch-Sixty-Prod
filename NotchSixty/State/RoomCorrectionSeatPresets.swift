import Foundation

// E10 S11 (`e10.seat-presets`): named seat weightings on the Room Correction page.
//
// A preset records the weight of every measured position and the design made from those weights. It is designed once,
// from the stored measurements, through the page's own off-main design calls (`generateKindDesign`), and playing it is
// the page's normal deploy (`deploySelectedDesign`: verification, then the engine and profile write that rolls back as
// one). Nothing here is DSP maths, touches the engine directly or arms anything. Main actor, control plane only.
//
// Presets live in the room-correction project, because they only mean something for that project's measurements: they
// follow its Playback System, its file and the backup. The playing correction's preset ID and name live in the
// calibration summary, so they follow snapshots, undo and relaunch with the correction itself.

struct RoomCorrectionSeatPreset: Codable, Equatable, Sendable, Identifiable {
    /// One measured position as it was when the preset was designed, including the ones left out.
    struct Seat: Codable, Equatable, Sendable, Identifiable {
        var id: UUID
        var included: Bool
        var weight: Double
        var leftCapturedAt: Date
        var rightCapturedAt: Date

        init(_ position: RoomCorrectionMeasurementPosition) {
            id = position.id
            included = position.included
            weight = position.weight
            leftCapturedAt = position.left.capturedAt
            rightCapturedAt = position.right.capturedAt
        }

        var contributes: Bool { included && weight > 0 }

        func isSameMeasurement(as position: RoomCorrectionMeasurementPosition) -> Bool {
            id == position.id && leftCapturedAt == position.left.capturedAt && rightCapturedAt == position.right.capturedAt
        }
    }

    var id: UUID = UUID()
    var name: String
    var createdAt: Date
    var seats: [Seat]
    /// What was asked for; a level and timing design may have fallen back to level only (Q22).
    var kind: RoomCorrectionDesignKind
    /// The page's design settings, without the Playback System's strength (that is read when a design is made).
    var parameters: RoomCorrectionDesignParameters
    var designID: UUID?
    /// The system when the design was made. A difference makes the preset out of date.
    var stamp: SystemCalibrationStamp?
    /// The moving-mic pair the design used, nil for sweep positions only.
    var magnitudeSourceID: UUID?
}

enum RoomCorrectionSeatPresetError: Error, Equatable, LocalizedError {
    case off
    case busy
    case emptyName
    case nameInUse(String)
    case noWeightedSeat
    case seatsGone
    case notFound
    case outOfDate(name: String, reasons: [String])
    case systemChanged
    case undoUnavailable

    var errorDescription: String? {
        switch self {
        case .off: return "Seat presets are switched off."
        case .busy: return "Another room-correction design or switch is still running. Try again when it is done."
        case .emptyName: return "Give the seat preset a name."
        case .nameInUse(let name): return "There is already a seat preset called \"\(name)\"."
        case .noWeightedSeat: return "Include at least one position with a weight above zero."
        case .seatsGone:
            return "None of this preset's positions are in the project any more. Set the weights and use Update Preset."
        case .notFound: return "That seat preset no longer exists."
        case .outOfDate(let name, let reasons):
            return "\"\(name)\" is out of date and was not played: \(reasons.joined(separator: " ")) Redesign it first. "
                + "The current correction keeps playing."
        case .systemChanged:
            return "The Playback System or its setup changed while the seat preset was being prepared, so nothing was "
                + "changed. Try again."
        case .undoUnavailable: return "The earlier correction's design is no longer in this project."
        }
    }
}

/// How a preset relates to what plays now.
enum RoomCorrectionSeatPresetStatus: Equatable, Sendable {
    case playing
    /// Installed, with the correction switched off.
    case installedOff
    /// The preset was redesigned after it was last played; the earlier design still plays.
    case playingEarlierDesign
    case idle
}

/// One side of a seat-preset undo step (`e31.signal-path`): the presets and the installed correction with its summary.
/// `seats` is what the page's weights were, put back only when they are still what the step left (`seatsToReplace`).
struct RoomCorrectionSeatPresetEditState: Equatable, Sendable {
    var systemID: UUID?
    var projectID: UUID?
    var stamp: SystemCalibrationStamp
    var presets: [RoomCorrectionSeatPreset]
    var correction: RoomCorrectionConfiguration
    var summary: RoomCorrectionCalibrationSummary?
    var seats: [RoomCorrectionSeatPreset.Seat]
    var selectedDesignID: UUID?
    var seatsToReplace: [RoomCorrectionSeatPreset.Seat]?

    static func == (a: Self, b: Self) -> Bool {
        a.systemID == b.systemID && a.projectID == b.projectID && a.stamp == b.stamp && a.presets == b.presets
            && a.summary == b.summary && a.correction == b.correction
    }

    /// The pair to record for an action that went from `before` to `after`.
    static func step(before: Self, after: Self) -> (before: Self, after: Self) {
        guard before.seats != after.seats || before.selectedDesignID != after.selectedDesignID else { return (before, after) }
        var (from, to) = (before, after)
        from.seatsToReplace = after.seats
        to.seatsToReplace = before.seats
        return (from, to)
    }
}

extension RoomCorrectionProject {
    /// The project with the preset's weights. Positions the preset does not know are left out.
    fileprivate func seated(_ seats: [RoomCorrectionSeatPreset.Seat]) -> RoomCorrectionProject {
        var result = self
        for index in result.measurements.indices {
            let seat = seats.first { $0.id == result.measurements[index].id }
            result.measurements[index].included = seat?.included ?? false
            if let seat { result.measurements[index].weight = seat.weight }
        }
        return result
    }

    fileprivate var currentSeats: [RoomCorrectionSeatPreset.Seat] { measurements.map(RoomCorrectionSeatPreset.Seat.init) }

    fileprivate var seatPresetDesigns: [RoomCorrectionDesign] {
        (seatPresets ?? []).compactMap { preset in designs.first { $0.id == preset.designID } }
    }

    /// True when `design` was made from exactly these contributing weights (a moving-mic ID is not a position).
    fileprivate func hasSeats(of design: RoomCorrectionDesign) -> Bool {
        RoomCorrectionProject.design(design, madeFrom: currentSeats)
    }

    fileprivate static func design(_ design: RoomCorrectionDesign, madeFrom seats: [RoomCorrectionSeatPreset.Seat]) -> Bool {
        guard let recorded = design.sourcePositions else { return false }
        let contributing = seats.filter(\.contributes)
        return contributing.allSatisfy { seat in recorded.contains { $0.id == seat.id && $0.weight == seat.weight } }
            && !seats.contains { seat in !seat.contributes && recorded.contains { $0.id == seat.id } }
    }
}

extension RoomCorrectionProjectController {
    /// What must still hold when a design or switch that waited comes to write its result.
    private struct SeatPresetContext {
        let systemID: UUID?
        let switchRevision: Int
        let stamp: SystemCalibrationStamp
    }

    var seatPresets: [RoomCorrectionSeatPreset] { seatPresetsEnabled ? project?.seatPresets ?? [] : [] }
    /// A preset is being designed or switched, or the page is designing something else.
    var isSeatPresetBusy: Bool { seatPresetInProgress || isDesigning }

    // MARK: What the card shows

    /// Why `preset` must be redesigned before it plays, in plain words; empty when it is current. `stamp` is the live
    /// system's (`currentCalibrationStamp`), passed in so that a list computes it once.
    func seatPresetReasons(_ preset: RoomCorrectionSeatPreset, stamp: SystemCalibrationStamp? = nil) -> [String] {
        guard let project else { return ["No measurements are loaded."] }
        guard let design = project.designs.first(where: { $0.id == preset.designID }) else {
            return ["Its design was deleted."]
        }
        var reasons: [String] = []
        let known = Set(preset.seats.map(\.id)), present = Set(project.measurements.map(\.id))
        if !present.isSubset(of: known) { reasons.append("A position was added.") }
        if !known.isSubset(of: present) { reasons.append("A position was removed.") }
        if project.measurements.contains(where: { position in
            preset.seats.contains { $0.id == position.id && !$0.isSameMeasurement(as: position) }
        }) { reasons.append("A position was measured again.") }
        if !RoomCorrectionProject.design(design, madeFrom: preset.seats) {
            reasons.append("Its design was made with other weights.")
        }
        if preset.magnitudeSourceID != activeMagnitudeSourceID { reasons.append("The correction source changed.") }
        if everydayEnabled, (design.parameters.strength ?? 1) != correctionStrength {
            reasons.append("The correction strength changed.")
        }
        if let recorded = preset.stamp {
            let changes = (stamp ?? profiles.currentCalibrationStamp()).changes(from: recorded)
            reasons += changes.map { change in
                let text = change.reason
                return text.prefix(1).uppercased() + text.dropFirst() + (text.hasSuffix(".") ? "" : ".")
            }
        }
        return reasons
    }

    /// A target edit does not stop a preset: it keeps the target it was made with, and the card says so.
    func seatPresetTargetNote(_ preset: RoomCorrectionSeatPreset) -> String? {
        guard let used = project?.designs.first(where: { $0.id == preset.designID })?.target,
              let target = project?.target, used != target else { return nil }
        return "Made with the target \"\(used.name)\" as it was then. Redesign to use the current target."
    }

    func seatPresetStatus(_ preset: RoomCorrectionSeatPreset) -> RoomCorrectionSeatPresetStatus {
        guard let summary = profiles.playingCorrectionCalibration,
              summary.projectID == project?.id, summary.seatPresetID == preset.id else { return .idle }
        guard profiles.playingCorrection.enabled else { return .installedOff }
        return summary.activeDesignID == preset.designID ? .playing : .playingEarlierDesign
    }

    /// The preset `design` belongs to, for the calibration summary (deploying it from the design list counts too).
    func seatPreset(for design: RoomCorrectionDesign) -> RoomCorrectionSeatPreset? {
        seatPresets.first { $0.designID == design.id }
    }

    private var activeMagnitudeSourceID: UUID? {
        guard let source = magnitudeSource, source.active, magnitudeSourceAvailable() else { return nil }
        return source.id
    }

    // MARK: Actions

    /// Names the page's current weights and designs them with the page's current settings.
    @discardableResult
    func saveSeatPreset(
        name: String, kind: RoomCorrectionDesignKind, parameters: RoomCorrectionDesignParameters, now: Date = Date()
    ) async throws -> RoomCorrectionSeatPreset {
        try await whileSeatPresetBusy {
            let name = try availableSeatPresetName(name, except: nil)
            let preset = RoomCorrectionSeatPreset(
                name: name, createdAt: now, seats: [], kind: kind, parameters: parameters)
            return try await designSeatPreset(preset, now: now)
        }
    }

    /// Gives the preset the page's current weights and settings and designs it again. What plays does not change.
    @discardableResult
    func updateSeatPreset(
        id: UUID, kind: RoomCorrectionDesignKind, parameters: RoomCorrectionDesignParameters, now: Date = Date()
    ) async throws -> RoomCorrectionSeatPreset {
        try await whileSeatPresetBusy {
            var preset = try requiredSeatPreset(id)
            preset.kind = kind
            preset.parameters = parameters
            return try await designSeatPreset(preset, now: now)
        }
    }

    /// Designs the preset again from its own weights and settings, with today's measurements, system and target. The
    /// page then shows those weights; what plays does not change.
    @discardableResult
    func redesignSeatPreset(id: UUID, now: Date = Date()) async throws -> RoomCorrectionSeatPreset {
        try await whileSeatPresetBusy {
            let preset = try requiredSeatPreset(id)
            let before = try requiredProject()
            var seated = before.seated(preset.seats)
            guard seated.measurements.contains(where: { $0.included && $0.weight > 0 }) else {
                throw RoomCorrectionSeatPresetError.seatsGone
            }
            seated.aggregate = try aggregateOrNil(seated.measurements, generatedAt: now)
            seated.selectedDesignID = nil
            seated.modifiedAt = now
            try persistAndPublish(seated)
            do {
                return try await designSeatPreset(preset, now: now)
            } catch {
                putBack(before, ifStill: seated)
                throw error
            }
        }
    }

    /// Plays the preset's stored design through the page's verified deploy. A preset that is out of date is refused, a
    /// change of Playback System or setup while the design is verified refuses the write, and any failure puts the
    /// page back and leaves the playing correction as it was.
    func useSeatPreset(id: UUID, now: Date = Date()) async throws {
        try await whileSeatPresetBusy {
            let preset = try requiredSeatPreset(id)
            let context = seatPresetContext()
            try requireCurrent(preset, stamp: context.stamp)
            let before = try requiredProject()
            guard let design = before.designs.first(where: { $0.id == preset.designID }) else {
                throw RoomCorrectionSeatPresetError.notFound
            }
            var prepared = before
            if before.currentSeats != preset.seats || before.selectedDesignID != design.id {
                prepared = before.seated(preset.seats)
                prepared.aggregate = try aggregateOrNil(prepared.measurements, generatedAt: now)
                prepared.selectedDesignID = design.id
                prepared.modifiedAt = now
                try persistAndPublish(prepared)
            }
            do {
                await selectedVerificationSettled()
                if !design.effectiveKind.isLaneKind { _ = try await verificationOffMain(for: design) }
                // Nothing below waits: what is checked here is what is installed.
                try requireUnchanged(context)
                guard project == prepared else { throw RoomCorrectionProjectControllerError.designInputsChanged }
                try requireCurrent(preset, stamp: context.stamp)
                try deploySelectedDesign()
            } catch {
                putBack(before, ifStill: prepared)
                throw error
            }
        }
    }

    func renameSeatPreset(id: UUID, to name: String, now: Date = Date()) throws {
        guard !isSeatPresetBusy else { throw RoomCorrectionSeatPresetError.busy }
        var preset = try requiredSeatPreset(id)
        preset.name = try availableSeatPresetName(name, except: id)
        try storeSeatPreset(preset, now: now)
        if var summary = installedSeatPresetSummary(id) {
            summary.seatPresetName = preset.name
            profiles.setSelectedSystemRoomCorrectionCalibration(summary)
        }
    }

    /// Removes the preset. Its design stays in the design list, and if it is playing it keeps playing without a name.
    func deleteSeatPreset(id: UUID, now: Date = Date()) throws {
        guard !isSeatPresetBusy else { throw RoomCorrectionSeatPresetError.busy }
        _ = try requiredSeatPreset(id)
        var updated = try requiredProject()
        updated.seatPresets?.removeAll { $0.id == id }
        if updated.seatPresets?.isEmpty == true { updated.seatPresets = nil }
        updated.modifiedAt = now
        try persistAndPublish(updated)
        if var summary = installedSeatPresetSummary(id) {
            summary.seatPresetID = nil
            summary.seatPresetName = nil
            profiles.setSelectedSystemRoomCorrectionCalibration(summary)
        }
    }

    // MARK: Undo

    var seatPresetEditState: RoomCorrectionSeatPresetEditState {
        RoomCorrectionSeatPresetEditState(
            systemID: profiles.selectedSystemProfileID, projectID: project?.id, stamp: profiles.currentCalibrationStamp(),
            presets: seatPresets, correction: profiles.playingCorrection,
            summary: profiles.playingCorrectionCalibration, seats: project?.currentSeats ?? [],
            selectedDesignID: project?.selectedDesignID)
    }

    /// Puts one side of an undo step back: the exact correction that played, not a new design. Refused when the
    /// Playback System, its setup or the project is another one.
    func applySeatPresetEditState(_ target: RoomCorrectionSeatPresetEditState, now: Date = Date()) throws {
        guard seatPresetsEnabled else { throw RoomCorrectionSeatPresetError.off }
        guard !isSeatPresetBusy else { throw RoomCorrectionSeatPresetError.busy }
        let live = seatPresetEditState
        let current = try requiredProject()
        guard target.systemID == live.systemID, target.projectID == current.id, target.stamp == live.stamp else {
            throw RoomCorrectionSeatPresetError.systemChanged
        }
        let changesCorrection = target.correction != live.correction || target.summary != live.summary
        if changesCorrection, let summary = target.summary, summary.projectID == current.id,
           !current.designs.contains(where: { $0.id == summary.activeDesignID }) {
            throw RoomCorrectionSeatPresetError.undoUnavailable
        }
        var updated = current
        updated.seatPresets = target.presets.isEmpty ? nil : target.presets
        if target.seatsToReplace == live.seats, Set(target.seats.map(\.id)) == Set(live.seats.map(\.id)) {
            updated = updated.seated(target.seats)
            updated.aggregate = try aggregateOrNil(updated.measurements, generatedAt: now)
            updated.selectedDesignID = target.selectedDesignID.flatMap { id in
                updated.designs.contains { $0.id == id } ? id : nil
            }
        }
        updated.modifiedAt = now
        try persistAndPublish(updated)
        guard changesCorrection else { return }
        do {
            try profiles.replaceSelectedSystemRoomCorrection(target.correction, calibrationSummary: target.summary)
        } catch {
            putBack(current, ifStill: updated)
            throw error
        }
    }

    // MARK: Snapshots

    /// The stored preset design a configuration snapshot names, so a snapshot taken while one preset played can still
    /// be restored or compared after a switch to another. Asked only when no playing correction matches.
    func seatPresetCorrection(for reference: ConfigurationSnapshotCorrection) -> RoomCorrectionConfiguration? {
        guard let source = selectedSystemProject() else { return nil }
        for design in source.seatPresetDesigns {
            guard let configuration = design.deploymentConfiguration else { continue }
            let hash = seatPresetHashes[design.id] ?? ConfigurationSnapshotHash.hash(configuration)
            seatPresetHashes[design.id] = hash
            if hash == reference.sha256, ConfigurationSnapshotHash.reference(of: configuration)?.kind == reference.kind {
                return configuration
            }
        }
        return nil
    }

    /// A snapshot restore puts a preset's correction on the engine without storing it on the Playback System. This finds
    /// the summary that belongs to it, so the page, the Dashboard, a later save and a rate change name what really plays.
    func seatPresetSummary(for live: RoomCorrectionConfiguration) -> RoomCorrectionCalibrationSummary? {
        guard let source = selectedSystemProject() else { return nil }
        let design = source.seatPresetDesigns.first {
            $0.deploymentConfiguration.map { $0.filter == live.filter && $0.lanes == live.lanes } ?? false
        }
        return design.flatMap { try? deploymentSummary(for: $0, in: source) }
    }

    func connectSeatPresetLookups() {
        profiles.storedCorrectionLookup = { [weak self] in self?.seatPresetCorrection(for: $0) }
        profiles.seatPresetSummaryLookup = { [weak self] in self?.seatPresetSummary(for: $0) }
    }

    /// The selected Playback System's project, loaded when the page has not been opened yet; never another system's.
    private func selectedSystemProject() -> RoomCorrectionProject? {
        guard seatPresetsEnabled, let system = profiles.selectedSystemProfile else { return nil }
        let source = project?.playbackSystemID == system.id
            ? project : system.state.roomCorrectionCalibration.flatMap { try? store.load($0.projectID) }
        return source?.playbackSystemID == system.id ? source : nil
    }

    // MARK: Strength and rate changes with presets

    /// Before the installed design is made again at another strength, the page takes the weights it was made with, so
    /// that a preset saved or edited meanwhile never lends its weights to what plays.
    func showSeats(of design: RoomCorrectionDesign, now: Date = Date()) throws {
        guard seatPresetsEnabled, let current = try? requiredProject(), !current.hasSeats(of: design),
              let seated = try designSeats(design, in: current, now: now) else { return }
        var updated = seated
        updated.selectedDesignID = design.id
        updated.modifiedAt = now
        try persistAndPublish(updated)
    }

    /// `project` with the weights `design` was made with and their aggregate; nil when one of its positions is gone.
    func designSeats(
        _ design: RoomCorrectionDesign, in project: RoomCorrectionProject, sourceID: UUID? = nil, now: Date? = nil
    ) throws -> RoomCorrectionProject? {
        guard let recorded = design.sourcePositions else { return nil }
        let sourceID = sourceID ?? magnitudeSource?.id
        let seats = recorded.filter { $0.id != sourceID }
        guard !seats.isEmpty, seats.allSatisfy({ seat in project.measurements.contains { $0.id == seat.id } }) else {
            return nil
        }
        if project.hasSeats(of: design), let used = project.aggregate?.includedPositionIDs, Set(used) == Set(seats.map(\.id)) {
            return project
        }
        var result = project
        for index in result.measurements.indices {
            let seat = seats.first { $0.id == result.measurements[index].id }
            result.measurements[index].included = seat != nil
            if let seat { result.measurements[index].weight = seat.weight }
        }
        result.aggregate = try aggregateOrNil(
            result.measurements, generatedAt: now ?? project.aggregate?.generatedAt ?? design.createdAt)
        return result
    }

    /// Points the preset of `old` at `new`, the same weights at another strength. Returns the preset as it was, for
    /// `putBackSeatPreset` when the new design is not installed after all.
    func moveSeatPreset(from old: RoomCorrectionDesign, to new: RoomCorrectionDesign) throws -> RoomCorrectionSeatPreset? {
        guard let previous = seatPreset(for: old), RoomCorrectionProject.design(new, madeFrom: previous.seats) else {
            return nil
        }
        var moved = previous
        moved.designID = new.id
        try storeSeatPreset(moved, now: new.createdAt)
        return previous
    }

    func putBackSeatPreset(_ previous: RoomCorrectionSeatPreset?) {
        guard let previous, seatPresets.contains(where: { $0.id == previous.id }) else { return }
        try? storeSeatPreset(previous, now: Date())
    }

    // MARK: Helpers

    private func whileSeatPresetBusy<T>(_ work: () async throws -> T) async throws -> T {
        guard seatPresetsEnabled else { throw RoomCorrectionSeatPresetError.off }
        guard !isSeatPresetBusy else { throw RoomCorrectionSeatPresetError.busy }
        seatPresetInProgress = true
        defer { seatPresetInProgress = false }
        return try await work()
    }

    /// Designs the page's current weights for `preset` and stores it, new or replaced. The earlier design is kept in
    /// the design list, because it may still be playing.
    private func designSeatPreset(_ preset: RoomCorrectionSeatPreset, now: Date) async throws -> RoomCorrectionSeatPreset {
        let start = try requiredProject()
        guard start.measurements.contains(where: { $0.included && $0.weight > 0 }) else {
            throw RoomCorrectionSeatPresetError.noWeightedSeat
        }
        var result = preset
        result.seats = start.currentSeats
        result.parameters.strength = nil
        result.stamp = nil
        result.magnitudeSourceID = activeMagnitudeSourceID
        let context = seatPresetContext()
        let design = try await generateKindDesign(
            kind: preset.kind, parameters: result.parameters, name: preset.name, createdAt: now)
        do {
            try requireUnchanged(context)
            // The revision check inside the design guards the inputs; nothing has waited since it stored the design.
            guard activeMagnitudeSourceID == result.magnitudeSourceID else {
                throw RoomCorrectionProjectControllerError.designInputsChanged
            }
            result.designID = design.id
            result.stamp = context.stamp
            try storeSeatPreset(result, now: now)
        } catch {
            if project?.designs.contains(where: { $0.id == design.id }) == true, (try? requiredProject()) != nil {
                try? deleteDesign(id: design.id)
            }
            throw error
        }
        return result
    }

    private func seatPresetContext() -> SeatPresetContext {
        SeatPresetContext(
            systemID: profiles.selectedSystemProfileID, switchRevision: profiles.systemSwitchRevision,
            stamp: profiles.currentCalibrationStamp())
    }

    /// The write is for the Playback System and setup the work began with. A local check until #1052's shared
    /// `requireSystemSelected(_:)` is on `main` (E10 G2).
    private func requireUnchanged(_ context: SeatPresetContext) throws {
        guard profiles.selectedSystemProfileID == context.systemID,
              profiles.systemSwitchRevision == context.switchRevision,
              profiles.currentCalibrationStamp() == context.stamp else {
            throw RoomCorrectionSeatPresetError.systemChanged
        }
    }

    private func requireCurrent(_ preset: RoomCorrectionSeatPreset, stamp: SystemCalibrationStamp) throws {
        let reasons = seatPresetReasons(preset, stamp: stamp)
        guard reasons.isEmpty else {
            throw RoomCorrectionSeatPresetError.outOfDate(name: preset.name, reasons: reasons)
        }
    }

    private func requiredSeatPreset(_ id: UUID) throws -> RoomCorrectionSeatPreset {
        guard seatPresetsEnabled else { throw RoomCorrectionSeatPresetError.off }
        guard let preset = try requiredProject().seatPresets?.first(where: { $0.id == id }) else {
            throw RoomCorrectionSeatPresetError.notFound
        }
        return preset
    }

    private func storeSeatPreset(_ preset: RoomCorrectionSeatPreset, now: Date) throws {
        var updated = try requiredProject()
        var presets = updated.seatPresets ?? []
        if let index = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        updated.seatPresets = presets
        updated.modifiedAt = now
        try persistAndPublish(updated)
    }

    private func availableSeatPresetName(_ proposed: String, except id: UUID?) throws -> String {
        let name = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw RoomCorrectionSeatPresetError.emptyName }
        if let other = seatPresets.first(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            throw RoomCorrectionSeatPresetError.nameInUse(other.name)
        }
        return name
    }

    private func installedSeatPresetSummary(_ id: UUID) -> RoomCorrectionCalibrationSummary? {
        guard let summary = profiles.selectedSystemProfile?.state.roomCorrectionCalibration,
              summary.seatPresetID == id, summary.projectID == project?.id else { return nil }
        return summary
    }

    /// Puts the page's project back unless something else changed it since.
    private func putBack(_ before: RoomCorrectionProject, ifStill prepared: RoomCorrectionProject) {
        guard project == prepared, before != prepared else { return }
        do { try persistAndPublish(before) } catch { lastErrorDescription = error.localizedDescription }
    }
}

extension ProductProfileController {
    /// The correction on the engine, or the stored one until the engine has been given it (at launch).
    var playingCorrection: RoomCorrectionConfiguration {
        let live = engine.roomCorrectionConfiguration
        return live.filter != nil || live.lanes != nil ? live : selectedSystemProfile?.state.roomCorrection ?? live
    }

    /// The calibration summary of `playingCorrection`. Normally the stored one; after a snapshot restore the
    /// engine can hold another correction, and then it is that preset's, or the stored one without a preset name.
    var playingCorrectionCalibration: RoomCorrectionCalibrationSummary? {
        guard let state = selectedSystemProfile?.state else { return nil }
        let live = playingCorrection
        guard live.filter != state.roomCorrection.filter || live.lanes != state.roomCorrection.lanes else {
            return state.roomCorrectionCalibration
        }
        if let found = seatPresetSummaryLookup?(live) { return found }
        var summary = state.roomCorrectionCalibration
        summary?.seatPresetID = nil
        summary?.seatPresetName = nil
        return summary
    }
}

extension RoomCorrectionDesign {
    /// The configuration a deploy of this design installs, or nil when it has none.
    fileprivate var deploymentConfiguration: RoomCorrectionConfiguration? {
        if effectiveKind.isLaneKind {
            return laneInstall.map { RoomCorrectionConfiguration(enabled: true, lanes: $0) }
        }
        return (try? deploymentFilter()).map { RoomCorrectionConfiguration(enabled: true, filter: $0) }
    }
}
