import Combine
import Foundation

// E27 S3b: EQ A/B comparison. Two EQ slots, a toggle that publishes the other slot through the
// normal `replaceStereoEQConfiguration` path, copy and Keep, a per-slot undo history, and an
// optional loudness match. Swift only; nothing here runs on the audio thread, and the engine
// reads no flag.

enum EQComparisonSlot: String, CaseIterable, Identifiable, Sendable {
    case a, b
    var id: String { rawValue }
    var displayName: String { self == .a ? "A" : "B" }
    var other: EQComparisonSlot { self == .a ? .b : .a }
}

/// The two slots as plain values. The active slot's content is whatever the EQ is now; the
/// inactive slot's content is held here. Bypass belongs to the page, not a slot, so a switch
/// keeps the live bypass state.
struct EQComparisonSlots: Equatable, Sendable {
    private(set) var active: EQComparisonSlot = .a
    private(set) var a: StereoEQConfiguration
    private(set) var b: StereoEQConfiguration

    init(live: StereoEQConfiguration) {
        a = live
        b = live
    }

    /// E33 S18 (G38): a comparison restored after a relaunch. `live` is the active slot, `other` the held one.
    init(live: StereoEQConfiguration, active: EQComparisonSlot, other: StereoEQConfiguration) {
        self.active = active
        a = active == .a ? live : other
        b = active == .b ? live : other
    }

    func configuration(_ slot: EQComparisonSlot) -> StereoEQConfiguration { slot == .a ? a : b }

    mutating func store(_ configuration: StereoEQConfiguration, in slot: EQComparisonSlot) {
        if slot == .a { a = configuration } else { b = configuration }
    }

    /// Records edits made to the live EQ into the active slot.
    mutating func updateActive(from live: StereoEQConfiguration) {
        store(live, in: active)
    }

    /// Makes `slot` active and returns the configuration to publish (bypass kept from `live`).
    mutating func switchTo(_ slot: EQComparisonSlot, live: StereoEQConfiguration) -> StereoEQConfiguration {
        updateActive(from: live)
        active = slot
        var target = configuration(slot)
        target.bypassed = live.bypassed
        return target
    }

    /// Copies one slot over the other. Copying onto the active slot returns what to publish.
    mutating func copy(from source: EQComparisonSlot, live: StereoEQConfiguration) -> StereoEQConfiguration? {
        updateActive(from: live)
        let destination = source.other
        var value = configuration(source)
        value.bypassed = false
        store(value, in: destination)
        guard destination == active else { return nil }
        value.bypassed = live.bypassed
        return value
    }
}

/// Pink-noise loudness of an EQ: the K-weighted (ITU-R BS.1770-4) power of pink noise through
/// the EQ, so two EQs compare by the 10 log10 of their power ratio. E21 S15 part 3c (G102): the
/// weighting, the 1/24-octave pink grid and the sum run in the core (`n60_eq_loudness_match_power`);
/// Swift only compiles each lane's bands into sections.
enum EQLoudnessMatch {
    /// Relative K-weighted pink-noise power through `configuration` (an arbitrary but common
    /// scale, so only ratios mean anything). Bypassed counts as flat. Dynamic and FIR bands are
    /// taken at their static settings (FIR bands omitted).
    static func power(configuration: StereoEQConfiguration, rate: Double) -> Double {
        guard rate.isFinite, rate > 0 else { return 0 }
        func lane(_ bands: [EQBand]) -> [EQResponseSection] {
            configuration.bypassed ? [] : ProductionEQResponseMath.compile(bands: bands, sampleRate: rate)
        }
        let lists: [[EQResponseSection]]
        switch configuration.channelMode {
        case .linked: lists = [lane(configuration.linkedBands)]
        case .independent: lists = [lane(configuration.leftBands), lane(configuration.rightBands)]
        case .midSide: lists = [lane(configuration.midBands), lane(configuration.sideBands)]
        }
        var flat: [Double] = []
        var offsets: [Int] = []
        for list in lists {
            offsets.append(flat.count)
            for section in list { flat.append(contentsOf: [section.b0, section.b1, section.b2, section.a1, section.a2]) }
        }
        return flat.withUnsafeBufferPointer { sections in
            let lanes = lists.indices.map { index in
                n60_eq_headroom_lane(
                    sections: lists[index].isEmpty ? nil : sections.baseAddress.map { $0 + offsets[index] },
                    sectionCount: UInt32(lists[index].count), reserved: 0
                )
            }
            return lanes.withUnsafeBufferPointer { n60_eq_loudness_match_power($0.baseAddress, UInt32($0.count), rate) }
        }
    }

    /// 10 log10 of the power ratio a:b, in dB. Positive when `a` is louder.
    static func differenceDB(
        _ a: StereoEQConfiguration, _ b: StereoEQConfiguration, rate: Double
    ) -> Double {
        n60_eq_loudness_match_difference_db(power(configuration: a, rate: rate), power(configuration: b, rate: rate))
    }
}

/// Keeps the A/B state for the Equalizer page. Created by the profile controller.
@MainActor
final class EQComparisonController: ObservableObject {
    @Published private(set) var slots: EQComparisonSlots { didSet { onStateChange?() } }
    /// True from the first toggle until Keep or a reset.
    @Published private(set) var isComparing = false { didSet { onStateChange?() } }
    /// E33 S18 (G38): told when the slots or the comparing state change, so the profile controller can keep B across a relaunch.
    var onStateChange: (() -> Void)?
    @Published private(set) var loudnessMatchEnabled = false
    /// The trim, in dB (zero or negative), currently taken off the louder slot.
    @Published private(set) var matchTrimDB = 0.0
    /// E32 S1: why the last loudness-match trim failed; nil when it applied. The page shows it.
    @Published private(set) var lastError: String?
    /// E38 S24 (G90): true while a switch, copy or keep designs its EQ FIR off the main actor; the compare bar is disabled.
    @Published private(set) var isSwitching = false

    /// Wired by the content A/B controller: true while a content A/B session is open.
    var contentABActive: () -> Bool = { false }
    private let engine: AudioIOEngine
    /// Writes the input preamp for the loudness match. The engine's setter in production; tests inject a failing one.
    var preampWriter: (Double) throws -> Void {
        get { autoPreamp.preampWriter }
        set { autoPreamp.preampWriter = newValue }
    }
    private let autoPreamp: EQAutoPreampController
    private let audition: EQAuditionController?
    private var savedSteps: [EQComparisonSlot: EQEditHistory.SlotSteps] = [:]
    private var observation: ObservationSubscription?

    init(
        engine: AudioIOEngine, autoPreamp: EQAutoPreampController,
        audition: EQAuditionController? = nil
    ) {
        self.engine = engine
        self.autoPreamp = autoPreamp
        self.audition = audition
        slots = EQComparisonSlots(live: engine.stereoEQConfiguration)
        observation = ObservationSubscription(
            track: { [engine] in _ = engine.stereoEQConfiguration },
            onChange: { [weak self] in self?.liveChanged() }
        )
    }

    var activeSlot: EQComparisonSlot { slots.active }
    private var rate: Double { engine.selectedOutputDevice?.nominalSampleRate ?? 48_000 }

    enum Refusal: Error, LocalizedError {
        case contentABActive
        var errorDescription: String? {
            "Finish the content A/B comparison before comparing EQ slots."
        }
    }

    /// Follows edits to the live EQ (the page, undo, Room Correction): they belong to the active
    /// slot. A profile switch calls `reset()` instead.
    func liveChanged() {
        guard isComparing else { return }
        let live = engine.stereoEQConfiguration
        guard !Self.sameIgnoringBypass(live, slots.configuration(slots.active)) else { return }
        slots.updateActive(from: live)
        reconcileMatch()
    }

    static func sameIgnoringBypass(_ x: StereoEQConfiguration, _ y: StereoEQConfiguration) -> Bool {
        var a = x, b = y
        a.bypassed = false; b.bypassed = false
        a.editChannel = .linked; b.editChannel = .linked
        return a == b
    }

    /// E33 S18 (G38): what survives a relaunch: which slot is active and the held (inactive) slot. Nil when not comparing.
    struct PersistedState: Codable, Equatable, Sendable {
        var active: String
        var other: StereoEQConfiguration
    }

    var persistedState: PersistedState? {
        guard isComparing else { return nil }
        return PersistedState(active: slots.active.rawValue, other: slots.configuration(slots.active.other))
    }

    /// True when leaving the page's EQ now would discard a slot that differs from the active one.
    var needsSlotChoice: Bool {
        isComparing && !Self.sameIgnoringBypass(slots.configuration(.a), slots.configuration(.b))
    }

    /// Re-enters a saved comparison at launch. The live EQ is the active slot; refuses nothing and does nothing if already comparing.
    func restore(_ state: PersistedState) {
        guard !isComparing, let active = EQComparisonSlot(rawValue: state.active) else { return }
        slots = EQComparisonSlots(live: engine.stereoEQConfiguration, active: active, other: state.other)
        isComparing = true
        syncPartnerDesign()
        reconcileMatch()
    }

    /// Switches to the other slot.
    func toggle(history: EQEditHistory?) throws { try select(slots.active.other, history: history) }

    func select(_ slot: EQComparisonSlot, history: EQEditHistory?) throws {
        if !isComparing, contentABActive() { throw Refusal.contentABActive }
        audition?.stop()
        if isComparing, slot == slots.active { return }
        let live = engine.stereoEQConfiguration
        if !isComparing { slots = EQComparisonSlots(live: live) }
        let leaving = slots.active
        savedSteps[leaving] = history?.detachSteps()
        let target = slots.switchTo(slot, live: live)
        isComparing = true
        do {
            try engine.replaceStereoEQConfiguration(target)
        } catch {
            _ = slots.switchTo(leaving, live: live)
            if let steps = savedSteps[leaving] { history?.attachSteps(steps) }
            throw error
        }
        history?.attachSteps(savedSteps[slot] ?? EQEditHistory.SlotSteps())
        syncPartnerDesign()
        reconcileMatch()
    }

    func copy(from source: EQComparisonSlot) throws {
        guard isComparing else { return }
        if let publish = slots.copy(from: source, live: engine.stereoEQConfiguration) {
            try engine.replaceStereoEQConfiguration(publish)
        }
        syncPartnerDesign()
        reconcileMatch()
    }

    /// Keeps `slot`: it becomes the EQ, the other slot is dropped and the comparison ends.
    func keep(_ slot: EQComparisonSlot, history: EQEditHistory?) throws {
        guard isComparing else { return }
        if slot != slots.active { try select(slot, history: history) }
        let live = engine.stereoEQConfiguration
        slots = EQComparisonSlots(live: live)
        savedSteps.removeAll()
        isComparing = false
        syncPartnerDesign()
        reconcileMatch()
    }

    func setLoudnessMatch(_ enabled: Bool) {
        guard loudnessMatchEnabled != enabled else { return }
        loudnessMatchEnabled = enabled
        reconcileMatch()
    }

    /// Ends the comparison without changing the EQ (profile switch, page edit by someone else).
    func reset() {
        guard isComparing || matchTrimDB != 0 else { return }
        slots = EQComparisonSlots(live: engine.stereoEQConfiguration)
        savedSteps.removeAll()
        isComparing = false
        syncPartnerDesign()
        reconcileMatch()
    }

    // MARK: E38 S24 (G90): the same actions with the EQ FIR designed off the main actor first

    /// What `select(slot)` would publish, or nil when it publishes nothing.
    private func selectTarget(_ slot: EQComparisonSlot) -> StereoEQConfiguration? {
        let live = engine.stereoEQConfiguration
        if isComparing, slot == slots.active { return nil }
        var preview = isComparing ? slots : EQComparisonSlots(live: live)
        return preview.switchTo(slot, live: live)
    }

    /// Designs `target`'s FIR off the main actor, then runs the synchronous `action` (which then designs nothing). A
    /// newer EQ request made meanwhile (an edit, a preset) supersedes it, and nothing happens; it in turn supersedes an
    /// edit still designing (the user's last action wins). One at a time: a second action while one designs is ignored
    /// (the compare bar, the only caller, is disabled meanwhile, including its ⌘⌥B shortcut).
    private func afterDesignOffMain(
        _ target: StereoEQConfiguration?, rendering: StereoEQConfiguration? = nil, _ action: () throws -> Void
    ) async throws {
        guard !isSwitching else { return }
        guard let target else { return try action() }
        isSwitching = true
        defer { isSwitching = false }
        try await engine.applyAfterEQDesignOffMain(storing: target, rendering: rendering, eqOnly: false, action)
    }

    func selectOffMain(_ slot: EQComparisonSlot, history: EQEditHistory?) async throws {
        if !isComparing, contentABActive() { throw Refusal.contentABActive }
        // `select` stops the audition first, so the target renders without it.
        let target = selectTarget(slot)
        try await afterDesignOffMain(target, rendering: target) { try select(slot, history: history) }
    }

    func toggleOffMain(history: EQEditHistory?) async throws {
        try await selectOffMain(slots.active.other, history: history)
    }

    func copyOffMain(from source: EQComparisonSlot) async throws {
        guard isComparing else { return }
        var preview = slots
        let target = preview.copy(from: source, live: engine.stereoEQConfiguration)
        try await afterDesignOffMain(target) { try copy(from: source) }
    }

    func keepOffMain(_ slot: EQComparisonSlot, history: EQEditHistory?) async throws {
        guard isComparing else { return }
        let target = slot == slots.active ? nil : selectTarget(slot)
        try await afterDesignOffMain(target, rendering: target) { try keep(slot, history: history) }
    }

    /// E27 S3c: keeps the other slot's linear-phase FIR designed (and protected from eviction by
    /// edits to the active slot) so a toggle redesigns nothing. No-op for slots with no FIR.
    private func syncPartnerDesign() {
        engine.prewarmEQFIRPartner(isComparing ? slots.configuration(slots.active.other) : nil)
    }

    /// The trim the louder slot needs: negative when the active slot is the louder one.
    func desiredTrimDB() -> Double {
        guard isComparing, loudnessMatchEnabled else { return 0 }
        let difference = EQLoudnessMatch.differenceDB(
            slots.configuration(slots.active), slots.configuration(slots.active.other), rate: rate)
        return difference > 0 ? -difference : 0
    }

    /// Applies the match trim as the preamp model's match term (E33 S3, design 6): one publish of the
    /// total whether or not auto preamp is on, leaving the user's own edits in place.
    private func reconcileMatch() {
        let desired = desiredTrimDB()
        guard abs(desired - matchTrimDB) > 1e-6 else { return }
        matchTrimDB = desired
        do {
            try autoPreamp.applyMatch(trimDB: desired)
            if lastError != nil { lastError = nil }
        } catch {
            lastError = "The A/B loudness match could not set the preamp: \(error.localizedDescription)"
        }
    }
}
