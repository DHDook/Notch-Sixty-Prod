import Foundation

// E8 S14 (behind `e8.active-commissioning`): commissioning aids for an active speaker. Control plane only; nothing
// here runs in an audio callback.
//
// Mute, solo, Identify and the held first start never change the stored routing. They are an overlay applied when the
// routing is compiled for the graph: every way gets one extra ROUTE entry on its own output, from the same source, at
// gain 0 (pass) or -1 (cancel). The way's own entry has gain 1, so a cancel entry sums the lane to exact silence (1 x s
// and -1 x s are both exact in floating point), while the way's filters, limiter, delay and latency alignment stay as
// they were. The entry set is the same whether or not anything is silenced, so a mute or solo is a live ROUTE gain edit
// (the core ramps it over 5 ms) and never a graph rebuild.

/// Which ways are silenced right now. Session only: never persisted, cleared on Stop and on a profile change.
struct SpeakerCommissioningState: Equatable, Sendable {
    var muted: Set<UUID> = []
    var soloed: Set<UUID> = []
    /// The way Identify is playing on; every other way is silenced while it plays.
    var identifying: UUID?
    /// True while at least one way's output or role has not been confirmed: programme audio is held at silence.
    var holdProgramme = false

    var isDefault: Bool { muted.isEmpty && soloed.isEmpty && identifying == nil && !holdProgramme }
    /// A mute or solo the user set (the Dashboard notice); Identify and the first-start hold have their own wording.
    var hasMuteOrSolo: Bool { !muted.isEmpty || !soloed.isEmpty }

    /// Solo and Identify are for the running session only. Mute is also session state, but the user sees it, so it stays
    /// until they clear it or the way is gone.
    func clearingTransient() -> SpeakerCommissioningState {
        var next = self
        next.soloed = []
        next.identifying = nil
        return next
    }

    /// Drops ways that no longer exist (profile change, way removed).
    func pruned(to wayIDs: Set<UUID>) -> SpeakerCommissioningState {
        var next = self
        next.muted.formIntersection(wayIDs)
        next.soloed.formIntersection(wayIDs)
        if let identifying, !wayIDs.contains(identifying) { next.identifying = nil }
        return next
    }

    /// Whether `wayID` is silenced. Priority: Identify (only its way sounds), then the held first start, then solo
    /// (only soloed ways sound), then mute.
    func isSilenced(_ wayID: UUID) -> Bool {
        if let identifying { return wayID != identifying }
        if holdProgramme { return true }
        if !soloed.isEmpty { return !soloed.contains(wayID) || muted.contains(wayID) }
        return muted.contains(wayID)
    }

    /// Raw matrix entries (outputs no way owns, sums and splits) are silenced whenever any solo, Identify or hold is
    /// active; a plain mute leaves them alone.
    var silencesRawOutputs: Bool { identifying != nil || holdProgramme || !soloed.isEmpty }
}

/// What the overlay could not do.
struct SpeakerCommissioningOverlay: Equatable, Sendable {
    var routing: SpeakerRoutingConfiguration
    /// Ways whose output already carries the most ROUTE entries the core allows, so they cannot be silenced.
    var unsilenceable: [UUID]
}

extension SpeakerRoutingConfiguration {
    /// The routing the graph is compiled from while commissioning is on. Disabled routing is returned unchanged.
    func applyingCommissioning(_ state: SpeakerCommissioningState) -> SpeakerCommissioningOverlay {
        guard enabled else { return SpeakerCommissioningOverlay(routing: self, unsilenceable: []) }
        var next = self
        var perOutput: [PhysicalOutputEndpoint: Int] = [:]
        for speaker in speakers { for way in speaker.ways { perOutput[way.endpoint, default: 0] += 1 } }
        for entry in matrix { perOutput[entry.output, default: 0] += 1 }
        var blocked: [UUID] = []
        if state.silencesRawOutputs {
            for index in next.matrix.indices { next.matrix[index].gain = 0 }
        }
        for speaker in speakers {
            for way in speaker.ways {
                guard perOutput[way.endpoint, default: 0] < Int(N60_ROUTE_MAX_ENTRIES) else {
                    if state.isSilenced(way.id) { blocked.append(way.id) }
                    continue
                }
                next.matrix.append(RoutingMatrixEntry(
                    source: speaker.source, output: way.endpoint, gain: state.isSilenced(way.id) ? -1 : 0))
            }
        }
        return SpeakerCommissioningOverlay(routing: next, unsilenceable: blocked)
    }

    /// Every way, in speaker order.
    var allWays: [RoutedWay] { speakers.flatMap(\.ways) }
}

// MARK: Confirmation of a way's output

/// What was confirmed for one way: the output it drives and its role at the time.
struct SpeakerCommissioningConfirmation: Codable, Equatable, Sendable {
    var endpoint: PhysicalOutputEndpoint
    var role: DriverRole?
}

/// The user's "this is the right driver" answers, per way and per output device UID. A changed output or role makes the
/// stored answer stop matching, so the way needs checking again; `reconcile` also drops answers the routing no longer
/// has (an output reassignment clears the way's confirmation).
struct SpeakerCommissioningConfirmations: Codable, Equatable, Sendable {
    /// device UID -> way ID -> confirmation
    var byDevice: [String: [UUID: SpeakerCommissioningConfirmation]] = [:]

    /// The ways that must be identified before programme audio plays: new, or changed output or role.
    func unconfirmedWays(in routing: SpeakerRoutingConfiguration, deviceUID: String) -> [UUID] {
        guard routing.enabled else { return [] }
        let known = byDevice[deviceUID] ?? [:]
        return routing.allWays.filter { way in
            known[way.id] != SpeakerCommissioningConfirmation(endpoint: way.endpoint, role: way.role)
        }.map(\.id)
    }

    mutating func confirm(_ wayIDs: [UUID], in routing: SpeakerRoutingConfiguration, deviceUID: String) {
        var known = byDevice[deviceUID] ?? [:]
        for way in routing.allWays where wayIDs.contains(way.id) {
            known[way.id] = SpeakerCommissioningConfirmation(endpoint: way.endpoint, role: way.role)
        }
        byDevice[deviceUID] = known
    }

    /// Removes answers that no longer match the routing or whose way is gone.
    mutating func reconcile(with routing: SpeakerRoutingConfiguration) {
        let ways = Dictionary(routing.allWays.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (uid, known) in byDevice {
            let kept = known.filter { id, record in
                guard let way = ways[id] else { return false }
                return record == SpeakerCommissioningConfirmation(endpoint: way.endpoint, role: way.role)
            }
            byDevice[uid] = kept.isEmpty ? nil : kept
        }
    }
}

/// Saves the confirmations (a small JSON blob in the app's defaults). Injectable so tests use their own suite.
struct SpeakerCommissioningConfirmationStore {
    var defaults: UserDefaults = ProductProcessEnvironment.preferences
    var key = "n60.e8.commissioningConfirmations"

    func load() -> SpeakerCommissioningConfirmations {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(SpeakerCommissioningConfirmations.self, from: data) else { return .init() }
        return value
    }

    func save(_ value: SpeakerCommissioningConfirmations) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}

// MARK: Identify

enum SpeakerIdentifyError: Error, Equatable, LocalizedError {
    case routingRequired
    case wayNotFound
    case noProtectingFilter
    case noPassband
    case notRunning

    var errorDescription: String? {
        switch self {
        case .routingRequired: return "Identify needs the routing matrix switched on."
        case .wayNotFound: return "That driver is not in the routing matrix."
        case .noProtectingFilter:
            return "Identify will not play on a driver with no protecting filter and limiter. Give it a high-pass or low-pass and switch its limiter on first."
        case .noPassband:
            return "This driver's passband is too narrow at this sample rate for the Identify noise."
        case .notRunning: return "Start audio first; Identify plays through the running routing."
        }
    }
}

/// The Identify signal: band-limited pink noise inside the way's protected passband at a fixed low level.
enum SpeakerIdentify {
    static let levelDB = -40.0
    static let durationSeconds = 4.0
    static let seed = 8_014

    static func settings(for way: RoutedWay, sampleRate: Double) throws -> SignalGeneratorSettings {
        guard way.isProtectedMeasurementCandidate else { throw SpeakerIdentifyError.noProtectingFilter }
        guard let band = way.protectedPassband(sampleRate: sampleRate) else { throw SpeakerIdentifyError.noPassband }
        var settings = SignalGeneratorSettings()
        settings.kind = .bandLimitedPink
        settings.levelDB = levelDB
        settings.ceilingDB = levelDB
        settings.lowHz = max(10, band.lowerBound)
        settings.highHz = min(0.45 * sampleRate, band.upperBound)
        settings.seed = seed
        settings.muteOtherAudio = true
        settings.autoStopSeconds = durationSeconds
        guard settings.stageParams(active: true, sampleRate: sampleRate) != nil else { throw SpeakerIdentifyError.noPassband }
        return settings
    }

    /// The program lane the noise plays on: the speaker's own lane, or every program lane for a subwoofer source (the
    /// bass management feeds the sub lane, and every other way is silenced).
    static func selection(for speaker: RoutedSpeaker) -> SignalGeneratorLaneSelection {
        speaker.source.kind == .program ? .lane(speaker.source.index) : .allProgram(includeLFE: false)
    }
}
