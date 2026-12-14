import Foundation

// E39 S1 (design note 2): the common nominal rate of an output group. Control logic, not audio maths: it intersects
// what each member's HAL reports (discrete rates arrive as zero-width ranges, continuous ones as real ranges) and picks
// one rate every member runs natively. Nothing ever resamples to hide a mismatch (AGENTS.md section 3), so no common
// rate refuses the group with a reason naming each device and its rates. Pure; main actor or any thread.

/// What the resolver needs to know about one member: its name for the refusal text and its available rates.
struct OutputGroupRateCandidate: Equatable, Sendable {
    var deviceUID: String
    var name: String
    var availableSampleRateRanges: [AudioSampleRateRange]

    init(deviceUID: String, name: String, availableSampleRateRanges: [AudioSampleRateRange]) {
        self.deviceUID = deviceUID
        self.name = name
        self.availableSampleRateRanges = availableSampleRateRanges
    }

    init(_ device: AudioOutputDevice) {
        self.init(deviceUID: device.uid, name: device.name, availableSampleRateRanges: device.availableSampleRateRanges)
    }

    func supports(_ rate: Double) -> Bool { availableSampleRateRanges.contains { $0.contains(rate) } }

    /// The rates as the refusal shows them: "44.1, 48, 96 kHz" or "8-384 kHz" for a range.
    var ratesText: String {
        guard !availableSampleRateRanges.isEmpty else { return "no rates" }
        func kHz(_ hz: Double) -> String {
            let value = hz / 1_000
            return value.rounded() == value ? String(Int(value)) : String(format: "%g", value)
        }
        let parts = availableSampleRateRanges
            .sorted { $0.minimum < $1.minimum }
            .map { $0.minimum == $0.maximum ? kHz($0.minimum) : "\(kHz($0.minimum))-\(kHz($0.maximum))" }
        return parts.joined(separator: ", ") + " kHz"
    }
}

enum OutputGroupRateIssue: Error, Equatable, Sendable, LocalizedError {
    /// A member the device list does not have (unplugged or renamed).
    case deviceUnavailable(String)
    /// No rate every member runs natively. Each entry is a device name and its rates.
    case noCommonRate([String])

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable(let uid):
            return "\(uid) is not connected, so the output's sample rate cannot be chosen."
        case .noCommonRate(let devices):
            return "These devices share no sample rate: \(devices.joined(separator: "; ")). "
                + "Notch Sixty does not resample between devices; choose devices with a rate in common."
        }
    }
}

enum OutputGroupRateResolver {
    /// Rates a continuous range is probed at, besides every discrete rate and range edge the members report: the
    /// 8 kHz family through 384 kHz. Covers every rate the app supports (the standard eight among them).
    static let probeRates: [Double] = [
        8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 64_000, 88_200, 96_000,
        128_000, 176_400, 192_000, 352_800, 384_000,
    ]

    /// Every rate all `members` support, ascending. Each member's discrete rates and range edges are candidates, plus
    /// `probeRates`, so two continuous ranges that overlap still share the standard rates inside the overlap.
    static func commonRates(_ members: [OutputGroupRateCandidate]) -> [Double] {
        guard !members.isEmpty else { return [] }
        var candidates = Set(probeRates)
        for member in members {
            for range in member.availableSampleRateRanges where range.minimum > 0 && range.maximum.isFinite {
                candidates.insert(range.minimum)
                candidates.insert(range.maximum)
            }
        }
        return candidates.filter { rate in members.allSatisfy { $0.supports(rate) } }.sorted()
    }

    /// The rate the group runs at. `members` is in transport order or any order; `leaderUID` names the leader.
    /// - The leader's current rate when every member supports it (no rate change on the leader).
    /// - Otherwise the highest common rate not above `sourceRate`; with no source rate, the highest common rate.
    /// - When every common rate is above the source rate, the lowest of them.
    /// - No common rate: refused, naming every member and its rates.
    static func resolve(
        members: [OutputGroupRateCandidate],
        leaderCurrentRate: Double?,
        sourceRate: Double? = nil
    ) -> Result<Double, OutputGroupRateIssue> {
        let common = commonRates(members)
        guard !common.isEmpty else {
            return .failure(.noCommonRate(members.map { "\($0.name) (\($0.ratesText))" }))
        }
        if let leaderCurrentRate, leaderCurrentRate > 0, members.allSatisfy({ $0.supports(leaderCurrentRate) }) {
            return .success(leaderCurrentRate)
        }
        guard let sourceRate, sourceRate > 0 else { return .success(common[common.count - 1]) }
        if let below = common.last(where: { $0 <= sourceRate }) { return .success(below) }
        return .success(common[0])
    }

    /// The same, from an output group and the device list: the leader's nominal rate is its current rate. A member
    /// missing from `devices` is refused by UID.
    static func resolve(
        group: OutputGroup, devices: [AudioOutputDevice], sourceRate: Double? = nil
    ) -> Result<Double, OutputGroupRateIssue> {
        let byUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        var candidates: [OutputGroupRateCandidate] = []
        for member in group.orderedForTransport {
            guard let device = byUID[member.deviceUID] else { return .failure(.deviceUnavailable(member.deviceUID)) }
            candidates.append(OutputGroupRateCandidate(device))
        }
        return resolve(
            members: candidates, leaderCurrentRate: byUID[group.leaderUID]?.nominalSampleRate, sourceRate: sourceRate)
    }
}
