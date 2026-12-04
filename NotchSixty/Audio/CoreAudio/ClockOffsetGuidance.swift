import Foundation

// E37 S4b: the control-plane logic behind the "Measure offset" sheet and the clock doctor's offset lines: when a stored
// offset is stale, when it may be re-checked without asking, the wiring and result text, and the sheet's state. Pure
// Swift with injected measurement, so tests drive it without devices. Nothing here runs in an audio callback.

// MARK: Stale tracking

/// Marks a stored offset stale when a satellite's restart counter moves (sleep and wake, the device's return, a rate change).
/// The first look at a satellite sets the baseline: a record is not stale just because the app started.
struct ClockOffsetStaleTracker {
    struct Stale: Equatable {
        var event: OffsetStaleEvent
        var since: Date
    }

    private var seen: [String: UInt64] = [:]
    private var stale: [String: Stale] = [:]

    mutating func observe(_ reports: [SatelliteReport], now: Date = Date()) {
        for report in reports {
            guard let previous = seen[report.uid] else {
                seen[report.uid] = report.staleGeneration
                continue
            }
            seen[report.uid] = report.staleGeneration
            if report.staleGeneration > previous {
                stale[report.uid] = Stale(event: report.staleEvent ?? .returned, since: now)
            }
        }
    }

    /// Stale when an event happened after the record was measured.
    func staleness(uid: String, record: DeviceOffsetRecord?) -> Stale? { staleness(uid: uid, measuredAt: record?.measuredAt) }

    /// E37 S5 (G27): the same rule for an aggregate offset record, which the same restart events make stale.
    func staleness(uid: String, measuredAt: Date?) -> Stale? {
        guard let entry = stale[uid] else { return nil }
        if let measuredAt, measuredAt >= entry.since { return nil }
        return entry
    }
}

// MARK: Automatic re-check

enum ClockOffsetRecheckPolicy {
    /// A re-check runs by itself only with a permanent loopback (every cable on a spare channel, so nothing audible plays
    /// and no amplifier is touched), once the satellite is locked, while a stale record exists and nothing else is measuring.
    static func shouldRecheck(
        report: SatelliteReport, masterUID: String, isStale: Bool, setup: DeviceOffsetLoopbackSetup?, inputPresent: Bool,
        busy: Bool
    ) -> Bool {
        let locked = report.followerState == N60_CLOCK_STATE_LOCKED || report.followerState == N60_CLOCK_STATE_BYPASS
        guard isStale, !busy, inputPresent, let setup, report.state == .running, locked,
              setup.output(deviceUID: masterUID) != nil, setup.output(deviceUID: report.uid) != nil else { return false }
        return setup.outputs.allSatisfy(\.isSpare)
    }
}

// MARK: Text

enum ClockOffsetText {
    static func samples(_ seconds: Double, rate: Double) -> String {
        String(format: "%.1f samples at %.1f kHz", seconds * rate, rate / 1_000)
    }

    /// The card's offset line for one satellite.
    static func line(record: DeviceOffsetRecord?, stale: ClockOffsetStaleTracker.Stale?, masterRate: Double) -> String {
        guard let record else { return "Offset estimated from the devices' reported latencies; not measured." }
        let direction = record.residualSeconds >= 0 ? "later" : "earlier"
        let size = String(format: "%.3f ms", abs(record.residualSeconds) * 1_000)
        let date = record.measuredAt.formatted(date: .abbreviated, time: .omitted)
        let base = "Offset measured \(date): plays \(size) \(direction) than reported "
            + "(\(samples(abs(record.residualSeconds), rate: masterRate)))."
        if let stale { return base + " Offset not checked since \(stale.event.phrase)." }
        return base
    }

    /// E37 S5 (G27): the card's line for the Lab (aggregate) offset of one device, stale-marked like the satellite one.
    static func aggregateLine(record: AggregateOffsetRecord, stale: ClockOffsetStaleTracker.Stale?) -> String {
        let direction = record.offsetSeconds >= 0 ? "later" : "earlier"
        let date = record.measuredAt.formatted(date: .abbreviated, time: .omitted)
        let base = String(
            format: "Lab offset measured %@: plays %.3f ms %@ than the master through the measurement path.", date,
            abs(record.offsetSeconds) * 1_000, direction)
        if let stale { return base + " Lab offset not checked since \(stale.event.phrase)." }
        return base
    }

    /// Step 3: both cable ends by name, and the line-level warning.
    static func wiring(
        masterName: String, masterChannel: UInt32, satelliteName: String, satelliteChannel: UInt32, inputName: String,
        inputChannelA: UInt32, inputChannelB: UInt32
    ) -> String {
        "\(masterName) out \(masterChannel + 1) → \(inputName) in \(inputChannelA + 1); "
            + "\(satelliteName) out \(satelliteChannel + 1) → \(inputName) in \(inputChannelB + 1). "
            + "Use line-level cables only; never connect a speaker-amplifier output to an input."
    }

    /// Step 5: the size of the correction and which device it delays.
    static func result(
        masterName: String, satelliteName: String, masterSeconds: Double, satelliteSeconds: Double, masterRate: Double
    ) -> String {
        let difference = satelliteSeconds - masterSeconds
        if abs(difference) * masterRate < 0.5 {
            return "The devices already play together within a sample. Nothing needs delaying."
        }
        let delayed = difference > 0 ? masterName : satelliteName
        let matched = difference > 0 ? satelliteName : masterName
        return String(
            format: "%@ delayed %.3f ms (%@) to match %@.", delayed, abs(difference) * 1_000,
            samples(abs(difference), rate: masterRate), matched)
    }

    /// E37 S4c: the aggregate offset result: which device is later through the measurement aggregate and what it is used for.
    static func aggregateResult(masterName: String, satelliteName: String, offsetSeconds: Double, rate: Double) -> String {
        let base: String
        if abs(offsetSeconds) * rate < 0.5 {
            base = "Through the measurement path the two devices play together within a sample."
        } else {
            let later = offsetSeconds > 0 ? satelliteName : masterName
            let other = offsetSeconds > 0 ? masterName : satelliteName
            base = String(
                format: "Through the measurement path %@ plays %.3f ms (%@) later than %@.", later, abs(offsetSeconds) * 1_000,
                samples(abs(offsetSeconds), rate: rate), other)
        }
        return base + " Lab measurements of a speaker split over both devices are corrected by it before alignment. "
            + "Playback stops for this measurement; start it again when you finish."
    }

    static func refusal(_ error: Error) -> String {
        if let refusal = error as? DeviceOffsetLoopbackSetup.CableRefusal {
            switch refusal {
            case .spareChannelInUse(let uid, let channel):
                return "Output \(channel + 1) on \(uid) is used by a speaker, so it is not a spare. "
                    + "Choose another channel or borrow a speaker output."
            case .borrowedChannelNeedsConfirmation(let uid, let channel):
                return "Output \(channel + 1) on \(uid) drives a speaker. Switch that amplifier off or unplug it, then confirm."
            case .channelUnavailable(let uid, let channel):
                return "Output \(channel + 1) on \(uid) is not part of the running path."
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}

// MARK: Sheet model

struct ClockOffsetOutcome: Equatable {
    var record: DeviceOffsetRecord
    var masterSeconds: Double
    var satelliteSeconds: Double
}

/// Output channels of one device that a cable may use: spare (no speaker uses them) and borrowed (a routed speaker channel).
struct ClockOffsetCableChoices: Equatable {
    var spare: [UInt32]
    var borrowed: [UInt32]
}

@MainActor
final class ClockOffsetSheetModel: ObservableObject {
    enum Plan: String, CaseIterable, Identifiable {
        case spare = "Spare outputs (recommended)"
        case borrow = "Borrow a speaker output"
        var id: String { rawValue }
    }

    enum Phase: Equatable {
        case setup
        case measuring
        case done(String)
        case failed(String)
    }

    let masterUID: String
    let masterName: String
    let satelliteUID: String
    let satelliteName: String
    let masterRate: Double
    let inputs: [AudioInputDevice]
    let choices: [String: ClockOffsetCableChoices]

    @Published var inputUID: String
    @Published var inputChannelA: UInt32 = 0
    @Published var inputChannelB: UInt32 = 1
    @Published var plan: Plan
    @Published var masterChannel: UInt32
    @Published var satelliteChannel: UInt32
    @Published var amplifierOffConfirmed = false
    @Published private(set) var phase: Phase = .setup
    /// E37 S4c: the aggregate offset measurement ("Measure for Lab"), with its own result line.
    @Published private(set) var aggregatePhase: Phase = .setup

    private let perform: (DeviceOffsetLoopbackSetup, Bool) async throws -> ClockOffsetOutcome
    private let performAggregate: ((DeviceOffsetLoopbackSetup, Bool) async throws -> AggregateOffsetRecord)?

    init(
        masterUID: String, masterName: String, satelliteUID: String, satelliteName: String, masterRate: Double,
        inputs: [AudioInputDevice], choices: [String: ClockOffsetCableChoices], stored: DeviceOffsetLoopbackSetup?,
        perform: @escaping (DeviceOffsetLoopbackSetup, Bool) async throws -> ClockOffsetOutcome,
        performAggregate: ((DeviceOffsetLoopbackSetup, Bool) async throws -> AggregateOffsetRecord)? = nil
    ) {
        self.masterUID = masterUID
        self.masterName = masterName
        self.satelliteUID = satelliteUID
        self.satelliteName = satelliteName
        self.masterRate = masterRate
        // Only a device with two inputs can record both cables on one converter clock.
        let usable = inputs.filter { ($0.inputChannelCount ?? 2) >= 2 }
        self.inputs = usable
        self.choices = choices
        self.perform = perform
        self.performAggregate = performAggregate
        var storedHere: DeviceOffsetLoopbackSetup?
        if let stored, stored.output(deviceUID: masterUID) != nil, stored.output(deviceUID: satelliteUID) != nil,
           usable.contains(where: { $0.uid == stored.inputDeviceUID }) {
            storedHere = stored
        }
        inputUID = storedHere?.inputDeviceUID ?? usable.first?.uid ?? ""
        let hasSpares = !(choices[masterUID]?.spare.isEmpty ?? true) && !(choices[satelliteUID]?.spare.isEmpty ?? true)
        if let storedHere {
            plan = storedHere.outputs.allSatisfy(\.isSpare) ? .spare : .borrow
        } else {
            plan = hasSpares ? .spare : .borrow
        }
        masterChannel = storedHere?.output(deviceUID: masterUID)?.channel ?? 0
        satelliteChannel = storedHere?.output(deviceUID: satelliteUID)?.channel ?? 0
        if let storedHere {
            inputChannelA = storedHere.inputChannelA
            inputChannelB = storedHere.inputChannelB
        }
        normaliseChannels()
    }

    /// The channels offered for a device under the current plan.
    func candidates(for uid: String) -> [UInt32] {
        let found = choices[uid]
        return (plan == .spare ? found?.spare : found?.borrowed) ?? []
    }

    /// Keeps each chosen channel inside the offered list when the plan changes.
    func normaliseChannels() {
        let master = candidates(for: masterUID)
        if let first = master.first, !master.contains(masterChannel) { masterChannel = first }
        let satellite = candidates(for: satelliteUID)
        if let first = satellite.first, !satellite.contains(satelliteChannel) { satelliteChannel = first }
        if plan == .spare { amplifierOffConfirmed = false }
    }

    var inputName: String { inputs.first { $0.uid == inputUID }?.name ?? "the input" }

    var setup: DeviceOffsetLoopbackSetup {
        let spare = plan == .spare
        return DeviceOffsetLoopbackSetup(
            inputDeviceUID: inputUID, inputChannelA: inputChannelA, inputChannelB: inputChannelB,
            outputs: [
                .init(deviceUID: masterUID, channel: masterChannel, isSpare: spare),
                .init(deviceUID: satelliteUID, channel: satelliteChannel, isSpare: spare),
            ])
    }

    var wiringText: String {
        ClockOffsetText.wiring(
            masterName: masterName, masterChannel: masterChannel, satelliteName: satelliteName, satelliteChannel: satelliteChannel,
            inputName: inputName, inputChannelA: inputChannelA, inputChannelB: inputChannelB)
    }

    /// Why Measure is unavailable, or nil when it can run.
    var blocker: String? {
        if case .measuring = phase { return "Measuring." }
        if inputs.isEmpty { return "No input with two line inputs is connected." }
        if inputChannelA == inputChannelB { return "Use two different input channels." }
        for (uid, name) in [(masterUID, masterName), (satelliteUID, satelliteName)] where candidates(for: uid).isEmpty {
            return plan == .spare
                ? "\(name) has no spare output channel. Choose \"Borrow a speaker output\"."
                : "\(name) has no speaker output to borrow."
        }
        if plan == .borrow, !amplifierOffConfirmed { return "Switch the borrowed amplifier off or unplug it, then confirm." }
        return nil
    }

    var canMeasure: Bool { blocker == nil }

    func measure() async {
        guard canMeasure else { return }
        phase = .measuring
        do {
            let outcome = try await perform(setup, plan == .borrow && amplifierOffConfirmed)
            var text = ClockOffsetText.result(
                masterName: masterName, satelliteName: satelliteName, masterSeconds: outcome.masterSeconds,
                satelliteSeconds: outcome.satelliteSeconds, masterRate: masterRate)
            if plan == .borrow {
                text += performAggregate == nil
                    ? " Reconnect the amplifier you switched off."
                    : " Leave the amplifier off if you measure for Lab too; otherwise reconnect it."
            }
            phase = .done(text)
        } catch {
            phase = .failed(ClockOffsetText.refusal(error))
        }
    }

    /// The Lab offset needs the same cables and runs after the satellite measurement (it stops playback, which the
    /// satellite measurement needs running).
    var hasAggregateStep: Bool { performAggregate != nil }

    var canMeasureAggregate: Bool {
        guard performAggregate != nil, canMeasure, case .done = phase else { return false }
        return aggregatePhase != .measuring
    }

    func measureAggregate() async {
        guard canMeasureAggregate, let performAggregate else { return }
        aggregatePhase = .measuring
        do {
            let record = try await performAggregate(setup, plan == .borrow && amplifierOffConfirmed)
            var text = ClockOffsetText.aggregateResult(
                masterName: masterName, satelliteName: satelliteName, offsetSeconds: record.offsetSeconds,
                rate: record.sampleRate)
            if plan == .borrow { text += " Reconnect the amplifier you switched off." }
            aggregatePhase = .done(text)
        } catch {
            aggregatePhase = .failed(ClockOffsetText.refusal(error))
        }
    }

    func reset() { phase = .setup; aggregatePhase = .setup }
}
