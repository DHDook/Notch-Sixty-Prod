import Foundation

// E30 S3 (`e30.everyday`): how old a room correction is, and whether the system changed since it was measured.
//
// A new design records a `MeasurementContext` (output device, routing, speaker arrangement) and the deployed summary
// carries a copy, so the Room Correction page and the Dashboard can compare it with the live system without the
// project. Older designs have no context and show their age only. The sample rate and the volume are never part of
// the context (designs are built per rate and the volume does not change the room). Everything here is control
// plane: it never changes sound, never blocks and is never modal. The reminder is off until the user picks an
// interval (owner, 11 Dec 2026, Q8). Value types and a date comparison only; no audio maths.

/// What the system looked like when a correction was measured and designed.
struct MeasurementContext: Codable, Equatable, Sendable {
    var outputUID: String?
    /// Fingerprint of the output routing and speaker routing structure (trims removed), as `SystemCalibrationStamp`.
    var routing: UInt64
    /// Fingerprint of the speaker arrangement (channel layout, ways, sub count).
    var arrangement: UInt64

    init(outputUID: String?, routing: UInt64, arrangement: UInt64) {
        self.outputUID = outputUID
        self.routing = routing
        self.arrangement = arrangement
    }

    init(stamp: SystemCalibrationStamp) {
        self.init(outputUID: stamp.outputUID, routing: stamp.routing, arrangement: stamp.arrangement)
    }

    enum Change: Equatable, Sendable { case output, routing, arrangement }

    /// What differs from `recorded`, in a fixed order.
    func changes(from recorded: MeasurementContext) -> [Change] {
        var result: [Change] = []
        if outputUID != recorded.outputUID { result.append(.output) }
        if routing != recorded.routing { result.append(.routing) }
        if arrangement != recorded.arrangement { result.append(.arrangement) }
        return result
    }
}

/// The reminder interval. nil months is off.
enum CorrectionFreshnessSettings {
    static let defaultsKey = "N60.correctionFreshnessMonths"
    static let choices = [0, 3, 6, 12]

    /// 0 (off), 3, 6 or 12. Anything else reads as off.
    static func months(_ defaults: UserDefaults = ProductProcessEnvironment.preferences) -> Int {
        let value = defaults.integer(forKey: defaultsKey)
        return choices.contains(value) ? value : 0
    }

    static func label(_ months: Int) -> String { months == 0 ? "Off" : "\(months) months" }
}

struct CorrectionFreshnessReport: Equatable, Sendable {
    /// "Measured 4 months ago", or nil when the measurement date is unknown.
    var ageText: String?
    /// Why the correction may be out of date; empty when the reminder is off or nothing is stale.
    var reasons: [String]

    var isStale: Bool { !reasons.isEmpty }

    /// The note for the Room Correction page and the Dashboard; nil when not stale.
    var note: String? {
        guard isStale else { return nil }
        return "This room correction may be out of date: " + reasons.joined(separator: ", ") + ". Consider measuring again."
    }
}

enum CorrectionFreshness {
    static func report(
        summary: RoomCorrectionCalibrationSummary?, current: MeasurementContext?, intervalMonths: Int, now: Date = Date(),
        calendar: Calendar = .current
    ) -> CorrectionFreshnessReport {
        guard let summary else { return CorrectionFreshnessReport(ageText: nil, reasons: []) }
        let measured = summary.measurementDate ?? summary.designDate
        var reasons: [String] = []
        if intervalMonths > 0 {
            if let limit = calendar.date(byAdding: .month, value: intervalMonths, to: measured), now >= limit {
                reasons.append("it was measured more than \(intervalMonths) months ago")
            }
            if let recorded = summary.measurementContext, let current {
                for change in current.changes(from: recorded) {
                    switch change {
                    case .output: reasons.append("the output device changed")
                    case .routing: reasons.append("the output routing changed")
                    case .arrangement: reasons.append("the speaker arrangement changed")
                    }
                }
            }
        }
        return CorrectionFreshnessReport(ageText: ageText(from: measured, now: now, calendar: calendar), reasons: reasons)
    }

    static func ageText(from date: Date, now: Date, calendar: Calendar = .current) -> String {
        guard now > date else { return "Measured today" }
        let parts = calendar.dateComponents([.month, .day], from: date, to: now)
        let months = parts.month ?? 0
        if months >= 12 {
            let years = months / 12
            return "Measured \(years) \(years == 1 ? "year" : "years") ago"
        }
        if months >= 1 { return "Measured \(months) \(months == 1 ? "month" : "months") ago" }
        let days = parts.day ?? 0
        if days >= 1 { return "Measured \(days) \(days == 1 ? "day" : "days") ago" }
        return "Measured today"
    }
}
