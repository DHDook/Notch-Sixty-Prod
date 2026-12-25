import Foundation

// E39 S6c (G47, G49): where the measured offsets between output devices are kept, and which clock path plays them. A
// measured offset belongs to two devices and their rates, not to a Playback System. One device's session keeps it in its
// output device profile; applying speakers to an output group clears that profile, so with `e39.multi-dac` on the table is
// also kept per Mac, in the store that already keeps per-output values. Main actor, control plane only; never sets an arm.

@MainActor
protocol DeviceOffsetPersisting: AnyObject {
    func deviceOffsetTable() -> DeviceOffsetTable?
    func storeDeviceOffsetTable(_ table: DeviceOffsetTable)
}

extension UserDefaultsMasterVolumeStore: DeviceOffsetPersisting {
    static let deviceOffsetsKey = "audio.outputGroup.deviceOffsets"

    func deviceOffsetTable() -> DeviceOffsetTable? {
        defaults.data(forKey: Self.deviceOffsetsKey).flatMap { try? JSONDecoder().decode(DeviceOffsetTable.self, from: $0) }
    }

    func storeDeviceOffsetTable(_ table: DeviceOffsetTable) {
        guard let data = try? JSONEncoder().encode(table) else { return }
        defaults.set(data, forKey: Self.deviceOffsetsKey)
    }
}

extension DeviceOffsetTable {
    /// This table with every record of `other` it does not hold, or holds an older one of.
    func merged(with other: DeviceOffsetTable) -> DeviceOffsetTable {
        var result = self
        for record in other.records {
            let own = effectiveRecord(
                masterUID: record.masterUID, masterRate: record.masterRate, satelliteUID: record.satelliteUID,
                satelliteRate: record.satelliteRate)
            if own.map({ $0.measuredAt < record.measuredAt }) ?? true { result.store(record) }
        }
        for record in other.aggregateRecords ?? [] {
            let own = aggregateRecord(
                referenceUID: record.referenceUID, deviceUID: record.deviceUID, sampleRate: record.sampleRate)
            if own.map({ $0.measuredAt < record.measuredAt }) ?? true { result.storeAggregate(record) }
        }
        for baseline in other.startBaselines ?? [] {
            let own = startBaseline(
                leaderUID: baseline.leaderUID, leaderRate: baseline.leaderRate, memberUID: baseline.memberUID,
                memberRate: baseline.memberRate)
            if own.map({ $0.storedAt < baseline.storedAt }) ?? true { result.storeStartBaseline(baseline) }
        }
        result.loopback = loopback ?? other.loopback
        return result
    }
}

/// How the devices of an output group are kept in time.
enum OutputGroupClockPath: String, Codable, Equatable, Sendable {
    case satellites, aggregate

    /// The path a group in these settings plays on, by the session's rule; nil without a group.
    static func current(arrangement: SystemArrangement?, routing: SpeakerRoutingConfiguration?) -> OutputGroupClockPath? {
        guard FeatureFlags.isEnabledProcessWide(.multiDAC), let routing, routing.enabled else { return nil }
        let group = arrangement?.outputs.group ?? routing.outputGroup
        let devices = Set(routing.outputEndpoints.map(\.deviceUID)).union(group?.deviceUIDs ?? [])
        guard devices.count > 1 else { return nil }
        return FeatureFlags.isEnabledProcessWide(.clockSync) && devices.count - 1 <= Int(N60_SATELLITE_MAX_SLOTS) ? .satellites : .aggregate
    }
}

extension AudioIOEngine {
    private var deviceOffsetStore: DeviceOffsetPersisting? {
        FeatureFlags().isEnabled(.multiDAC) ? masterVolumeStore as? DeviceOffsetPersisting : nil
    }

    /// The measured offsets in force: the output device profile's, and for a group also the ones kept for this Mac.
    var storedDeviceOffsets: DeviceOffsetTable? {
        let own = outputDeviceProfileConfiguration?.deviceOffsets
        guard activeOutputGroup != nil, let kept = deviceOffsetStore?.deviceOffsetTable() else { return own }
        return own.map(kept.merged) ?? kept
    }

    /// What a backup carries (E39 S6c, G123): the measured offsets kept for this Mac. The last group starts stay behind:
    /// they describe this Mac's own starts. nil with nothing measured. The flag does not matter here or in the restore:
    /// Erase removes the stored offsets either way, so its backup has to hold them.
    var deviceOffsetsForBackup: DeviceOffsetTable? {
        guard var table = (masterVolumeStore as? DeviceOffsetPersisting)?.deviceOffsetTable() else { return nil }
        table.startBaselines = nil
        return table == DeviceOffsetTable() ? nil : table
    }

    /// Adds a restored backup's offsets to the ones kept for this Mac; the newer measurement of a pair wins. The next start
    /// uses them. Values no measurement can give are left out.
    func restoreDeviceOffsets(fromBackup backup: DeviceOffsetTable?) {
        guard var table = backup, let store = masterVolumeStore as? DeviceOffsetPersisting else { return }
        table.startBaselines = nil
        table.records.removeAll {
            !$0.residualSeconds.isFinite || abs($0.residualSeconds) > Self.largestRestoredOffsetSeconds
        }
        table.aggregateRecords?.removeAll {
            !$0.offsetSeconds.isFinite || abs($0.offsetSeconds) > Self.largestRestoredOffsetSeconds
        }
        store.storeDeviceOffsetTable(store.deviceOffsetTable().map { $0.merged(with: table) } ?? table)
    }

    /// Far beyond what two output devices can differ by; a file with more was not written by a measurement.
    private static let largestRestoredOffsetSeconds = 1.0

    /// Stores `table` after a measurement or a start check. A group without a profile gets none made for it.
    func commitDeviceOffsets(_ table: DeviceOffsetTable, because reason: StaticString) {
        if let store = deviceOffsetStore {
            store.storeDeviceOffsetTable(store.deviceOffsetTable().map(table.merged) ?? table)
            if activeOutputGroup != nil, outputDeviceProfileConfiguration == nil { return }
        }
        var profile = outputDeviceProfileConfiguration ?? OutputDeviceProfileConfiguration()
        profile.deviceOffsets = table
        commitOutputDeviceProfileConfiguration(profile, after: publishingNothing(because: reason))
    }

    /// Whether playback through `routePlan`'s devices runs on satellites, which take each device's offset out themselves, or
    /// on a Core Audio aggregate, which leaves it in: the session's own rule (`CoreAudioNChannelTransportSession`).
    func playsOnSatellites(_ routePlan: LiveNChannelOutputRoutePlan) -> Bool {
        SatelliteOutputController.isEligible(
            routePlan: routePlan, selectedOutputUID: routePlan.referenceDeviceUID,
            flagEnabled: FeatureFlags().isEnabled(.clockSync))
            && SatelliteOutputController.layout(routePlan: routePlan, devices: outputDevices) != nil
    }
}
