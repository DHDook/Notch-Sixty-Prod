import Foundation

// E39 S8 part 2: what app volume for a group leaves behind on its members' own volumes, kept after the app quits.

/// E39 S8: a handover the device did not take, in its own volume.
struct FailedHandover: Equatable, Codable, Sendable {
    /// What it read before the first try: the level the app volume was playing over.
    var baselineDB: Double
    var baselineLevel: Double
    /// What it read after the last try.
    var readDB: Double
}

/// The level and Mute a former member has not taken onto its own controls yet, and the group it played them in (G149).
struct OwedGroupVolume: Equatable, Codable, Sendable {
    var level: Double
    var muted: Bool
    var group: Set<String>

    var configuration: MasterVolumeConfiguration { MasterVolumeConfiguration(level: level, muted: muted) }
}

/// A member's own volume before a handover turned it down (G148).
struct TurnedDownDevice: Equatable, Codable, Sendable {
    var beforeLevel: Double
    var beforeDB: Double
    var afterLevel: Double
    var afterDB: Double
    /// The app level the handover took off. The volume goes back only under this level or a lower one.
    var appLevel: Double
    var group: Set<String>
}

struct GroupVolumeMemory: Equatable, Codable, Sendable {
    var owed: [String: OwedGroupVolume] = [:]
    var failed: [String: FailedHandover] = [:]
    var turnedDown: [String: TurnedDownDevice] = [:]

    /// What can be used of a stored memory. An owed level that is no level counts as silence, never as louder.
    func validated() -> GroupVolumeMemory {
        var result = self
        let levels = MasterVolumeConfiguration.levelRange
        for (uid, value) in owed where !levels.contains(value.level) { result.owed[uid]?.level = 0 }
        result.failed = failed.filter {
            $0.value.baselineDB.isFinite && $0.value.readDB.isFinite && levels.contains($0.value.baselineLevel)
        }
        result.turnedDown = turnedDown.filter {
            $0.value.beforeDB.isFinite && $0.value.afterDB.isFinite && levels.contains($0.value.beforeLevel)
                && levels.contains($0.value.afterLevel) && levels.contains($0.value.appLevel)
        }
        return result
    }
}

protocol GroupVolumePersisting: AnyObject {
    func storedGroupVolumeMemory() -> GroupVolumeMemory
    func storeGroupVolumeMemory(_ memory: GroupVolumeMemory)
}

extension UserDefaultsMasterVolumeStore: GroupVolumePersisting {
    static let groupVolumeMemoryKey = "audio.outputGroup.volumeMemory"

    func storedGroupVolumeMemory() -> GroupVolumeMemory {
        guard let data = defaults.data(forKey: Self.groupVolumeMemoryKey),
              let memory = try? JSONDecoder().decode(GroupVolumeMemory.self, from: data) else { return GroupVolumeMemory() }
        return memory.validated()
    }

    func storeGroupVolumeMemory(_ memory: GroupVolumeMemory) {
        guard memory != GroupVolumeMemory() else { return defaults.removeObject(forKey: Self.groupVolumeMemoryKey) }
        guard let data = try? JSONEncoder().encode(memory) else { return }
        defaults.set(data, forKey: Self.groupVolumeMemoryKey)
    }
}
