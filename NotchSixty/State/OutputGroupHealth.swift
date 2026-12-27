import Foundation

// E39 S8 (design note 8; Q12, owner 16 Dec 2026): one health light per device of the output group, shown on the
// Dashboard and the Signal path page, and the drift and delay columns of the Output Routing page (G8, G18). Control plane
// only: it reads what the transport already reports (satellite reports, the start offset check, the E37 drift alarm) and
// words it. No measurement maths: the drift and offset figures come from libn60core through those readings. With
// `e39.multi-dac` off, or for one device, there is no group and the list is empty.

/// One device of the group, as the UI shows it.
struct OutputGroupDeviceHealth: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Audio is stopped.
        case stopped
        /// The session is starting, or the device is not yet locked to the leader's clock.
        case starting
        case running
        /// The device, or the group because of it, is waiting.
        case waiting
        /// Its clock differs from the leader's by more than real clocks do (E37 Q5).
        case drift
        /// The start offset check moved past its warn limit, or could not check.
        case offsetWarning
        /// The start offset check stopped the group.
        case offsetStop

        var title: String {
            switch self {
            case .stopped: "Stopped"
            case .starting: "Starting"
            case .running: "Running"
            case .waiting: "Waiting"
            case .drift: "Drift"
            case .offsetWarning: "Offset warning"
            case .offsetStop: "Offset stop"
            }
        }

        var level: StatusLevel {
            switch self {
            case .stopped: .off
            case .running: .good
            case .starting, .waiting, .drift, .offsetWarning: .attention
            case .offsetStop: .problem
            }
        }
    }

    var id: String { uid }
    var uid: String
    var name: String
    var isLeader: Bool
    var state: State
    var detail: String
    /// The Output Routing page's two columns.
    var driftText: String
    var delayText: String

    var accessibilityText: String { "\(name): \(state.title). \(detail)" }
}

/// Words the group's state. Pure.
struct OutputGroupHealthReading {
    var group: OutputGroup
    var lifecycle: AudioLifecycleState
    var names: [String: String] = [:]
    var present: Set<String>
    var reports: [SatelliteReport] = []
    var offsets: [String: OutputGroupOffsetStatus] = [:]
    /// The statuses of the start that stopped the group, kept until the next start.
    var stoppedOffsets: [String: OutputGroupOffsetStatus] = [:]
    var meterPPM: [String: Double] = [:]
    var clockSync = true

    var devices: [OutputGroupDeviceHealth] {
        group.orderedForTransport.map { device(uid: $0.deviceUID) }
    }

    private func device(uid: String) -> OutputGroupDeviceHealth {
        let leader = uid == group.leaderUID
        var out = OutputGroupDeviceHealth(
            uid: uid, name: names[uid] ?? uid, isLeader: leader, state: .stopped, detail: "Audio is stopped.",
            driftText: "not running", delayText: "not running")
        func set(_ state: OutputGroupDeviceHealth.State, _ detail: String) -> OutputGroupDeviceHealth {
            out.state = state
            out.detail = detail
            return out
        }
        let stop = stoppedOffsets[uid].flatMap { $0.state == .stop ? $0 : nil }
        if let stop { out.delayText = stop.delayText }
        guard present.contains(uid) else {
            out.driftText = "waiting"
            return set(.waiting, "Not connected. The whole group waits for it.")
        }
        switch lifecycle {
        case .idle, .failed:
            if let stop {
                return set(.offsetStop, "Stopped the group: moved \(Self.moved(stop)). Re-measure offset, then start again.")
            }
            return out
        case .stopping:
            return out
        case .recoveringOutput, .waitingForInputDevice:
            return set(.waiting, "Connected. The group is waiting to start again.")
        case .outputHeldByAnotherApp:
            return set(.waiting, "Waiting: another app holds the output.")
        case .requestingPermission, .creatingTap, .creatingAggregate, .openingOutput, .starting, .reconfiguring, .switchingInput:
            return set(.starting, "The group is starting.")
        case .running:
            break
        }
        let report = reports.first { $0.uid == uid }
        if leader {
            out.driftText = "clock leader"
            out.delayText = "reference"
            return set(.running, "Clock leader.")
        }
        guard let report else {
            // No satellite path (`e37.clock-sync` off): macOS keeps the devices together and nothing is checked.
            let why = clockSync ? "" : " (clock sync off)"
            out.driftText = "not measured" + why
            out.delayText = "not checked" + why
            return set(.running, "Playing. Drift and offset are not measured.")
        }
        if case .waitingForDevice(let reason) = report.state {
            out.driftText = "waiting"
            out.delayText = "waiting"
            return set(.waiting, "Waiting for the device: \(reason).")
        }
        let following = report.followerState == N60_CLOCK_STATE_LOCKED || report.followerState == N60_CLOCK_STATE_BYPASS
        switch report.followerState {
        case N60_CLOCK_STATE_BYPASS: out.driftText = "shared clock"
        case N60_CLOCK_STATE_LOCKED: out.driftText = String(format: "%+.1f ppm", report.ratioPpm)
        default: out.driftText = "locking"
        }
        let offset = offsets[uid]
        out.delayText = offset?.delayText ?? "measuring"
        let drifting = ClockHealth.driftAlarm(
            deviceName: out.name, meterPPM: meterPPM[uid], ratioPPM: following ? report.ratioPpm : nil) != nil
        if let offset, offset.state == .stop {
            return set(.offsetStop, "Moved \(Self.moved(offset)) from where it was measured. Re-measure offset.")
        }
        if drifting {
            return set(.drift, "Its clock is far from the leader's. Check its sample rate.")
        }
        if let offset {
            if offset.state == .warn {
                return set(.offsetWarning, "Started \(Self.moved(offset)) from where it was measured. Check Measure offset.")
            }
            if case .unchecked(let reason) = offset.state {
                return set(.offsetWarning, "Offset not checked: \(reason).")
            }
        }
        guard following else { return set(.starting, "Silent until locked to the leader's clock.") }
        return set(.running, report.followerState == N60_CLOCK_STATE_BYPASS
            ? "Shares the leader's clock." : "Follows the leader's clock.")
    }

    private static func moved(_ status: OutputGroupOffsetStatus) -> String {
        OutputGroupOffsetStatus.milliseconds(status.movedSeconds ?? 0)
    }
}

extension AudioIOEngine {
    /// One entry per device of the playing group, leader first; empty with the flag off or for one device.
    var outputGroupDeviceHealth: [OutputGroupDeviceHealth] {
        guard let group = activeOutputGroup else { return [] }
        var names = recovery.groupMemberNames
        for device in outputDevices { names[device.uid] = device.name }
        let clockSync = FeatureFlags().isEnabled(.clockSync)
        return OutputGroupHealthReading(
            group: group, lifecycle: lifecycleState, names: names, present: Set(outputDevices.map(\.uid)),
            reports: clockDoctorReports(), offsets: outputGroupOffsetStatuses, stoppedOffsets: recovery.groupOffsetStop,
            meterPPM: clockSync ? satelliteClockReadings(paced: true) : [:], clockSync: clockSync
        ).devices
    }
}
