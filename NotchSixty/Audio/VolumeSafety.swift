import Combine
import Foundation

// E30 S5: the control-plane state of volume protection: the maximum-level limit, the volume each Playback System
// remembers, and what macOS would play to if the app stopped. The rules live in `AudioIOEngine+VolumeSafety.swift`, the
// maths in the core (`n60_measure_volume_limit_level`). Main actor only; the render path never reads any of it.
//
// None of it is in a system snapshot, a profile or a backup: a restore on this Mac or another must never raise a limit or
// bring back a louder level.

/// A Playback System's remembered volume. It applies only to the same output with the same kind of volume control: a level
/// means something else anywhere else.
struct SystemVolumeRecord: Codable, Equatable, Sendable {
    var outputUID: String
    /// `MasterVolumeControlMode.rawValue`.
    var controlMode: String
    var level: Double

    var isValid: Bool { level.isFinite && MasterVolumeConfiguration.levelRange.contains(level) }
}

@MainActor
protocol VolumeSafetyPersisting: AnyObject {
    /// dB, at most 0; nil for no limit.
    var volumeLimitDB: Double? { get set }
    var remembersVolumePerSystem: Bool { get set }
    /// Keyed by the Playback System's id.
    var systemVolumes: [String: SystemVolumeRecord] { get set }
}

extension UserDefaultsMasterVolumeStore: VolumeSafetyPersisting {
    static let volumeLimitKey = "audio.masterVolume.limitDB"
    static let perSystemKey = "audio.masterVolume.perSystem"
    static let systemVolumesKey = "audio.masterVolume.bySystemID"

    var volumeLimitDB: Double? {
        get {
            guard let stored = defaults.object(forKey: Self.volumeLimitKey) else { return nil }
            // Fail quiet: a stored limit that cannot be read as one is the lowest limit, not none.
            guard let value = stored as? Double, value.isFinite else { return VolumeSafetyState.limitRange.lowerBound }
            return min(max(value, VolumeSafetyState.limitRange.lowerBound), VolumeSafetyState.limitRange.upperBound)
        }
        set { defaults.set(newValue, forKey: Self.volumeLimitKey) }
    }

    var remembersVolumePerSystem: Bool {
        get { defaults.bool(forKey: Self.perSystemKey) }
        set { defaults.set(newValue, forKey: Self.perSystemKey) }
    }

    var systemVolumes: [String: SystemVolumeRecord] {
        get {
            let stored = defaults.dictionary(forKey: Self.systemVolumesKey) as? [String: Data] ?? [:]
            return stored.compactMapValues { try? JSONDecoder().decode(SystemVolumeRecord.self, from: $0) }.filter(\.value.isValid)
        }
        set { defaults.set(newValue.compactMapValues { try? JSONEncoder().encode($0) }, forKey: Self.systemVolumesKey) }
    }
}

enum VolumeSafetyError: LocalizedError, Equatable {
    /// The software volume is locked; the text says why and what to do.
    case locked(String)
    case limitNeedsUnlock(String)
    case limitPreventsFullLevel
    case invalidLimit

    var errorDescription: String? {
        switch self {
        case .locked(let reason): reason
        case .limitNeedsUnlock(let reason): "The maximum level was not changed. \(reason)"
        case .limitPreventsFullLevel: "Turn the maximum level off first."
        case .invalidLimit: "The maximum level must be between \(Int(VolumeSafetyState.limitRange.lowerBound)) and 0 dB."
        }
    }
}

@MainActor
@Observable
final class VolumeSafetyState {
    nonisolated static let limitRange = -60.0...0.0
    /// What Settings offers.
    static let limitChoicesDB: [Double] = [-3, -6, -10, -15, -20, -25, -30, -40]
    /// A device rounds a written level to its own steps; this much over the limit still counts as at it.
    static let deviceTolerance = 0.002

    /// `e30.everyday`; tests switch it directly. Off: nothing here limits, locks, remembers or shows anything.
    var isEnabled = FeatureFlags().isEnabled(.everyday)
    private(set) var limitDB: Double?
    private(set) var remembersVolumePerSystem = false
    private(set) var systemVolumes: [String: SystemVolumeRecord] = [:]
    /// The macOS default output, and the devices in each aggregate or Multi-Output Device the crash gate looks at. Cached:
    /// the volume controls ask for them on every redraw.
    private(set) var defaultOutputUID: String?
    private(set) var outputMembers: [String: [String]] = [:]

    @ObservationIgnored private var store: VolumeSafetyPersisting?
    /// Injected by tests before the first use.
    @ObservationIgnored var monitor = DefaultOutputMonitor.shared
    @ObservationIgnored var previousOutput: PreviousOutputStoring = UserDefaultsPreviousOutputStore()
    @ObservationIgnored var membersOfOutput: @MainActor (String) -> [String] = AggregateOutputMembers.uids(ofOutput:)
    @ObservationIgnored private var subscription: AnyCancellable?
    /// The device level the limit could not bring down, so a device that refuses is told once and not written in a loop.
    @ObservationIgnored var refusedDeviceLevel: (outputUID: String, level: Double)?
    /// The output that left or cannot be read, until a volume is read again: it comes back no louder than its stored level,
    /// and a lower level or a mute set meanwhile is kept.
    @ObservationIgnored var awaitedOutputUID: String?
    /// The message this feature put on screen, so only it is cleared again.
    @ObservationIgnored var shownMessage: String?
    /// A volume a system switch restored while playback was being started again: put back if that start is refused.
    @ObservationIgnored var switchToUndo: (before: SystemVolumeRecord, restored: SystemVolumeRecord)?
    /// The system whose restored volume was taken back, and the level of the system before it that plays instead: that level
    /// is not remembered as this system's own until the volume is changed.
    @ObservationIgnored var undoneSystem: (id: UUID, playing: SystemVolumeRecord)?

    /// Loads the stored values once.
    func connect(_ store: VolumeSafetyPersisting) {
        guard self.store == nil else { return }
        self.store = store
        limitDB = store.volumeLimitDB
        remembersVolumePerSystem = store.remembersVolumePerSystem
        systemVolumes = store.systemVolumes
    }

    /// Reads the default output if the monitor has not yet, and what it consists of. Runs before a volume is first used on
    /// an output and at every device change, never from a view.
    func refreshSystemOutputs(playing: Set<String> = []) { storeSystemOutput(monitor.uidForGate(), playing: playing) }

    private func storeSystemOutput(_ uid: String?, playing: Set<String>) {
        if defaultOutputUID != uid { defaultOutputUID = uid }
        var members: [String: [String]] = [:]
        for output in playing.union([uid, previousOutput.previousOutputUID].compactMap { $0 }) where output != N60_VD_DEVICE_UID {
            members[output] = membersOfOutput(output)
        }
        if outputMembers != members { outputMembers = members }
    }

    /// `uids` and the devices inside those that are aggregates.
    func includingMembers(_ uids: Set<String>) -> Set<String> { uids.union(uids.flatMap { outputMembers[$0] ?? [] }) }

    /// Follows the macOS default output; `onChange` runs after each new value has been stored.
    func followDefaultOutput(playing: @escaping @MainActor () -> Set<String>, onChange: @escaping @MainActor () -> Void) {
        guard subscription == nil else { return }
        subscription = monitor.$defaultOutputUID.combineLatest(monitor.$hasRead).sink { [weak self] uid, read in
            MainActor.assumeIsolated {
                guard let self, read, self.defaultOutputUID != uid else { return }
                self.storeSystemOutput(uid, playing: playing())
                onChange()
            }
        }
        monitor.start()
    }

    /// The devices macOS plays to without the app: its default output, and, while the virtual driver is that default, the
    /// output stored before it, which macOS is expected to go back to when the virtual device disappears.
    var systemOutputUIDs: Set<String> {
        guard let uid = defaultOutputUID else { return [] }
        guard uid == N60_VD_DEVICE_UID, let previous = previousOutput.previousOutputUID else {
            return includingMembers([uid])
        }
        return includingMembers([uid, previous])
    }

    func setLimit(_ dB: Double?) {
        limitDB = dB
        store?.volumeLimitDB = dB
        refusedDeviceLevel = nil
    }

    /// Turning it off forgets the remembered volumes, so turning it on again never restores an old one.
    func setRemembersVolumePerSystem(_ on: Bool) {
        remembersVolumePerSystem = on
        store?.remembersVolumePerSystem = on
        if !on { setSystemVolumes([:]) }
    }

    func setSystemVolumes(_ volumes: [String: SystemVolumeRecord]) {
        guard systemVolumes != volumes else { return }
        systemVolumes = volumes
        store?.systemVolumes = volumes
    }
}
