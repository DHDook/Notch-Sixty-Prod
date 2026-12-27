import Foundation

// E39 S6a (design note 4, S6 build approach decisions 2 to 4): the offset check at every output group start. The core's
// `n60_clock_offset_estimate` fits each member's stamp window against the leader's (all the fitting maths is in libn60core);
// this file holds only the control logic: which estimate counts, what it is compared with, and what the user is told.
// Pure value types, no Core Audio and no state of their own.

/// The unexplained offset stored at a group start for one leader and member pair: the estimate minus what the HAL
/// latencies and the satellite path's own latency already explain, so it does not change with the buffer size. A loopback
/// measurement (E37 S4) stores it with `measured: true`; the first start with none stored stores it with `measured: false`.
struct StartOffsetBaseline: Codable, Equatable, Sendable {
    var leaderUID: String
    var leaderRate: Double
    var memberUID: String
    var memberRate: Double
    var seconds: Double
    var measured: Bool
    var storedAt: Date
}

extension DeviceOffsetTable {
    func startBaseline(leaderUID: String, leaderRate: Double, memberUID: String, memberRate: Double) -> StartOffsetBaseline? {
        (startBaselines ?? []).last {
            $0.leaderUID == leaderUID && $0.memberUID == memberUID && abs($0.leaderRate - leaderRate) < Self.rateTolerance
                && abs($0.memberRate - memberRate) < Self.rateTolerance
        }
    }

    /// Stores `new`, replacing a baseline of the same pair and rates.
    mutating func storeStartBaseline(_ new: StartOffsetBaseline) {
        var all = startBaselines ?? []
        all.removeAll {
            $0.leaderUID == new.leaderUID && $0.memberUID == new.memberUID && abs($0.leaderRate - new.leaderRate) < Self.rateTolerance
                && abs($0.memberRate - new.memberRate) < Self.rateTolerance
        }
        all.append(new)
        startBaselines = all
    }
}

/// What the core's estimator said about one member (the Swift mirror of `n60_clock_offset_result`).
struct SatelliteOffsetEstimate: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case ok
        case insufficient
        case unstable
    }

    var uid: String
    var status: Status
    /// How much later the member presents a graph frame than the leader, reported device latencies included.
    var offsetSeconds: Double
    var residualRmsSeconds: Double
}

/// One member's offset state, for the Devices part's delay column and the engine's last-error line.
struct OutputGroupOffsetStatus: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// The check has not finished (waiting for lock, or recording the window).
        case measuring
        /// Within the warn limit of the stored baseline.
        case ok
        /// First start with no baseline stored: the unexplained offset was stored, nothing was checked.
        case baselineStored
        /// Moved more than the warn limit from the stored baseline.
        case warn
        /// Moved more than the stop limit: the group stops and asks for a new measurement.
        case stop
        /// The core had too few or too scattered stamps: the member plays with its reported expectation.
        case unchecked(String)
    }

    var uid: String
    var state: State
    /// The member's presentation delay against the leader (estimate), when there is one.
    var estimateSeconds: Double?
    /// The estimate minus what the reported latencies explain.
    var unexplainedSeconds: Double?
    /// How far the unexplained part moved from the stored baseline.
    var movedSeconds: Double?

    /// The Devices part's delay cell.
    var delayText: String {
        switch state {
        case .measuring: return "measuring"
        case .unchecked(let reason): return estimateSeconds.map { Self.milliseconds($0) + " (reported; " + reason + ")" } ?? reason
        case .ok, .baselineStored, .warn, .stop:
            guard let estimateSeconds else { return "not running" }
            switch state {
            case .warn: return Self.milliseconds(estimateSeconds) + ", moved " + Self.milliseconds(movedSeconds ?? 0)
            case .stop: return Self.milliseconds(estimateSeconds) + ", moved " + Self.milliseconds(movedSeconds ?? 0) + ": re-measure"
            default: return Self.milliseconds(estimateSeconds)
            }
        }
    }

    static func milliseconds(_ seconds: Double) -> String { String(format: "%.2f ms", seconds * 1_000) }
}

enum OutputGroupOffsetPolicy {
    struct Member: Equatable {
        var uid: String
        var name: String
        var rate: Double
        var estimate: SatelliteOffsetEstimate?
        /// The member's and the leader's reported device latency, and the satellite path's own; the core subtracts them.
        var latencySeconds: Double
        var leaderLatencySeconds: Double
        var addedLatencySeconds: Double
    }

    struct Evaluation: Equatable {
        var statuses: [OutputGroupOffsetStatus] = []
        /// Baselines to store (first starts only; a warned or stopped member keeps its stored baseline).
        var newBaselines: [StartOffsetBaseline] = []
        var warning: String?
        /// Set when a member moved above the stop limit: the group stops with this text.
        var stopMessage: String?
    }

    static func evaluate(leaderUID: String, leaderRate: Double, members: [Member], table: DeviceOffsetTable?, now: Date = Date())
        -> Evaluation
    {
        var out = Evaluation()
        var warnings: [String] = []
        var stops: [String] = []
        for member in members {
            guard let estimate = member.estimate else {
                out.statuses.append(OutputGroupOffsetStatus(uid: member.uid, state: .measuring))
                continue
            }
            switch estimate.status {
            case .insufficient, .unstable:
                let reason = estimate.status == .insufficient ? "too few timing samples" : "timing too uneven"
                out.statuses.append(OutputGroupOffsetStatus(uid: member.uid, state: .unchecked(reason)))
                warnings.append("\(member.name): offset not checked (\(reason)); playing with its reported latency.")
                continue
            case .ok:
                break
            }
            let baseline = table?.startBaseline(
                leaderUID: leaderUID, leaderRate: leaderRate, memberUID: member.uid, memberRate: member.rate)
            var judged = n60_clock_offset_judgement()
            let verdict = n60_clock_offset_judge(
                estimate.offsetSeconds, member.leaderLatencySeconds, member.latencySeconds, member.addedLatencySeconds,
                baseline == nil ? 0 : 1, baseline?.seconds ?? 0, &judged)
            let unexplained = judged.unexplainedSeconds
            if verdict == UInt32(N60_CLOCK_OFFSET_JUDGE_BAD_ARGUMENT) {
                out.statuses.append(OutputGroupOffsetStatus(uid: member.uid, state: .unchecked("timing not usable")))
                warnings.append("\(member.name): offset not checked (timing not usable).")
                continue
            }
            if verdict == UInt32(N60_CLOCK_OFFSET_JUDGE_NO_BASELINE) {
                out.statuses.append(OutputGroupOffsetStatus(
                    uid: member.uid, state: .baselineStored, estimateSeconds: estimate.offsetSeconds,
                    unexplainedSeconds: unexplained, movedSeconds: 0))
                out.newBaselines.append(StartOffsetBaseline(
                    leaderUID: leaderUID, leaderRate: leaderRate, memberUID: member.uid, memberRate: member.rate,
                    seconds: unexplained, measured: false, storedAt: now))
                continue
            }
            let moved = judged.movedSeconds
            let state: OutputGroupOffsetStatus.State = verdict == UInt32(N60_CLOCK_OFFSET_JUDGE_STOP) ? .stop
                : verdict == UInt32(N60_CLOCK_OFFSET_JUDGE_WARN) ? .warn : .ok
            out.statuses.append(OutputGroupOffsetStatus(
                uid: member.uid, state: state, estimateSeconds: estimate.offsetSeconds, unexplainedSeconds: unexplained,
                movedSeconds: moved))
            switch state {
            case .stop:
                stops.append("\(member.name) is \(OutputGroupOffsetStatus.milliseconds(moved)) out of step with where it was measured.")
            case .warn:
                warnings.append("\(member.name) started \(OutputGroupOffsetStatus.milliseconds(moved)) away from where it was measured.")
            default:
                break
            }
        }
        if !stops.isEmpty {
            out.stopMessage = "The output group stopped. " + stops.joined(separator: " ")
                + " Re-measure offset (Measure offset on the Transport page), then start again."
        } else if !warnings.isEmpty {
            out.warning = warnings.joined(separator: " ") + " Check Measure offset if the sound image moved."
        }
        return out
    }
}
