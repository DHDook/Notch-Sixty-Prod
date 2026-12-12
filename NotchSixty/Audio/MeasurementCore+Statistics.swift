import Foundation

/// E21 S15 part 3n (G122): Swift face of the core's small statistics over repeat captures (`n60/measure.h`: column
/// mean, circular mean, repeatability RMS, mean phase consistency, mean and RMS). Swift only lays the values out as a
/// rows x columns matrix (rows are captures, columns are frequency points) and calls the core. Offline only: every
/// call may allocate and runs on the main actor or an analysis task, never an audio callback.
extension MeasurementCore {
    /// Row-major values of `rows` (all the same length) or nil when they are empty or ragged.
    private static func matrix(_ rows: [[Double]]) -> (values: [Double], rows: UInt32, columns: UInt32)? {
        guard let width = rows.first?.count, rows.count <= Int(UInt32.max), width <= Int(UInt32.max),
              rows.allSatisfy({ $0.count == width }) else { return nil }
        return (rows.flatMap { $0 }, UInt32(rows.count), UInt32(width))
    }

    /// Per column, the mean of the rows (summed in row order). Empty for no rows.
    static func columnMeans(_ rows: [[Double]]) -> [Double] {
        guard let m = matrix(rows) else { return [] }
        var out = [Double](repeating: 0, count: Int(m.columns))
        _ = n60_measure_column_mean(m.values, m.rows, m.columns, 0, &out)
        return out
    }

    /// Per column, the circular mean of the rows' phases (radians).
    static func columnCircularMeans(_ rows: [[Double]]) -> [Double] {
        guard let m = matrix(rows) else { return [] }
        return (0..<Int(m.columns)).map { c in
            let column = (0..<Int(m.rows)).map { m.values[$0 * Int(m.columns) + c] }
            return n60_measure_circular_mean(column, UInt64(column.count))
        }
    }

    /// wrap(a[i] - b[i]) per point; nil when the lengths differ.
    static func phaseDifference(_ a: [Double], _ b: [Double]) -> [Double]? {
        guard a.count == b.count else { return nil }
        var out = [Double](repeating: 0, count: a.count)
        n60_measure_phase_difference(a, b, UInt64(a.count), &out)
        return out
    }

    /// Repeatability: RMS distance of every value from its column mean; nil for an empty or ragged matrix.
    static func repeatRMS(_ rows: [[Double]]) -> Double? {
        guard let m = matrix(rows), m.columns > 0 else { return nil }
        return n60_measure_repeat_rms(m.values, m.rows, m.columns)
    }

    /// Mean over columns of the length of the rows' mean unit phase vector; nil for an empty, ragged or non-finite matrix.
    static func meanPhaseConsistency(_ rows: [[Double]]) -> Double? {
        guard let m = matrix(rows), m.columns > 0 else { return nil }
        let value = n60_measure_mean_circular_consistency(m.values, m.rows, m.columns)
        return value.isNaN ? nil : value
    }

    /// Arithmetic mean; NaN for none.
    static func mean(_ values: [Double]) -> Double { n60_measure_mean(values, UInt64(values.count)) }

    /// sqrt(sum x^2 / n); NaN for none.
    static func rms(_ values: [Double]) -> Double { n60_measure_rms(values, UInt64(values.count)) }
}
