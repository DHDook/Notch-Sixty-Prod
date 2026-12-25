import Foundation
import SwiftUI

// E37 S4a: the measured fixed offset between output devices, stored in the output device profile (it belongs to the device
// set, like `referenceDeviceUID`). Only the unreported part is stored, the residual: the loopback-measured offset minus
// the difference the app could already see (each device's HAL latency and the satellite path's own latency). At run time a
// device's latency is what it reports now plus the stored residual, so a buffer-size change needs no new measurement; a rate
// or device change does (the key holds both rates).

/// One measured device pair.
struct DeviceOffsetRecord: Codable, Equatable, Sendable {
    enum Method: String, Codable, Sendable {
        /// Loopback cables from both devices into one two-input device (E37 S4a; Q12: the only method in v1).
        case loopback
    }

    var masterUID: String
    var masterRate: Double
    var satelliteUID: String
    var satelliteRate: Double
    /// Seconds the satellite plays later than its reported latencies say (negative: earlier).
    var residualSeconds: Double
    /// The repeats' range, in master-rate frames.
    var spreadMasterFrames: Double
    var measuredAt: Date
    var method: Method = .loopback
}

/// Where the loopback cables go: one two-input device, and per output device the cabled channel.
struct DeviceOffsetLoopbackSetup: Codable, Equatable, Sendable {
    struct Output: Codable, Equatable, Sendable {
        var deviceUID: String
        /// Zero-based output channel on that device.
        var channel: UInt32
        /// true: a channel no speaker uses (permanent cable, automatic re-checks allowed). false: a borrowed speaker channel
        /// whose amplifier the user switched off (Q13), so the cable is temporary.
        var isSpare: Bool
    }

    var inputDeviceUID: String
    /// Zero-based input channels: A takes the master's cable, B the satellite's.
    var inputChannelA: UInt32
    var inputChannelB: UInt32
    var outputs: [Output]

    func output(deviceUID: String) -> Output? { outputs.first { $0.deviceUID == deviceUID } }

    enum CableRefusal: Error, Equatable {
        /// A cable marked spare is on a channel a speaker way or matrix output uses (Q13: spare means unused).
        case spareChannelInUse(deviceUID: String, channel: UInt32)
        /// A borrowed speaker channel needs the user's "this amplifier is off or unplugged" confirmation (Q13): the probe
        /// bypasses the way's crossover and limiter.
        case borrowedChannelNeedsConfirmation(deviceUID: String, channel: UInt32)
        /// The cabled channel is not an output of the running path, so whether it drives a speaker cannot be checked.
        case channelUnavailable(deviceUID: String, channel: UInt32)
    }

    /// Q13 (owner, 3 Dec 2026): checks the cabled output channels against what the running path drives. `isDriven` says
    /// whether a cable's channel carries anything from the graph (true), nothing (false), or is not part of the path (nil:
    /// refused). The engine answers it from the live route plan's flattened channels, not from the stored routing, so a
    /// session with no routing (an output device profile) is checked too.
    func checkCables(amplifierOffConfirmed: Bool, isDriven: (Output) -> Bool?) throws {
        for output in outputs {
            guard let used = isDriven(output) else {
                throw CableRefusal.channelUnavailable(deviceUID: output.deviceUID, channel: output.channel)
            }
            if output.isSpare, used {
                throw CableRefusal.spareChannelInUse(deviceUID: output.deviceUID, channel: output.channel)
            }
            if !output.isSpare, !amplifierOffConfirmed {
                throw CableRefusal.borrowedChannelNeedsConfirmation(deviceUID: output.deviceUID, channel: output.channel)
            }
        }
    }
}

/// E37 S4c (Q11 (ii)): the offset between two devices as the HAL measurement aggregate plays them, measured with the same
/// loopback cables. Calibration and Lab captures run on that aggregate (Q3), so a capture of a speaker on a non-reference
/// device carries this offset; the satellite path removes its own offset (S4a), so the capture is shifted by this one
/// before an alignment is designed. The whole offset is stored (not a residual): the aggregate's internal alignment is
/// not reported per device. Keyed by the aggregate's reference (clock) device, the other device and the one rate the
/// aggregate runs at.
struct AggregateOffsetRecord: Codable, Equatable, Sendable {
    var referenceUID: String
    var deviceUID: String
    var sampleRate: Double
    /// Seconds `deviceUID` plays later than `referenceUID` through the aggregate (negative: earlier).
    var offsetSeconds: Double
    /// The repeats' range, in frames at `sampleRate`.
    var spreadFrames: Double
    var measuredAt: Date
}

struct DeviceOffsetTable: Codable, Equatable, Sendable {
    var records: [DeviceOffsetRecord] = []
    var loopback: DeviceOffsetLoopbackSetup?
    /// E37 S4c: the aggregate's offsets, beside the satellite records. Optional so a table stored before S4c (or with no
    /// aggregate measurement) encodes byte-identically.
    var aggregateRecords: [AggregateOffsetRecord]?
    /// E39 S6a: the unexplained offset at the last group starts (see `StartOffsetBaseline`). Optional so a table stored
    /// before E39 (or never started as a group) encodes byte-identically.
    var startBaselines: [StartOffsetBaseline]?

    /// How much later `deviceUID` plays than `referenceUID` through the measurement aggregate at `sampleRate`. nil: not
    /// measured with this clock device, pair and rate. A record measured with the other device as the aggregate's clock
    /// is not negated: which device is the clock changes the aggregate's alignment. 0 for the reference itself.
    func aggregateOffsetSeconds(referenceUID: String, deviceUID: String, sampleRate: Double) -> Double? {
        if referenceUID == deviceUID { return 0 }
        let all = aggregateRecords ?? []
        func find(_ ref: String, _ dev: String) -> AggregateOffsetRecord? {
            all.last { $0.referenceUID == ref && $0.deviceUID == dev && abs($0.sampleRate - sampleRate) < Self.rateTolerance }
        }
        return find(referenceUID, deviceUID)?.offsetSeconds
    }

    /// The stored aggregate record for this clock device, device and rate (for display); nil when not measured.
    func aggregateRecord(referenceUID: String, deviceUID: String, sampleRate: Double) -> AggregateOffsetRecord? {
        (aggregateRecords ?? []).last {
            $0.referenceUID == referenceUID && $0.deviceUID == deviceUID && abs($0.sampleRate - sampleRate) < Self.rateTolerance
        }
    }

    /// Stores `new`, replacing a record of the same clock device, device and rate.
    mutating func storeAggregate(_ new: AggregateOffsetRecord) {
        var all = aggregateRecords ?? []
        all.removeAll {
            abs($0.sampleRate - new.sampleRate) < Self.rateTolerance
                && $0.referenceUID == new.referenceUID && $0.deviceUID == new.deviceUID
        }
        all.append(new)
        aggregateRecords = all
    }

    /// Two nominal rates are the same setting when they differ by less than this.
    static let rateTolerance = 0.5

    /// The residual for this pair at these rates: the stored record, or a reversed one negated (after the master override
    /// swapped the roles, the same two converters are measured from the other side). Any other pair or rate: nil.
    func residualSeconds(masterUID: String, masterRate: Double, satelliteUID: String, satelliteRate: Double) -> Double? {
        record(masterUID: masterUID, masterRate: masterRate, satelliteUID: satelliteUID, satelliteRate: satelliteRate)
            .map(\.residualSeconds)
            ?? record(masterUID: satelliteUID, masterRate: satelliteRate, satelliteUID: masterUID, satelliteRate: masterRate)
                .map { -$0.residualSeconds }
    }

    /// The stored record for this pair as seen from this master: a reversed record comes back swapped and negated (the same
    /// two converters measured from the other side). For display; the residual alone comes from `residualSeconds`.
    func effectiveRecord(masterUID: String, masterRate: Double, satelliteUID: String, satelliteRate: Double) -> DeviceOffsetRecord? {
        if let direct = record(masterUID: masterUID, masterRate: masterRate, satelliteUID: satelliteUID, satelliteRate: satelliteRate) {
            return direct
        }
        guard var reversed = record(
            masterUID: satelliteUID, masterRate: satelliteRate, satelliteUID: masterUID, satelliteRate: masterRate) else { return nil }
        reversed.masterUID = masterUID
        reversed.masterRate = masterRate
        reversed.satelliteUID = satelliteUID
        reversed.satelliteRate = satelliteRate
        reversed.residualSeconds = -reversed.residualSeconds
        return reversed
    }

    /// Stores `new`, replacing a record of the same pair and rates in either direction.
    mutating func store(_ new: DeviceOffsetRecord) {
        records.removeAll {
            Self.samePair($0, masterUID: new.masterUID, masterRate: new.masterRate, satelliteUID: new.satelliteUID,
                          satelliteRate: new.satelliteRate)
                || Self.samePair($0, masterUID: new.satelliteUID, masterRate: new.satelliteRate, satelliteUID: new.masterUID,
                                 satelliteRate: new.masterRate)
        }
        records.append(new)
    }

    private func record(masterUID: String, masterRate: Double, satelliteUID: String, satelliteRate: Double) -> DeviceOffsetRecord? {
        records.last {
            Self.samePair($0, masterUID: masterUID, masterRate: masterRate, satelliteUID: satelliteUID, satelliteRate: satelliteRate)
        }
    }

    private static func samePair(
        _ r: DeviceOffsetRecord, masterUID: String, masterRate: Double, satelliteUID: String, satelliteRate: Double
    ) -> Bool {
        r.masterUID == masterUID && r.satelliteUID == satelliteUID && abs(r.masterRate - masterRate) < rateTolerance
            && abs(r.satelliteRate - satelliteRate) < rateTolerance
    }
}

extension LiveNChannelOutputRoutePlan {
    /// E37 S4a (Q13): every flattened physical channel the graph can drive on this plan: program channels, subwoofer
    /// channels and routed outputs. A superset is safe here: it can only make a "spare" cable count as used.
    var drivenPhysicalChannels: Set<UInt32> {
        Set(programPhysicalChannels + subwooferPhysicalChannels + routedOutputPhysicalChannels)
    }
}

/// E37 S4a (G10): each device's path latency for the routing compiler's alignment, keyed by device UID.
enum DeviceLatencyCompensation {
    struct Device: Equatable {
        var uid: String
        var rate: Double
        /// HAL latency, safety offset and stream latency; nil when it could not be read (counted as 0).
        var halLatencySeconds: Double?
        /// What the satellite path adds (0 for the master).
        var addedLatencySeconds: Double
        /// E39 S6a (Q10): the core's start estimate of how much later this device presents a graph frame than the master,
        /// HAL latencies included. It replaces the nominal `halLatencySeconds + addedLatencySeconds` for a satellite; nil
        /// (no group, flag off, or the check could not run) keeps the nominal value, so the map is unchanged.
        var estimatedOffsetSeconds: Double? = nil
    }

    struct Entry: Equatable {
        var seconds: Double
        /// false: reported latencies only (no stored residual for this pair and rates): "estimated" in the UI (S4b).
        var measured: Bool
    }

    /// The master and every running satellite. A satellite's latency is its reported latency plus the stored residual for
    /// the pair; the master's is its reported latency.
    static func entries(master: Device, satellites: [Device], table: DeviceOffsetTable?) -> [String: Entry] {
        var out: [String: Entry] = [master.uid: Entry(seconds: master.halLatencySeconds ?? 0, measured: true)]
        for sat in satellites {
            let residual = table?.residualSeconds(
                masterUID: master.uid, masterRate: master.rate, satelliteUID: sat.uid, satelliteRate: sat.rate)
            let path = sat.estimatedOffsetSeconds.map { (master.halLatencySeconds ?? 0) + $0 }
                ?? (sat.halLatencySeconds ?? 0) + sat.addedLatencySeconds
            out[sat.uid] = Entry(seconds: path + (residual ?? 0), measured: residual != nil)
        }
        return out
    }

    static func seconds(_ entries: [String: Entry]) -> [String: Double] { entries.mapValues(\.seconds) }

    /// Rebuild threshold: a map whose alignment would move by less than this many graph frames keeps the running graph.
    static let rebuildThresholdFrames = 0.25

    /// Whether the alignment `new` asks for differs from `old` by at least the threshold at `sampleRate`. Only differences
    /// between devices matter (the compiler aligns to the latest), so both maps are compared relative to their maximum.
    static func moved(from old: [String: Double], to new: [String: Double], sampleRate: Double) -> Bool {
        func relative(_ m: [String: Double]) -> [String: Double] {
            let top = m.values.max() ?? 0
            return m.mapValues { top - $0 }
        }
        let a = relative(old), b = relative(new)
        for uid in Set(a.keys).union(b.keys) where abs((a[uid] ?? 0) - (b[uid] ?? 0)) * sampleRate >= rebuildThresholdFrames {
            return true
        }
        return false
    }
}

private struct DeviceOffsetStoreKey: EnvironmentKey {
    static var defaultValue: (@MainActor (DeviceOffsetTable) -> Void)? { nil }
}

extension EnvironmentValues {
    /// E37 S4b: set once at the root; saves a measured offset table into the selected Playback System.
    var deviceOffsetStore: (@MainActor (DeviceOffsetTable) -> Void)? {
        get { self[DeviceOffsetStoreKey.self] }
        set { self[DeviceOffsetStoreKey.self] = newValue }
    }
}
