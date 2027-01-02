import Foundation

// E8 S6: the view model behind the routing and crossover editor. Pure value logic on a `SpeakerRoutingConfiguration`:
// templates, edits, validation messages and plotted responses. No Core Audio and no engine access; the view hands the
// finished configuration to the engine through `onCommit`. Plots call the same core filter design the graph stages use,
// so the plotted response equals the prediction at the device rate.

@MainActor
final class SpeakerRoutingEditorModel: ObservableObject {
    @Published private(set) var configuration: SpeakerRoutingConfiguration
    @Published var context: SpeakerRoutingContext

    /// E8 B3: linearisations taken off a way for the A side of an A/B, keyed by way. Session-only: the configuration
    /// holds nil while a way is bypassed, so nothing stale ever reaches a saved profile or the engine.
    @Published private(set) var bypassedLinearisations: [UUID: RoutedWayLinearisation] = [:]

    /// E8 S15: the alignment last accepted, kept so it can be reverted and verified. Session-only.
    @Published private(set) var alignmentRecord: SpeakerRoutingAlignmentRecord?

    /// E9 S9: the active-speaker failsafe. When set (the view sets it under `e9.output-protection`), an edit that
    /// would leave an any-way crossover on the macOS default output is refused and `failsafeRefusal` says why.
    var failsafe: (defaultOutputUID: () -> String?, devices: () -> [AudioOutputDevice])?
    @Published private(set) var failsafeRefusal: String?

    private func failsafeBlocks(_ next: SpeakerRoutingConfiguration) -> Bool {
        guard let failsafe, !onlyNamesFullRange(next) else { failsafeRefusal = nil; return false }
        let verdict = ActiveSpeakerFailsafe.verdict(
            next, defaultOutputUID: failsafe.defaultOutputUID(), devices: failsafe.devices())
        // E36 S13 (G78): separate drivers are offered the driver, never another Mac output.
        failsafeRefusal = ActiveSpeakerFailsafe.message(
            verdict, launch: false, separateDrivers: !ActiveSpeakerFailsafe.separateDriverUIDs(next).isEmpty)
        return !verdict.isSafe
    }

    /// E36 S13: confirming that a speaker's one driver, untyped or guessed full range, is full range changes nothing
    /// that plays, and normal capture needs it on the default output, so the default-output failsafe does not hold it
    /// back. A tweeter, midrange or woofer, a split speaker and any other difference are still held.
    private func onlyNamesFullRange(_ next: SpeakerRoutingConfiguration) -> Bool {
        let named = Set(next.speakers.flatMap(\.ways)
            .filter { $0.role == .fullRange && $0.roleInferred != true }.map(\.id))
        var expected = configuration
        var changed = false
        for s in expected.speakers.indices {
            guard let way = ActiveSpeakerFailsafe.onlyMainWay(of: expected.speakers[s]), named.contains(way.id),
                  way.role == nil || (way.role == .fullRange && way.roleInferred == true),
                  let w = expected.speakers[s].ways.firstIndex(where: { $0.id == way.id }) else { continue }
            expected.speakers[s].ways[w].confirmDriverType(as: .fullRange)
            changed = true
        }
        if context.enforceDriverRoles { expected = expected.applyingProtectionDefaults() }
        return changed && expected == next
    }

    /// E8 S12: why the last edit was refused by the driver-role rule, nil when it was not. Nothing was published.
    @Published private(set) var roleRefusal: String?

    /// E38 S10: bumped when a phase-compensation design the editor asked for is ready.
    @Published private(set) var phaseDesignRevision = 0

    /// True when the edit would leave a way with a role breaking its high-pass rule that was not already broken.
    private func roleBlocks(_ next: SpeakerRoutingConfiguration) -> Bool {
        guard context.enforceDriverRoles else { roleRefusal = nil; return false }
        let rate = context.sampleRate
        let existing = configuration.driverRoleErrors + configuration.boostErrors(sampleRate: rate)
        let added = (next.driverRoleErrors + next.boostErrors(sampleRate: rate)).filter { !existing.contains($0) }
            + next.newBoostsBelowNormalLimit(over: configuration, sampleRate: rate)
        roleRefusal = added.first.map { "Not applied. " + Self.describe($0) }
        return !added.isEmpty
    }

    /// Called after every edit with the new configuration. The view wires this to the engine.
    var onCommit: ((SpeakerRoutingConfiguration) -> Void)?

    /// E8 A5: what the live session supplies besides the rate and lane counts. The profile's sub count is the floor of
    /// `context.subwoofers`; the lane names label new speakers; bass management gates the first/last subwoofer.
    private(set) var profileSubwoofers: Int
    private(set) var programLaneNames: [String] = []
    private(set) var bassManagementEnabled: Bool?

    init(
        configuration: SpeakerRoutingConfiguration = SpeakerRoutingConfiguration(enabled: false),
        context: SpeakerRoutingContext
    ) {
        self.configuration = configuration
        self.context = context
        self.profileSubwoofers = context.subwoofers
    }

    /// E8 A5: follows the live profile, layout and device rate without re-creating the model. Commits nothing.
    func updateContext(
        programLanes: Int, profileSubwoofers: Int, sampleRate: Double,
        programLaneNames: [String] = [], bassManagementEnabled: Bool? = nil, lowLatency: Bool = false
    ) {
        self.profileSubwoofers = profileSubwoofers
        self.programLaneNames = programLaneNames
        self.bassManagementEnabled = bassManagementEnabled
        var next = context
        next.programLanes = programLanes
        next.sampleRate = sampleRate
        next.lowLatency = lowLatency
        next.subwoofers = max(profileSubwoofers, configuration.subwooferSourceCount)
        if next != context { context = next }
    }

    /// E8 A5: puts back the engine's configuration after a refused commit. Does not call `onCommit`; bypassed
    /// linearisations of ways that no longer exist are dropped.
    func revert(to configuration: SpeakerRoutingConfiguration) {
        self.configuration = configuration
        let ways = Set(configuration.speakers.flatMap { $0.ways.map(\.id) })
        bypassedLinearisations = bypassedLinearisations.filter { ways.contains($0.key) }
        refreshSubwoofers()
    }

    private func refreshSubwoofers() {
        let count = max(profileSubwoofers, configuration.subwooferSourceCount)
        if context.subwoofers != count { context.subwoofers = count }
    }

    // MARK: Whole-configuration edits

    func replace(_ incoming: SpeakerRoutingConfiguration) {
        var configuration = context.enforceDriverRoles ? incoming.applyingProtectionDefaults() : incoming
        // A template or an imported file numbers its lanes by the layout being edited but does not carry it (E39 G23).
        if configuration.programLayout == nil { configuration.programLayout = self.configuration.programLayout }
        if failsafeBlocks(configuration) || roleBlocks(configuration) { return }
        self.configuration = configuration
        refreshSubwoofers()
        onCommit?(configuration)
    }

    /// E9 S8 (G28): applies a routing imported from an interchange file. Returns the note to show when the active-speaker
    /// failsafe refused it (nothing was applied), nil when it went through.
    func applyImportedRouting(_ routing: SpeakerRoutingConfiguration) -> String? {
        replace(routing)
        guard let refusal = failsafeRefusal else { return nil }
        return "The imported routing was not applied. " + refusal
    }

    func setEnabled(_ enabled: Bool) {
        mutate { $0.enabled = enabled }
    }

    /// Builds a template into the configuration (keeping `enabled`). False when the inputs do not fit the template.
    @discardableResult
    func applyTemplate(
        _ template: SpeakerRoutingTemplate,
        mains: [SpeakerRoutingTemplate.Main],
        subs: [PhysicalOutputEndpoint] = [],
        crossoverHz: [Double] = [],
        family: CrossoverCore.Family = .linkwitzRiley,
        order: Int = 4
    ) -> Bool {
        guard var built = template.build(
            mains: mains, subs: subs, crossoverHz: crossoverHz, family: family, order: order) else { return false }
        built.enabled = configuration.enabled
        if failsafeBlocks(built) || roleBlocks(built) { return false }
        replace(built)
        return true
    }

    /// The template the current configuration still has the shape of (nil when customised or empty).
    var currentTemplate: SpeakerRoutingTemplate? { SpeakerRoutingTemplate.detect(configuration) }

    /// E8 A1: builds a template onto one device, assigning outputs in channel order (mains first, low way to high, then
    /// subs) with the template's default corners.
    @discardableResult
    func applyTemplate(
        _ template: SpeakerRoutingTemplate, deviceUID: String,
        family: CrossoverCore.Family = .linkwitzRiley, order: Int = 4
    ) -> Bool {
        var channel: UInt32 = 0
        func next() -> PhysicalOutputEndpoint {
            defer { channel += 1 }
            return PhysicalOutputEndpoint(deviceUID: deviceUID, channelIndex: channel)
        }
        let names = ["Left", "Right"]
        let mains = (0..<min(2, context.programLanes)).map { lane in
            SpeakerRoutingTemplate.Main(
                lane: lane, name: names[lane], endpoints: (0..<template.waysPerMain).map { _ in next() })
        }
        let subs = (0..<context.subwoofers).map { _ in next() }
        return applyTemplate(
            template, mains: mains, subs: subs, crossoverHz: template.defaultCrossoverHz, family: family, order: order)
    }

    // MARK: Speakers and ways

    func addSpeaker(name: String, source: RoutingSource, endpoint: PhysicalOutputEndpoint) {
        mutate { $0.speakers.append(RoutedSpeaker(
            name: name, source: source, ways: [RoutedWay(name: name, endpoint: endpoint)])) }
    }

    /// Removes a speaker. Refused for the last speaker while routing is enabled (the engine would refuse an enabled
    /// routing with no speakers); a subwoofer speaker goes through `removeSubwoofer` so the sub sources stay contiguous.
    @discardableResult
    func removeSpeaker(_ id: UUID) -> Bool {
        guard removeSpeakerBlockReason(id) == nil,
              let speaker = configuration.speakers.first(where: { $0.id == id }) else { return false }
        if speaker.source.kind == .sub { return removeSubwoofer(index: speaker.source.index) == .done }
        mutate { $0.speakers.removeAll { $0.id == id } }
        return true
    }

    func removeSpeakerBlockReason(_ id: UUID) -> String? {
        guard let speaker = configuration.speakers.first(where: { $0.id == id }) else { return "Unknown speaker." }
        if configuration.enabled, configuration.speakers.count == 1 {
            return "Turn off the routing matrix to remove the last speaker."
        }
        if speaker.source.kind == .sub { return subwooferRemoveBlockReason(index: speaker.source.index) }
        return nil
    }

    func setSource(_ source: RoutingSource, speaker id: UUID) {
        mutateSpeaker(id) { $0.source = source }
    }

    /// Adds a way (up to `RoutedSpeaker.maxWays`). False at the limit or for an unknown speaker.
    @discardableResult
    func addWay(speaker id: UUID, endpoint: PhysicalOutputEndpoint) -> Bool {
        guard let speaker = configuration.speakers.first(where: { $0.id == id }),
              speaker.ways.count < RoutedSpeaker.maxWays else { return false }
        mutateSpeaker(id) { $0.ways.append(RoutedWay(name: "\($0.name) \($0.ways.count + 1)", endpoint: endpoint)) }
        return true
    }

    /// Removes a way; a speaker keeps at least one.
    @discardableResult
    func removeWay(_ wayID: UUID, speaker id: UUID) -> Bool {
        guard let speaker = configuration.speakers.first(where: { $0.id == id }), speaker.ways.count > 1 else { return false }
        mutateSpeaker(id) { $0.ways.removeAll { $0.id == wayID } }
        return true
    }

    func editWay(_ wayID: UUID, speaker id: UUID, _ change: (inout RoutedWay) -> Void) {
        mutateSpeaker(id) { speaker in
            guard let index = speaker.ways.firstIndex(where: { $0.id == wayID }) else { return }
            change(&speaker.ways[index])
        }
    }

    enum Edge { case highPass, lowPass }

    /// Sets (or with nil clears) one filter. A spec whose order the family does not offer snaps to the nearest order.
    func setFilter(_ spec: CrossoverCore.FilterSpec?, edge: Edge, way: UUID, speaker: UUID) {
        var fixed = spec
        if let s = spec, !s.family.orders.contains(s.order) {
            let orders = s.family.orders
            fixed?.order = orders.min { abs($0 - s.order) < abs($1 - s.order) } ?? s.order
        }
        editWay(way, speaker: speaker) {
            if edge == .highPass { $0.highPass = fixed } else { $0.lowPass = fixed }
        }
    }

    func addEQ(_ section: RoutingEQSection, way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) {
            if $0.eq.count < Int(N60_PEQ_MAX_SECTIONS) { $0.eq.append(section) }
        }
    }

    func removeEQ(at index: Int, way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) { if $0.eq.indices.contains(index) { $0.eq.remove(at: index) } }
    }

    // MARK: Driver linearisation (E8 B3)

    enum LinearisationState: Equatable { case none, active, bypassed }

    /// One selectable driver: a way and the speaker that owns it. Feeds the Measurement Lab way picker.
    struct DriverChoice: Identifiable, Equatable {
        var id: UUID { wayID }
        var speakerID: UUID
        var wayID: UUID
        var source: RoutingSource
        var title: String
    }

    var driverChoices: [DriverChoice] {
        configuration.speakers.flatMap { speaker in
            speaker.ways.map { way in
                DriverChoice(
                    speakerID: speaker.id, wayID: way.id, source: speaker.source,
                    title: [speaker.name, way.name].filter { !$0.isEmpty }.joined(separator: " / "))
            }
        }
    }

    static func driverChoices(_ configuration: SpeakerRoutingConfiguration) -> [DriverChoice] {
        let model = SpeakerRoutingEditorModel(configuration: configuration, context: SpeakerRoutingContext(
            programLanes: 2, subwoofers: 0, sampleRate: 48_000))
        return model.driverChoices
    }

    func linearisationState(_ wayID: UUID) -> LinearisationState {
        if bypassedLinearisations[wayID] != nil { return .bypassed }
        let linearised = configuration.speakers.contains { $0.ways.contains { $0.id == wayID && $0.linearisation != nil } }
        return linearised ? .active : .none
    }

    /// Stores a near-field measurement on a way (the explicit user action; captures never deploy themselves). A fresh
    /// apply replaces any bypassed one. False for an unknown way.
    @discardableResult
    func applyLinearisation(_ linearisation: RoutedWayLinearisation, way wayID: UUID) -> Bool {
        guard let speaker = speakerID(ofWay: wayID) else { return false }
        bypassedLinearisations[wayID] = nil
        editWay(wayID, speaker: speaker) { $0.linearisation = linearisation }
        return true
    }

    /// Takes the linearisation off a way for good (also forgetting a bypassed one).
    func removeLinearisation(way wayID: UUID) {
        guard let speaker = speakerID(ofWay: wayID) else { return }
        bypassedLinearisations[wayID] = nil
        editWay(wayID, speaker: speaker) { $0.linearisation = nil }
    }

    /// A/B: true plays the way without its linearisation (A), false restores it (B). The measurement is kept in the
    /// model while bypassed. No-op for a way that has none.
    func setLinearisationBypassed(_ bypassed: Bool, way wayID: UUID) {
        guard let speaker = speakerID(ofWay: wayID) else { return }
        if bypassed {
            guard let current = configuration.speakers.first(where: { $0.id == speaker })?
                .ways.first(where: { $0.id == wayID })?.linearisation else { return }
            bypassedLinearisations[wayID] = current
            editWay(wayID, speaker: speaker) { $0.linearisation = nil }
        } else if let kept = bypassedLinearisations[wayID] {
            bypassedLinearisations[wayID] = nil
            editWay(wayID, speaker: speaker) { $0.linearisation = kept }
        }
    }

    /// Applies the newest qualified Lab driver capture for a way, searching `sessions` newest first.
    @discardableResult
    func applyLabCapture(
        wayID: UUID, sessions: [SpeakerMeasurementLabSession]
    ) throws -> SpeakerMeasurementLabDriverCaptureResult {
        var failure: Error = SpeakerMeasurementLabDriverCaptureError.protocolRequired
        for session in sessions.sorted(by: { $0.modifiedAt > $1.modifiedAt }) {
            do {
                let result = try SpeakerMeasurementLabDriverCaptureAdapter().analyze(session: session, wayID: wayID)
                _ = applyLinearisation(result.linearisation, way: wayID)
                return result
            } catch SpeakerMeasurementLabDriverCaptureError.protocolRequired {
                continue
            } catch { failure = error }
        }
        throw failure
    }

    private func speakerID(ofWay wayID: UUID) -> UUID? {
        configuration.speakers.first { $0.ways.contains { $0.id == wayID } }?.id
    }

    // MARK: Matrix

    /// Sets the gain of the raw entry (source to output); adds it if absent.
    func setMatrixGain(source: RoutingSource, output: PhysicalOutputEndpoint, gain: Double) {
        mutate {
            if let index = $0.matrix.firstIndex(where: { $0.source == source && $0.output == output }) {
                $0.matrix[index].gain = gain
            } else {
                $0.matrix.append(RoutingMatrixEntry(source: source, output: output, gain: gain))
            }
        }
    }

    func removeMatrixEntry(source: RoutingSource, output: PhysicalOutputEndpoint) {
        mutate { $0.matrix.removeAll { $0.source == source && $0.output == output } }
    }

    /// One row of the matrix grid: each source against each output lane, with the gain a way or raw entry gives it.
    struct MatrixCell: Equatable {
        var source: RoutingSource
        var output: PhysicalOutputEndpoint
        /// Linear gain of a raw entry, nil when none. Way feeds are fixed at unity and shown, not edited here.
        var rawGain: Double?
        var fedByWay: Bool
    }

    var matrixSources: [RoutingSource] {
        (0..<max(0, context.programLanes)).map { RoutingSource.program($0) }
            + (0..<max(0, context.subwoofers)).map { RoutingSource.sub($0) }
    }

    var matrixCells: [[MatrixCell]] {
        let outputs = configuration.outputEndpoints
        return matrixSources.map { source in
            outputs.map { output in
                MatrixCell(
                    source: source, output: output,
                    rawGain: configuration.matrix.first { $0.source == source && $0.output == output }?.gain,
                    fedByWay: configuration.speakers.contains {
                        $0.source == source && $0.ways.contains { $0.endpoint == output }
                    })
            }
        }
    }

    // MARK: Validation

    var validation: SpeakerRoutingValidation { configuration.validate(in: context) }

    /// Plain-language lines for the validation result, errors first.
    var messages: [String] {
        let v = validation
        return v.errors.map(Self.describe) + v.warnings.filter { !isAcknowledged($0) }.map(Self.describe)
    }

    // MARK: Clock check (E8 S16, G10)

    /// Clock warnings the user has acknowledged, keyed by speaker and device set. Stored with the routing (G27, so a
    /// reopened profile does not ask again): a changed device set is a new key, so it asks again.
    private var acknowledgedClockKeys: Set<String> { Set(configuration.acknowledgedClockKeys) }

    private static func clockKey(speaker: String, devices: [String]) -> String { speaker + "|" + devices.joined(separator: ",") }

    private func isAcknowledged(_ warning: SpeakerRoutingWarning) -> Bool {
        guard case .speakerAcrossDevices(let speaker, let devices) = warning else { return false }
        return acknowledgedClockKeys.contains(Self.clockKey(speaker: speaker, devices: devices))
    }

    /// Speakers whose ways span devices and that the user has not yet acknowledged.
    var pendingClockWarnings: [SpeakerRoutingWarning] {
        validation.warnings.filter { if case .speakerAcrossDevices = $0 { return !isAcknowledged($0) } else { return false } }
    }

    /// Records that the user has read the clock warning for every speaker that spans devices now.
    func acknowledgeClockWarnings() {
        var keys = acknowledgedClockKeys
        for case .speakerAcrossDevices(let speaker, let devices) in validation.warnings {
            keys.insert(Self.clockKey(speaker: speaker, devices: devices))
        }
        guard keys != acknowledgedClockKeys else { return }
        var next = configuration
        next.acknowledgedClockKeys = keys.sorted()
        configuration = next
        onCommit?(next)
    }

    static func describe(_ error: SpeakerRoutingError) -> String {
        switch error {
        case .noSpeakers: return "Add at least one speaker."
        case .speakerWayCount(let speaker, let count):
            return "\(speaker) has \(count) ways; a speaker needs 1 to \(RoutedSpeaker.maxWays)."
        case .sourceOutOfRange(let source):
            return "\(sourceName(source)) is not available in the current layout."
        case .endpointReused(let endpoint):
            return "Output channel \(endpoint.channelIndex + 1) is used by more than one way."
        case .channelCap(let lanes):
            return "The routing needs \(lanes) lanes; the limit is \(SpeakerRoutingConfiguration.maxGraphLanes)."
        case .invalidFilter(let way, let reason):
            return "\(way): the filter \(reason) is not valid at this sample rate."
        case .invalidTrim(let way): return "\(way): trim must be between -60 and +24 dB."
        case .invalidDelay(let way): return "\(way): delay must be zero or more."
        case .invalidEQ(let way): return "\(way): an EQ section is out of range."
        case .invalidLimiter(let way): return "\(way): a limiter setting is out of range."
        case .invalidLinearisation(let way): return "\(way): the driver measurement for linearization is not usable."
        case .matrixGainOutOfRange: return "A matrix gain is out of range."
        case .tooManyEntries(let endpoint):
            return "Output channel \(endpoint.channelIndex + 1) has more than \(N60_ROUTE_MAX_ENTRIES) feeds."
        case .invalidSampleRate: return "The device sample rate is not valid."
        case .driverHighPassMissing(let way, let role, let safe):
            return "\(way): a \(role.displayName.lowercased()) needs a high-pass; it is not safe below \(Int(safe)) Hz."
        case .driverHighPassBelowSafe(let way, let corner, let safe):
            return "\(way): the high-pass at \(Int(corner)) Hz is below the driver's lowest safe frequency of \(Int(safe)) Hz."
        case .driverHighPassTooGentle(let way, let corner, let safe):
            return "\(way): a first-order high-pass at \(Int(corner)) Hz is too gentle; use at least \(Int(2 * safe)) Hz or a steeper slope."
        case .boostTooHigh(let way, let db, let hz):
            return "\(way): trim and EQ add \(Int(db.rounded())) dB at \(Int(hz)) Hz; the limit is +\(Int(RoutingBoostGuard.errorDB)) dB."
        case .boostBelowSafe(let way, let db, let hz, let safe):
            return "\(way): the EQ boosts \(String(format: "%.1f", db)) dB at \(Int(hz)) Hz, below the driver's lowest safe frequency of \(Int(safe)) Hz."
        case .invalidPowerLimit(let way): return "\(way): the long-term power limit is out of range."
        case .invalidLinkwitz(let way): return "\(way): the Linkwitz transform needs frequencies from 1 Hz to 0.49 of the sample rate and Q from 0.1 to 20."
        case .invalidImportedFIR(let way, let reason): return "\(way): the imported FIR is not usable: \(reason)."
        case .importedFIRConflict(let way):
            return "\(way): an imported FIR cannot be used with a linear-phase or phase-compensated crossover or a driver linearization; clear one of them."
        case .importedFIRLatency(let way, let ms):
            return "\(way): the imported FIR would add \(Int(ms.rounded())) ms of latency to every output; the limit is \(Int(RoutingImportedFIR.maxLatencyMilliseconds)) ms."
        }
    }

    static func describe(_ warning: SpeakerRoutingWarning) -> String {
        switch warning {
        case .bandGap(let speaker, let lower, let upper):
            return "\(speaker): nothing covers \(Int(lower)) to \(Int(upper)) Hz."
        case .bandOverlap(let speaker, let lower, let upper):
            return "\(speaker): ways overlap between \(Int(upper)) and \(Int(lower)) Hz."
        case .firRealisedAsIIR(let way):
            return "\(way): linear-phase is off in low-latency mode; it plays as its minimum-phase equivalent."
        case .unroutedSource(let source):
            return "\(sourceName(source)) feeds nothing."
        case .linearisationSkipped(let way, let reason):
            switch reason {
            case .lowLatencyMode: return "\(way): driver linearization is off in low-latency mode."
            case .latencyCap(let ms):
                return "\(way): driver linearization skipped; it would add \(Int(ms)) ms of latency to every output."
            case .designFailed: return "\(way): driver linearization could not be designed from this measurement."
            }
        case .speakerAcrossDevices(let speaker, let devices):
            return "\(speaker): its ways are on \(devices.count) devices (\(devices.joined(separator: ", "))). "
                + "The crossover phase depends on drift compensation unless the devices share a word clock."
        case .importedFIRSkipped(let way):
            return "\(way): the imported FIR is off in low-latency mode."
        case .boostHigh(let way, let db, let hz):
            return "\(way): trim and EQ add \(Int(db.rounded())) dB at \(Int(hz)) Hz; above +\(Int(RoutingBoostGuard.errorDB)) dB is refused."
        case .phaseCompensationSkipped(let speaker, let reason):
            return "\(speaker): " + describe(reason)
        }
    }

    /// E38 S10: why a phase-compensated speaker plays minimum phase.
    static func describe(_ reason: PhaseCompensationSkipReason) -> String {
        switch reason {
        case .unavailable: return "phase compensation is not available in this session yet; the crossover plays minimum phase."
        case .lowLatency: return "phase compensation is off in low-latency or Video mode; the crossover plays minimum phase."
        case .designing: return "the phase compensation is being designed; minimum phase plays until it is ready."
        case .overBudget(let ms?):
            return String(format: "phase compensation needs %.0f ms, more than the latency budget; the crossover plays minimum phase.", ms)
        case .overBudget(nil):
            return "phase compensation needs more latency than the largest budget allows; the crossover plays minimum phase."
        case .tooLong:
            return "the phase compensation with the driver linearization is longer than the FIR engine takes; the crossover plays minimum phase."
        case .designFailed: return "phase compensation could not be designed for these crossovers; the crossover plays minimum phase."
        }
    }

    static func sourceName(_ source: RoutingSource) -> String {
        source.kind == .program ? "Program lane \(source.index + 1)" : "Subwoofer \(source.index + 1)"
    }

    // MARK: Plots

    /// E21 S15 part 3g (G107): one way's inputs for the core's way response (crossover filters, driver EQ, Linkwitz
    /// transform, imported FIR, trim and polarity); nil when a crossover design fails. A FIR is skipped in low-latency
    /// mode, as it is in the played graph.
    private func coreWay(_ way: RoutedWay, frequencies: [Double]) -> RoutingResponseCore.Way? {
        let rate = context.sampleRate
        guard let sections = RoutingResponseCore.filterSections(highPass: way.highPass, lowPass: way.lowPass,
                                                                sampleRate: rate) else { return nil }
        var core = RoutingResponseCore.Way()
        core.sections = sections
        // E8 A5: a linear-phase way plays the cascade's magnitude with the shared delay removed, so its drawn phase is zero.
        core.zeroPhaseFilters = way.realisation == .fir
        // E8 S16 (G28): the driver EQ and the Linkwitz transform shape the plotted way as they do the played one.
        core.bands = way.eq.map { RoutingResponseCore.band($0, skip: !(0...8).contains($0.type)) }
        if let lt = way.linkwitz, lt.isValid(sampleRate: rate) { core.linkwitz = lt }
        // G29: an imported FIR plays unless low-latency mode skips it; its response is cached per way and frequency.
        if let fir = way.importedFIR, !context.lowLatency, fir.problem(graphRate: rate) == nil {
            core.fir = firResponses(fir, wayID: way.id, frequencies: frequencies)
        }
        core.gainDB = way.trimDB
        core.inverted = way.polarityInverted
        return core
    }

    /// Complex response of one way at each of `frequencies`, from the core.
    func wayResponses(_ way: RoutedWay, frequencies: [Double]) -> (re: [Double], im: [Double])? {
        guard let core = coreWay(way, frequencies: frequencies) else { return nil }
        return RoutingResponseCore.ways([core], sampleRate: context.sampleRate, frequencies: frequencies)
    }

    /// Complex response of one way at `hz`.
    func wayResponse(_ way: RoutedWay, atHz hz: Double) -> (re: Double, im: Double)? {
        wayResponses(way, frequencies: [hz]).map { ($0.re[0], $0.im[0]) }
    }

    /// Cached imported-FIR responses (G29), per way. An entry holds the file it was computed from and is dropped when the
    /// way's file differs (array equality is a pointer check while the taps share storage). Bounded, so a long session
    /// never grows it without limit.
    private var firCache: [UUID: (fir: RoutingImportedFIR, values: [Double: (re: Double, im: Double)])] = [:]

    private func firResponses(_ fir: RoutingImportedFIR, wayID: UUID,
                              frequencies: [Double]) -> (re: [Double], im: [Double]) {
        var entry = firCache[wayID] ?? (fir, [:])
        if entry.fir != fir || entry.values.count > 4_096 { entry = (fir, [:]) }
        var missing: [Double] = []
        for hz in frequencies where entry.values[hz] == nil && !missing.contains(hz) { missing.append(hz) }
        if !missing.isEmpty {
            let computed = fir.responses(atHz: missing)
            for (i, hz) in missing.enumerated() { entry.values[hz] = (computed.re[i], computed.im[i]) }
        }
        firCache[wayID] = entry
        let values = frequencies.map { entry.values[$0] ?? (1, 0) }
        return (values.map(\.re), values.map(\.im))
    }

    /// One way's magnitude (dB, floored at -240 dB) at each of `frequencies`.
    func wayMagnitudesDB(_ way: RoutedWay, frequencies: [Double]) -> [Double]? {
        wayResponses(way, frequencies: frequencies).map { RoutingResponseCore.magnitudeDB(re: $0.re, im: $0.im, floor: 1e-12) }
    }

    func wayMagnitudeDB(_ way: RoutedWay, atHz hz: Double) -> Double? {
        wayMagnitudesDB(way, frequencies: [hz])?.first
    }

    /// The complex sum of a speaker's ways, in dB, at each of `frequencies`.
    func summedMagnitudesDB(_ speaker: RoutedSpeaker, frequencies: [Double]) -> [Double]? {
        var ways: [RoutingResponseCore.Way] = []
        for way in speaker.ways {
            guard let core = coreWay(way, frequencies: frequencies) else { return nil }
            ways.append(core)
        }
        guard let sum = RoutingResponseCore.ways(ways, sampleRate: context.sampleRate, frequencies: frequencies) else {
            return nil
        }
        return RoutingResponseCore.magnitudeDB(re: sum.re, im: sum.im, floor: 1e-12)
    }

    func summedMagnitudeDB(_ speaker: RoutedSpeaker, atHz hz: Double) -> Double? {
        summedMagnitudesDB(speaker, frequencies: [hz])?.first
    }

    /// Log-spaced plot frequencies, 20 Hz to the lesser of 20 kHz and 0.45 of the rate.
    func plotFrequencies(points: Int = 200) -> [Double] {
        RoutingResponseCore.logGrid(sampleRate: context.sampleRate, points: points)
    }

    private func mutate(_ change: (inout SpeakerRoutingConfiguration) -> Void) {
        var next = configuration
        change(&next)
        if context.enforceDriverRoles { next = next.applyingProtectionDefaults() }
        guard next != configuration else { return }
        if failsafeBlocks(next) || roleBlocks(next) { return }
        configuration = next
        refreshSubwoofers()
        onCommit?(next)
    }

    private func mutateSpeaker(_ id: UUID, _ change: (inout RoutedSpeaker) -> Void) {
        mutate {
            guard let index = $0.speakers.firstIndex(where: { $0.id == id }) else { return }
            change(&$0.speakers[index])
        }
    }
}


// MARK: - E8 A5: add speakers and subwoofers, reassign outputs, linear-phase choice

/// The result of an edit that can be refused for a reason the user can act on.
enum RoutingEditOutcome: Error, Equatable {
    case done
    case refused(String)
}

/// One selectable physical output: a device channel, named for the picker.
struct RoutingOutputChoice: Identifiable, Equatable {
    var endpoint: PhysicalOutputEndpoint
    var title: String
    var connected: Bool
    var id: PhysicalOutputEndpoint { endpoint }

    /// Every connected device's channels ("<Device> · Out n", up to `outputChannelCount`), then the current endpoint
    /// marked "not connected" when its device is absent or the channel is beyond the device's count.
    static func choices(devices: [AudioOutputDevice], current: PhysicalOutputEndpoint?) -> [RoutingOutputChoice] {
        var result: [RoutingOutputChoice] = devices.flatMap { device in
            (0..<device.outputChannelCount).map { channel in
                RoutingOutputChoice(
                    endpoint: PhysicalOutputEndpoint(deviceUID: device.uid, channelIndex: channel),
                    title: "\(device.name) · Out \(channel + 1)", connected: true)
            }
        }
        if let current, !result.contains(where: { $0.endpoint == current }) {
            result.append(RoutingOutputChoice(
                endpoint: current, title: "\(current.deviceUID) · Out \(current.channelIndex + 1) (not connected)",
                connected: false))
        }
        return result
    }
}

extension SpeakerRoutingEditorModel {
    enum EndpointMove: Equatable {
        case moved
        case swapped(UUID)
        case unchanged
    }

    enum RealisationChoice: Equatable { case iir, fir, compensated, mixed }

    // MARK: Free outputs

    /// The lowest channel of `deviceUID` below `channelCount` that no way and no raw matrix entry uses; nil when all are taken.
    func nextFreeEndpoint(deviceUID: String, channelCount: UInt32) -> PhysicalOutputEndpoint? {
        let used = Set(configuration.outputEndpoints.filter { $0.deviceUID == deviceUID }.map(\.channelIndex))
        return (0..<channelCount).first { !used.contains($0) }
            .map { PhysicalOutputEndpoint(deviceUID: deviceUID, channelIndex: $0) }
    }

    private func freeEndpoint(on device: AudioOutputDevice?) -> Result<PhysicalOutputEndpoint, RoutingEditOutcome> {
        guard let device else { return .failure(.refused("Select an output device first.")) }
        guard let endpoint = nextFreeEndpoint(deviceUID: device.uid, channelCount: device.outputChannelCount) else {
            return .failure(.refused("All \(device.outputChannelCount) outputs of \(device.name) are in use."))
        }
        return .success(endpoint)
    }

    /// Adds a way on the speaker's device (else the selected output) at the lowest free channel.
    @discardableResult
    func addWayOnFreeOutput(speaker id: UUID, devices: [AudioOutputDevice], selected: AudioOutputDevice?) -> RoutingEditOutcome {
        guard let speaker = configuration.speakers.first(where: { $0.id == id }) else { return .refused("Unknown speaker.") }
        guard speaker.ways.count < RoutedSpeaker.maxWays else {
            return .refused("A speaker can have at most \(RoutedSpeaker.maxWays) ways.")
        }
        let uid = speaker.ways.first?.endpoint.deviceUID
        let device = devices.first { $0.uid == uid } ?? selected
        switch freeEndpoint(on: device) {
        case .failure(let refusal): return refusal
        case .success(let endpoint): return addWay(speaker: id, endpoint: endpoint) ? .done : .refused("Could not add a way.")
        }
    }

    // MARK: Speakers

    /// The program lane a new speaker reads: the first no speaker reads, else lane 0.
    var nextSpeakerSource: RoutingSource {
        let read = Set(configuration.speakers.filter { $0.source.kind == .program }.map(\.source.index))
        return .program((0..<max(0, context.programLanes)).first { !read.contains($0) } ?? 0)
    }

    func newSpeakerName(for source: RoutingSource) -> String {
        var base: String?
        if programLaneNames.indices.contains(source.index), !programLaneNames[source.index].isEmpty {
            base = programLaneNames[source.index]
        } else if context.programLanes == 2, source.index < 2 {
            base = ["Left", "Right"][source.index]
        }
        if let base, !configuration.speakers.contains(where: { $0.name == base }) { return base }
        return "Speaker \(configuration.speakers.count + 1)"
    }

    /// Adds one unfiltered way on the selected output's lowest free channel.
    @discardableResult
    func addSpeakerOnFreeOutput(selected: AudioOutputDevice?) -> RoutingEditOutcome {
        guard context.programLanes > 0 else { return .refused("The program layout has no lanes.") }
        switch freeEndpoint(on: selected) {
        case .failure(let refusal): return refusal
        case .success(let endpoint):
            let source = nextSpeakerSource
            addSpeaker(name: newSpeakerName(for: source), source: source, endpoint: endpoint)
            return .done
        }
    }

    // MARK: Subwoofers

    var subwooferSpeakers: [RoutedSpeaker] { configuration.speakers.filter { $0.source.kind == .sub } }

    /// Why a sub cannot be added now (the engine's reason while routing is enabled), else nil.
    var subwooferAddBlockReason: String? {
        let count = configuration.subwooferSourceCount
        if count >= SubwooferLimit.graph {
            return "Sub \(count + 1) cannot be added: the limit is \(SubwooferLimit.graph) subwoofers."
        }
        if configuration.enabled, count == 0, bassManagementEnabled == false {
            return "It reads subwoofer sources, so bass management must be on."
        }
        return nil
    }

    func subwooferRemoveBlockReason(index: Int) -> String? {
        if configuration.enabled, bassManagementEnabled == true,
           configuration.speakers.filter({ $0.source.kind == .sub }).count <= 1,
           configuration.subwooferSourceCount <= 1 {
            return "Bass management is on but no speaker would read a subwoofer source."
        }
        return nil
    }

    /// Adds "Sub n", source `.sub(n - 1)`, one unfiltered way on the selected output's lowest free channel.
    @discardableResult
    func addSubwooferOnFreeOutput(selected: AudioOutputDevice?) -> RoutingEditOutcome {
        if let reason = subwooferAddBlockReason { return .refused(reason) }
        switch freeEndpoint(on: selected) {
        case .failure(let refusal): return refusal
        case .success(let endpoint):
            let index = configuration.subwooferSourceCount
            let name = "Sub \(index + 1)"
            mutate { $0.speakers.append(RoutedSpeaker(
                name: name, source: .sub(index), ways: [RoutedWay(name: name, endpoint: endpoint)])) }
            return .done
        }
    }

    /// Removes sub `index` (its speakers and raw feeds) and renumbers the higher subs down by one in speakers, matrix
    /// entries and the default "Sub n" names, so the sources stay contiguous.
    @discardableResult
    func removeSubwoofer(index: Int) -> RoutingEditOutcome {
        if let reason = subwooferRemoveBlockReason(index: index) { return .refused(reason) }
        func shifted(_ source: RoutingSource) -> RoutingSource {
            source.kind == .sub && source.index > index ? .sub(source.index - 1) : source
        }
        func renamed(_ name: String) -> String {
            guard name.hasPrefix("Sub "), let n = Int(name.dropFirst(4)), n - 1 > index else { return name }
            return "Sub \(n - 1)"
        }
        mutate {
            $0.speakers.removeAll { $0.source == .sub(index) }
            $0.matrix.removeAll { $0.source == .sub(index) }
            for s in $0.speakers.indices {
                $0.speakers[s].source = shifted($0.speakers[s].source)
                if $0.speakers[s].source.kind == .sub {
                    $0.speakers[s].name = renamed($0.speakers[s].name)
                    for w in $0.speakers[s].ways.indices { $0.speakers[s].ways[w].name = renamed($0.speakers[s].ways[w].name) }
                }
            }
            for m in $0.matrix.indices { $0.matrix[m].source = shifted($0.matrix[m].source) }
        }
        return .done
    }

    // MARK: Output reassignment

    /// Moves a way to `endpoint`. A way already there swaps places with it, in one edit. Raw matrix entries stay on
    /// their physical output, and each way keeps its filters, EQ and linearisation (the driver did not change).
    @discardableResult
    func setEndpoint(_ endpoint: PhysicalOutputEndpoint, way wayID: UUID, speaker id: UUID) -> EndpointMove {
        guard let current = configuration.speakers.first(where: { $0.id == id })?
            .ways.first(where: { $0.id == wayID })?.endpoint, current != endpoint else { return .unchanged }
        let other = configuration.speakers.flatMap(\.ways).first { $0.endpoint == endpoint }?.id
        mutate {
            for s in $0.speakers.indices {
                for w in $0.speakers[s].ways.indices {
                    let wayID2 = $0.speakers[s].ways[w].id
                    if wayID2 == wayID { $0.speakers[s].ways[w].endpoint = endpoint }
                    else if wayID2 == other { $0.speakers[s].ways[w].endpoint = current }
                }
            }
        }
        return other.map(EndpointMove.swapped) ?? .moved
    }

    /// E37 S5: moves several ways to new endpoints in one edit (the routing guidance fix). The caller checks the targets are free.
    func replaceEndpoints(_ moves: [(way: UUID, endpoint: PhysicalOutputEndpoint)]) {
        let targets = Dictionary(uniqueKeysWithValues: moves.map { ($0.way, $0.endpoint) })
        mutate {
            for s in $0.speakers.indices {
                for w in $0.speakers[s].ways.indices {
                    if let endpoint = targets[$0.speakers[s].ways[w].id] { $0.speakers[s].ways[w].endpoint = endpoint }
                }
            }
        }
    }

    // MARK: Linear phase

    /// A speaker's crossover realisation over its filtered ways; nil when none is filtered (a sub, a full-range speaker).
    func realisationChoice(_ speaker: RoutedSpeaker) -> RealisationChoice? {
        let filtered = speaker.ways.filter { $0.highPass != nil || $0.lowPass != nil }
        guard let first = filtered.first else { return nil }
        guard filtered.allSatisfy({ $0.realisation == first.realisation }) else { return .mixed }
        switch first.realisation {
        case .iir: return .iir
        case .fir: return .fir
        case .phaseCompensated: return .compensated
        }
    }

    /// The crossover phase picker's choices. Phase compensated (E38 S10, I4) is built dark behind
    /// `e38.crossover-phase-modes`; a speaker that already has it still shows it with the flag off.
    static func realisationOptions(_ choice: RealisationChoice, flagOn: Bool) -> [RoutingRealisation] {
        flagOn || choice == .compensated ? [.iir, .fir, .phaseCompensated] : [.iir, .fir]
    }

    static func realisationTitle(_ realisation: RoutingRealisation) -> String {
        switch realisation {
        case .iir: return "Minimum phase (IIR)"
        case .fir: return "Linear phase (FIR)"
        case .phaseCompensated: return "Phase compensated (IIR + all-pass)"
        }
    }

    /// E38 S10: sets a speaker's compensation weighting (nil is Full).
    func setPhaseCompensation(_ compensation: CrossoverPhaseCompensation?, speaker id: UUID) {
        mutateSpeaker(id) { $0.phaseCompensation = compensation == .full ? nil : compensation }
    }

    /// E38 S10: the design of a phase-compensated speaker's C at the current rate, read from the shared routed cache; nil
    /// when the speaker is not compensated or the design is not ready. A pure read: `requestPhaseCompensationDesign`
    /// queues it (from the view's `.task`, G55), and `phaseDesignRevision` changes when it is done.
    func phaseCompensationDesign(_ speaker: RoutedSpeaker) -> RoutedPhaseDesignOutcome? {
        guard let key = RoutedPhaseDesignKey.make(speaker, sampleRate: context.sampleRate) else { return nil }
        return RoutedPhaseDesignCache.shared.cached(key)
    }

    /// Queues the design of a compensated speaker's C off the main actor unless it is cached or already queued.
    func requestPhaseCompensationDesign(_ speaker: RoutedSpeaker) {
        guard let key = RoutedPhaseDesignKey.make(speaker, sampleRate: context.sampleRate) else { return }
        let cache = RoutedPhaseDesignCache.shared
        guard cache.cached(key) == nil, !cache.isPending(key) else { return }
        cache.prepare([key]) { [weak self] _ in
            Task { @MainActor in self?.phaseDesignRevision &+= 1 }
        }
    }

    /// Sets the realisation on all of a speaker's filtered ways, so their sum stays coherent.
    func setRealisation(_ realisation: RoutingRealisation, speaker id: UUID) {
        mutateSpeaker(id) { speaker in
            for w in speaker.ways.indices where speaker.ways[w].highPass != nil || speaker.ways[w].lowPass != nil {
                speaker.ways[w].realisation = realisation
            }
        }
    }

    /// The group delay a speaker's linear-phase ways share at the current rate (the compiler's value: the largest
    /// automatic choice), and whether the plan is two-band. nil when no way is linear phase.
    func linearPhaseLatency(_ speaker: RoutedSpeaker) -> (frames: Int, twoBand: Bool)? {
        let fir = speaker.ways.filter { $0.realisation == .fir && ($0.highPass != nil || $0.lowPass != nil) }
        guard !fir.isEmpty else { return nil }
        let rate = context.sampleRate
        var delay = 0
        for way in fir {
            guard let plan = try? CrossoverCore.linearPhasePlan(highPass: way.highPass, lowPass: way.lowPass, sampleRate: rate)
            else { return nil }
            delay = max(delay, plan.groupDelayFrames)
        }
        let twoBand = fir.contains {
            (try? CrossoverCore.linearPhasePlan(
                highPass: $0.highPass, lowPass: $0.lowPass, sampleRate: rate, groupDelayFrames: delay))?.twoBand == true
        }
        return (delay, twoBand)
    }
}


// MARK: - E8 S12: driver roles

enum RoleEditOutcome: Equatable {
    case applied
    /// Lowering the limit is allowed only after the user confirms the message.
    case needsConfirmation(String)
    case refused(String)
}

extension SpeakerRoutingEditorModel {
    /// Fills a role on every way that has none, marked as inferred so the editor asks the user to confirm. Commits
    /// nothing (the role rules have no effect on the render path); the next edit persists it.
    func inferMissingRoles() {
        let roles = configuration.inferredRoles()
        var next = configuration
        for s in next.speakers.indices {
            for w in next.speakers[s].ways.indices where next.speakers[s].ways[w].role == nil {
                // A full range guess is the only one the virtual-driver rule (`separateDriverKinds`) can take for
                // leave to play without the driver, now or after a later filter edit. Only the user gives that.
                guard let role = roles[next.speakers[s].ways[w].id], role != .fullRange else { continue }
                next.speakers[s].ways[w].role = role
                next.speakers[s].ways[w].roleInferred = true
            }
        }
        if next != configuration { configuration = next }
    }

    /// E8 S13: puts the role's default limiter on every way that has none (new ways, migrated profiles) and hands the
    /// result to the engine. Does nothing with the commissioning flag off or when every way already has its choice.
    func applyProtectionDefaults() {
        guard context.enforceDriverRoles else { return }
        let next = configuration.applyingProtectionDefaults()
        guard next != configuration else { return }
        configuration = next
        onCommit?(next)
    }

    /// E8 S13: switches a way's limiter on (at the role's default ceiling when it has none) or off (and stays off).
    func setLimiterEnabled(_ enabled: Bool, way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) {
            if enabled {
                $0.limiterDeclined = nil
                if $0.limiter == nil { $0.limiter = RoutedWay.defaultLimiter(role: $0.role ?? .fullRange) }
            } else {
                $0.limiter = nil
                $0.limiterDeclined = true
            }
        }
    }

    /// E8 S13: the way limiter's ceiling, kept inside the range validation accepts.
    func setLimiterCeiling(_ db: Double, way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) {
            guard var l = $0.limiter else { return }
            l.ceilingDB = min(0, max(-20, db))
            $0.limiter = l
        }
    }

    /// E8 S13: switches the long-term power limit on (at its defaults, or lower for a tweeter) or off.
    func setPowerLimitEnabled(_ enabled: Bool, way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) {
            if !enabled { $0.powerLimit = nil; return }
            guard $0.powerLimit == nil else { return }
            var limit = RoutingPowerLimit()
            if $0.role == .tweeter { limit.levelDB = -18 }
            $0.powerLimit = limit
        }
    }

    func setPowerLimit(levelDB: Double? = nil, timeConstantMilliseconds: Double? = nil, way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) {
            guard var p = $0.powerLimit else { return }
            if let levelDB { p.levelDB = min(max(levelDB, RoutingPowerLimit.levelRangeDB.lowerBound), RoutingPowerLimit.levelRangeDB.upperBound) }
            if let t = timeConstantMilliseconds {
                p.timeConstantMilliseconds = min(max(t, RoutingPowerLimit.timeConstantRangeMilliseconds.lowerBound),
                                                 RoutingPowerLimit.timeConstantRangeMilliseconds.upperBound)
            }
            $0.powerLimit = p
        }
    }

    /// E8 S16: switches the way's Linkwitz transform on (at defaults) or off.
    func setLinkwitzEnabled(_ enabled: Bool, way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) {
            if !enabled { $0.linkwitz = nil; return }
            if $0.linkwitz == nil { $0.linkwitz = RoutingLinkwitz() }
        }
    }

    /// E8 S16: edits one Linkwitz parameter, clamped to the stage's range for the context's sample rate.
    func setLinkwitz(f0Hz: Double? = nil, q0: Double? = nil, fpHz: Double? = nil, qp: Double? = nil, way: UUID, speaker: UUID) {
        let top = 0.49 * context.sampleRate
        func f(_ v: Double) -> Double { min(max(v, 1), top) }
        func q(_ v: Double) -> Double { min(max(v, RoutingLinkwitz.qRange.lowerBound), RoutingLinkwitz.qRange.upperBound) }
        editWay(way, speaker: speaker) {
            guard var lt = $0.linkwitz else { return }
            if let f0Hz, f0Hz.isFinite { lt.f0Hz = f(f0Hz) }
            if let q0, q0.isFinite { lt.q0 = q(q0) }
            if let fpHz, fpHz.isFinite { lt.fpHz = f(fpHz) }
            if let qp, qp.isFinite { lt.qp = q(qp) }
            $0.linkwitz = lt
        }
    }

    /// E8 S16 part 3 (G9): imports a WAV or text impulse response as the way's FIR. Returns a message when it is refused
    /// (unreadable, too long, another rate than the session, or the way already has a linear-phase crossover or a
    /// linearisation), nil when it was set. The file is never resampled.
    @discardableResult
    func importFIR(_ data: Data, fileName: String, way: UUID, speaker: UUID) -> String? {
        guard let target = configuration.speakers.first(where: { $0.id == speaker })?.ways.first(where: { $0.id == way }) else {
            return "That driver no longer exists."
        }
        if target.linearisation != nil || (target.realisation != .iir && (target.highPass != nil || target.lowPass != nil)) {
            return "This driver already has a linear-phase or phase-compensated crossover or a linearization; clear it first (one FIR per driver)."
        }
        let fir: RoutingImportedFIR
        do { fir = try RoutingFIRImport.parse(data, fileName: fileName, sessionRate: context.sampleRate) } catch {
            return error.localizedDescription
        }
        if fir.latencyMilliseconds > RoutingImportedFIR.maxLatencyMilliseconds {
            return "The file would add \(Int(fir.latencyMilliseconds.rounded())) ms of latency to every output; the limit is \(Int(RoutingImportedFIR.maxLatencyMilliseconds)) ms."
        }
        editWay(way, speaker: speaker) { $0.importedFIR = fir }
        return nil
    }

    func clearImportedFIR(way: UUID, speaker: UUID) {
        editWay(way, speaker: speaker) { $0.importedFIR = nil }
    }

    /// Ways whose role was inferred and not yet confirmed.
    var unconfirmedRoleWays: [UUID] {
        configuration.speakers.flatMap(\.ways).filter { $0.roleInferred == true }.map(\.id)
    }

    private func way(_ wayID: UUID, speaker id: UUID) -> RoutedWay? {
        configuration.speakers.first { $0.id == id }?.ways.first { $0.id == wayID }
    }

    func confirmRole(way: UUID, speaker: UUID) {
        // E36 S13: the one way of a speaker, with no type yet, is confirmed as what the picker shows for it, full range.
        guard let owner = configuration.speakers.first(where: { $0.id == speaker }),
              let role = self.way(way, speaker: speaker)?.role
                ?? (ActiveSpeakerFailsafe.onlyMainWay(of: owner)?.id == way ? .fullRange : nil) else { return }
        setRole(role, way: way, speaker: speaker)
    }

    /// Sets the role (confirming it). Refused with a reason when the way's high-pass would break the role's rule.
    func setRole(_ role: DriverRole, way: UUID, speaker: UUID) {
        if let refusal = self.way(way, speaker: speaker)?.confirmationRefusal(as: role) {
            roleRefusal = refusal
            return
        }
        editWay(way, speaker: speaker) { $0.confirmDriverType(as: role) }
    }

    /// Changes the lowest safe frequency (nil returns to the role's default). Lowering it below the current limit asks
    /// for confirmation first, naming the risk.
    @discardableResult
    func setLowestSafeHz(_ hz: Double?, way: UUID, speaker: UUID, confirmed: Bool = false) -> RoleEditOutcome {
        guard let current = configuration.speakers.first(where: { $0.id == speaker })?.ways.first(where: { $0.id == way }),
              current.role != nil else { return .refused("Set the driver's role first.") }
        roleRefusal = nil
        if let hz, !(hz.isFinite && hz > 0 && hz <= 20_000) { return .refused("The frequency is not valid.") }
        // The field shows the normal limit over an inherited corner: committing it unchanged enters nothing.
        if current.inheritedLowestSafeHz != nil && hz == current.declaredLowestSafeHz { return .applied }
        let target = hz ?? current.role?.defaultLowestSafeHz
        if let target, let limit = current.declaredLowestSafeHz, target < limit, !confirmed {
            return .needsConfirmation(
                "Lowering the safe frequency to \(Int(target)) Hz lets deep bass reach this driver. "
                + "A tweeter or midrange can be destroyed by it. Only do this if the driver's data sheet allows it.")
        }
        if target == nil && current.effectiveLowestSafeHz != nil && !confirmed {
            return .needsConfirmation(
                "Removing the limit lets any bass reach this driver, and a tweeter or midrange can be destroyed by it.")
        }
        editWay(way, speaker: speaker) {
            $0.ownsLowestSafeHz = hz != nil && ($0.inheritedLowestSafeHz != nil || $0.ownsLowestSafeHz == true) ? true : nil
            $0.lowestSafeHz = hz
            $0.inheritedLowestSafeHz = nil
        }
        if let refusal = roleRefusal { return .refused(refusal) }
        return .applied
    }
}

// MARK: - E8 S15: accept and revert a measured alignment

/// What an accepted alignment changed, for the revert step and the verify step.
struct SpeakerRoutingAlignmentRecord: Equatable {
    var plan: SpeakerRoutingAlignmentPlan
    var acceptedAt: Date
}

enum SpeakerRoutingAlignmentOutcome: Equatable {
    case applied
    case refused(String)
}

extension SpeakerRoutingEditorModel {
    /// Installs the plan's delay, polarity and trim on every way in one commit, through the same rules as a manual edit
    /// (role rules and the active-speaker failsafe). Refused, with nothing applied, when a way changed since the plan.
    @discardableResult
    func acceptAlignment(_ plan: SpeakerRoutingAlignmentPlan, now: Date = Date()) -> SpeakerRoutingAlignmentOutcome {
        guard let speaker = configuration.speakers.first(where: { $0.id == plan.speakerID }) else {
            return .refused("The speaker is no longer in the routing.")
        }
        for change in plan.changes {
            guard let way = speaker.ways.first(where: { $0.id == change.wayID }) else {
                return .refused("\(change.name) is no longer part of this speaker. Suggest the alignment again.")
            }
            guard SpeakerRoutingAlignmentValues(way) == change.before else {
                return .refused("\(change.name) was edited after the suggestion was made. Suggest the alignment again.")
            }
        }
        guard plan.changesAnything else { return .refused("The measured drivers are already aligned; nothing to change.") }
        let before = configuration
        roleRefusal = nil
        applyAlignmentValues(speaker: plan.speakerID, values: plan.changes.map { ($0.wayID, $0.after) })
        guard configuration != before else {
            return .refused(roleRefusal ?? failsafeRefusal ?? "The alignment was not applied.")
        }
        alignmentRecord = SpeakerRoutingAlignmentRecord(plan: plan, acceptedAt: now)
        return .applied
    }

    /// Puts back the delay, polarity and trim the ways had before the accepted alignment.
    @discardableResult
    func revertAlignment() -> SpeakerRoutingAlignmentOutcome {
        guard let record = alignmentRecord else { return .refused("No alignment has been accepted.") }
        roleRefusal = nil
        applyAlignmentValues(speaker: record.plan.speakerID, values: record.plan.changes.map { ($0.wayID, $0.before) })
        if let speaker = configuration.speakers.first(where: { $0.id == record.plan.speakerID }) {
            let restored = record.plan.changes.allSatisfy { change in
                speaker.ways.first { $0.id == change.wayID }.map { SpeakerRoutingAlignmentValues($0) == change.before } ?? true
            }
            if !restored { return .refused(roleRefusal ?? failsafeRefusal ?? "The alignment was not reverted.") }
        }
        alignmentRecord = nil
        return .applied
    }

    func clearAlignmentRecord() { alignmentRecord = nil }

    private func applyAlignmentValues(speaker: UUID, values: [(UUID, SpeakerRoutingAlignmentValues)]) {
        mutateSpeaker(speaker) { speaker in
            for (id, value) in values {
                guard let index = speaker.ways.firstIndex(where: { $0.id == id }) else { continue }
                speaker.ways[index].delayMilliseconds = value.delayMilliseconds
                speaker.ways[index].trimDB = value.trimDB
                speaker.ways[index].polarityInverted = value.polarityInverted
            }
        }
    }
}
