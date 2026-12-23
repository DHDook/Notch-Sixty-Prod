import Foundation

// E39 S6b: the core's capture shift (`n60_measure_shift_capture`). Worker thread only.
extension MeasurementCore {
    /// `samples` advanced by `advanceFrames` (which may be fractional or negative), same length, zero-filled.
    static func shiftCapture(_ samples: [Float], advanceFrames: Double) throws -> [Float] {
        var shifted = [Float](repeating: 0, count: samples.count)
        let status = shifted.withUnsafeMutableBufferPointer { out in
            samples.withUnsafeBufferPointer { input in
                n60_measure_shift_capture(
                    input.baseAddress, UInt64(input.count), advanceFrames, out.baseAddress, UInt64(out.count))
            }
        }
        guard status == N60_MEASURE_OK else { throw MeasurementCaptureShiftError(status: status) }
        return shifted
    }
}

struct MeasurementCaptureShiftError: Error, Equatable, LocalizedError {
    var status: Int32
    var errorDescription: String? { "The output group's device offset could not be removed from the measurement (code \(status))." }
}
