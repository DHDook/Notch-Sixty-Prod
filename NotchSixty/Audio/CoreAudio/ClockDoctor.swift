import CoreAudio
import Foundation

// E37 S3: the master choice and the basic clock doctor. Everything here is control plane and read only: it reads each
// device's clock sources and the satellite reports, and tells the user what it found. It never changes a device setting
// (V2-26 does) and never runs in an audio callback.

// MARK: Master choice

/// Which device should be the clock master: the one carrying the most main full-range or high-frequency ways, so the
/// most phase-sensitive paths are never resampled (design note, "Master choice").
enum ClockMasterAdvisor {
    /// A way's weight toward its device. Tweeters and full-range drivers count; a mid counts a little; woofers and
    /// subwoofers do not (a subwoofer-only satellite resamples on the low-frequency path and is the cheapest to resample).
    static func weight(of role: DriverRole?, hasLowPass: Bool) -> Int {
        switch role {
        case .tweeter, .fullRange: return 4
        case .midrange: return 2
        case .woofer, .subwoofer: return 0
        case nil: return hasLowPass ? 1 : 4
        }
    }

    /// Weights per device from a speaker routing (ways) or, when it is off, an output profile (semantic roles).
    /// Every used device gets an entry, even with weight 0, so "fewer than two devices" is judged on devices used.
    static func scores(
        routing: SpeakerRoutingConfiguration?, profile: OutputDeviceProfileConfiguration?
    ) -> [String: Int] {
        var result: [String: Int] = [:]
        if let routing, routing.enabled {
            for speaker in routing.speakers {
                for way in speaker.ways {
                    result[way.endpoint.deviceUID, default: 0] += weight(of: way.role, hasLowPass: way.lowPass != nil)
                }
            }
            return result
        }
        if let profile, profile.enabled {
            for assignment in profile.speakerAssignments {
                let front = assignment.role == .frontLeft || assignment.role == .frontRight
                // The LFE channel is bass only; the front pair's high frequencies come first.
                let value = assignment.role == .lowFrequencyEffects ? 0 : (front ? 5 : 4)
                result[assignment.destination.deviceUID, default: 0] += value
            }
            for sub in profile.subwooferAssignments { result[sub.destination.deviceUID, default: 0] += 0 }
        }
        return result
    }

    /// The device with the highest score. A tie goes to the selected output, then to the lowest UID, so the answer is
    /// deterministic. Nil when fewer than two devices are used (nothing to choose).
    static func recommendedMaster(scores: [String: Int], selectedUID: String?) -> String? {
        guard scores.count >= 2 else { return nil }
        let top = scores.values.max() ?? 0
        let leaders = scores.filter { $0.value == top }.map(\.key).sorted()
        if let selectedUID, leaders.contains(selectedUID) { return selectedUID }
        return leaders.first
    }
}

// MARK: Clock sources

struct DeviceClockSources: Equatable {
    /// The name of the clock the device runs from now (for example "Internal" or "Word Clock").
    var current: String?
    var available: [String]
}

protocol DeviceClockSourceReading {
    func clockSources(of deviceID: AudioDeviceID) -> DeviceClockSources?
}

struct CoreAudioClockSourceReader: DeviceClockSourceReading {
    func clockSources(of deviceID: AudioDeviceID) -> DeviceClockSources? {
        func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        }
        var listAddress = address(kAudioDevicePropertyClockSources)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &listAddress, 0, nil, &size) == noErr, size >= 4 else { return nil }
        var ids = [UInt32](repeating: 0, count: Int(size) / MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &listAddress, 0, nil, &size, &ids) == noErr else { return nil }
        var currentAddress = address(kAudioDevicePropertyClockSource)
        var currentID: UInt32 = 0
        var currentSize = UInt32(MemoryLayout<UInt32>.size)
        let hasCurrent = AudioObjectGetPropertyData(deviceID, &currentAddress, 0, nil, &currentSize, &currentID) == noErr
        func name(of id: UInt32) -> String {
            var nameAddress = address(kAudioDevicePropertyClockSourceNameForIDCFString)
            var source = id
            var cfName: Unmanaged<CFString>?
            let status = withUnsafeMutablePointer(to: &source) { sourcePointer in
                withUnsafeMutablePointer(to: &cfName) { namePointer -> OSStatus in
                    var translation = AudioValueTranslation(
                        mInputData: UnsafeMutableRawPointer(sourcePointer),
                        mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                        mOutputData: UnsafeMutableRawPointer(namePointer),
                        mOutputDataSize: UInt32(MemoryLayout<Unmanaged<CFString>?>.size))
                    var translationSize = UInt32(MemoryLayout<AudioValueTranslation>.size)
                    return AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &translationSize, &translation)
                }
            }
            if status == noErr, let cfName { return cfName.takeRetainedValue() as String }
            return "Source \(id)"
        }
        return DeviceClockSources(current: hasCurrent ? name(of: currentID) : nil, available: ids.map(name(of:)))
    }
}

// MARK: Advice

enum ClockDoctorAdvice {
    /// A source name that means the clock comes from outside the device.
    static func isExternal(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return ["word", "s/pdif", "spdif", "adat", "aes", "optical", "coax", "digital", "external", "sync", "lightpipe"]
            .contains { lowered.contains($0) }
    }

    /// Read-only advice for one non-master device: how to make it follow the master's clock, or why it cannot.
    static func advice(deviceName: String, masterName: String, sources: DeviceClockSources?) -> String {
        guard let sources, !sources.available.isEmpty else {
            return "\(deviceName) does not offer a selectable clock source, so it cannot follow \(masterName). "
                + "The app keeps it in step by resampling."
        }
        let external = sources.available.filter(isExternal)
        if let current = sources.current, isExternal(current) {
            return "\(deviceName) follows an external clock (\(current)). If that clock comes from \(masterName), "
                + "the app detects it within about a minute and stops resampling."
        }
        guard let choice = external.first else {
            return "\(deviceName) runs from its own clock only (\(sources.available.joined(separator: ", "))). "
                + "The app keeps it in step by resampling."
        }
        return "To share one clock: connect \(masterName)'s digital or word clock output to \(deviceName), set "
            + "\(deviceName)'s clock source to \(choice) in its own control panel, and keep \(masterName) on its internal clock. "
            + "Notch Sixty does not change the setting for you."
    }
}

// MARK: Rows

struct ClockDoctorRow: Identifiable, Equatable {
    var id: String { uid }
    let uid: String
    let name: String
    let isMaster: Bool
    /// One line of state ("Locked to X: no resampling", "Silent until locked", ...).
    let status: String
    /// Extra lines: the host-time warning and the setup advice.
    let notes: [String]
    /// E37 S4b: the offset line (measured, estimated or not checked since an event); nil when the offset view is off.
    var offsetLine: String?
    /// The satellite is up, so its offset can be measured now.
    var canMeasureOffset = false
    var offsetIsStale = false
    /// E37 S5: live health lines. `driftLine` is the drift reading, `aggregateLine` the stale-marked Lab offset (G27),
    /// `phaseLines` the phase error at each crossover between devices, `alarm` the implausible-drift alarm.
    var driftLine: String?
    var aggregateLine: String?
    var phaseLines: [String] = []
    var alarm: String?
}

enum ClockDoctorText {
    /// G11: after every start, wake or return the satellite is silent until the lock window ends; say so.
    static func status(report: SatelliteReport, masterName: String, lockedForSeconds: Double?) -> String {
        if case .waitingForDevice(let reason) = report.state { return "Waiting for the device: \(reason)" }
        switch report.followerState {
        case N60_CLOCK_STATE_BYPASS:
            return "Locked to \(masterName): no resampling"
        case N60_CLOCK_STATE_LOCKED:
            let held = lockedForSeconds.map { String(format: ", locked for %.0f s", $0) } ?? ""
            return String(format: "Locked, resampling %+.1f ppm%@", report.ratioPpm, held)
        case N60_CLOCK_STATE_LOCKING:
            return "Checking the clock ratio: silent until locked (a few seconds)"
        default:
            return "Measuring the clocks: silent until locked (a few seconds)"
        }
    }

    /// G9: a block with no valid host time cannot feed the rate estimate; a device that never gives one never locks.
    static func hostTimeNote(report: SatelliteReport) -> String? {
        guard report.hostTimeInvalidBlocks > 0 else { return nil }
        let locked = report.followerState == N60_CLOCK_STATE_LOCKED || report.followerState == N60_CLOCK_STATE_BYPASS
        let tail = locked ? "" : " If this keeps rising the device never locks and stays silent."
        return "\(report.hostTimeInvalidBlocks) blocks arrived without a valid host time from the device." + tail
    }
}

/// Builds the rows the card shows. Holds the time each satellite locked, so "locked for N s" counts from the lock.
final class ClockDoctorModel: ObservableObject {
    @Published private(set) var rows: [ClockDoctorRow] = []
    @Published private(set) var recommendedMasterUID: String?
    @Published private(set) var masterUID: String?
    private var lockedSince: [String: Date] = [:]
    private var staleTracker = ClockOffsetStaleTracker()
    private var attemptedRechecks: Set<String> = []
    private var currentRecheckKey: [String: String] = [:]
    /// E37 S4b: satellites whose stale offset should be re-checked now by the permanent loopback (G20).
    @Published private(set) var recheckUIDs: [String] = []
    private let sources: DeviceClockSourceReading

    init(sources: DeviceClockSourceReading = CoreAudioClockSourceReader()) { self.sources = sources }

    func update(
        reports: [SatelliteReport], devices: [AudioOutputDevice], masterUID: String?, recommended: String?, now: Date = Date(),
        offsets: DeviceOffsetTable? = nil, showOffsets: Bool = false, inputUIDs: Set<String> = [], measuring: Bool = false,
        drift: [String: ClockDriftRow.State] = [:], crossovers: [DeviceCrossover] = []
    ) {
        self.masterUID = masterUID
        recommendedMasterUID = recommended
        let masterName = devices.first { $0.uid == masterUID }?.name ?? "the master"
        var built: [ClockDoctorRow] = []
        var rechecks: [String] = []
        let masterRate = devices.first { $0.uid == masterUID }?.nominalSampleRate ?? 48_000
        if showOffsets { staleTracker.observe(reports, now: now) }
        if let masterUID {
            built.append(ClockDoctorRow(
                uid: masterUID, name: masterName, isMaster: true,
                status: "Clock master: the graph runs on this device's clock and it is never resampled", notes: []))
        }
        for report in reports {
            let device = devices.first { $0.uid == report.uid }
            let state = report.followerState
            let isLocked = state == N60_CLOCK_STATE_LOCKED || state == N60_CLOCK_STATE_BYPASS
            if isLocked, report.state == .running {
                if lockedSince[report.uid] == nil { lockedSince[report.uid] = now }
            } else {
                lockedSince[report.uid] = nil
            }
            let held = lockedSince[report.uid].map { now.timeIntervalSince($0) }
            var notes: [String] = []
            if let note = ClockDoctorText.hostTimeNote(report: report) { notes.append(note) }
            if state != N60_CLOCK_STATE_BYPASS, let device {
                notes.append(ClockDoctorAdvice.advice(
                    deviceName: device.name, masterName: masterName, sources: sources.clockSources(of: device.deviceID)))
            }
            var row = ClockDoctorRow(
                uid: report.uid, name: device?.name ?? report.uid, isMaster: false,
                status: ClockDoctorText.status(report: report, masterName: masterName, lockedForSeconds: held), notes: notes)
            if showOffsets, let masterUID {
                let record = device.flatMap {
                    offsets?.effectiveRecord(
                        masterUID: masterUID, masterRate: masterRate, satelliteUID: report.uid, satelliteRate: $0.nominalSampleRate)
                }
                let stale = staleTracker.staleness(uid: report.uid, record: record)
                row.offsetLine = ClockOffsetText.line(record: record, stale: stale, masterRate: masterRate)
                row.offsetIsStale = stale != nil
                row.canMeasureOffset = report.state == .running && isLocked
                let key = "\(report.uid)|\(stale?.since.timeIntervalSince1970 ?? 0)"
                currentRecheckKey[report.uid] = key
                if stale != nil, !attemptedRechecks.contains(key),
                   ClockOffsetRecheckPolicy.shouldRecheck(
                       report: report, masterUID: masterUID, isStale: true, setup: offsets?.loopback,
                       inputPresent: offsets?.loopback.map { inputUIDs.contains($0.inputDeviceUID) } ?? false, busy: measuring) {
                    rechecks.append(report.uid)
                }
            }
            // E37 S5: live health.
            var meterPPM: Double?
            if case .measured(let ppm, _) = drift[report.uid] { meterPPM = ppm }
            row.driftLine = ClockHealth.driftLine(meter: drift[report.uid], report: report)
            if report.state == .running {
                row.alarm = ClockHealth.driftAlarm(
                    deviceName: row.name, meterPPM: meterPPM, ratioPPM: isLocked ? report.ratioPpm : nil)
            }
            if showOffsets, let masterUID, let device {
                let record = offsets?.effectiveRecord(
                    masterUID: masterUID, masterRate: masterRate, satelliteUID: report.uid, satelliteRate: device.nominalSampleRate)
                row.phaseLines = ClockHealth.phaseLines(
                    uid: report.uid, crossovers: crossovers, record: record,
                    stale: staleTracker.staleness(uid: report.uid, record: record))
                if let aggregate = offsets?.aggregateRecord(referenceUID: masterUID, deviceUID: report.uid, sampleRate: masterRate) {
                    row.aggregateLine = ClockOffsetText.aggregateLine(
                        record: aggregate, stale: staleTracker.staleness(uid: report.uid, measuredAt: aggregate.measuredAt))
                }
            }
            built.append(row)
        }
        recheckUIDs = rechecks
        rows = built
    }

    /// The card calls this when it starts an automatic re-check, so a failure is not retried until the next stale event.
    func markRecheckAttempted(uid: String) {
        if let key = currentRecheckKey[uid] { attemptedRechecks.insert(key) }
    }
}
