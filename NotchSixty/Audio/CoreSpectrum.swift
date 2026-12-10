import Foundation

/// Swift face of the core spectrum and convolution helpers (`n60/measure.h` v9, E21 S14 part 2, gaps G6 and G78).
///
/// Shell analysis maths (BRIR capture compensation, MIMO row-gain bounds, the unrouted plant model, the spectrogram,
/// the analysis meters and the loopback probe) use these instead of Accelerate, so the maths live in libn60core.
/// Never call from an audio callback: the one-shot functions allocate, and the plan is a worker-thread object.
extension MeasurementCore {
    /// |X[k]|^2 for k = 0 ... size/2 of `samples` zero padded (or cut) to `size` points (a power of two, at least 4).
    /// Unnormalised DFT. Nil on a bad size.
    static func powerSpectrum(_ samples: [Float], size: Int) -> [Double]? {
        guard size >= 4 else { return nil }
        var power = [Double](repeating: 0, count: size / 2 + 1)
        let status = samples.withUnsafeBufferPointer { x in
            power.withUnsafeMutableBufferPointer { out in
                n60_measure_power_spectrum(x.baseAddress, UInt64(x.count), UInt64(size), out.baseAddress, UInt64(out.count))
            }
        }
        return status == N60_MEASURE_OK ? power : nil
    }

    /// Full linear convolution, `a.count + b.count - 1` samples; empty when either input is empty or on failure.
    static func convolve(_ a: [Float], _ b: [Float]) -> [Float] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        var out = [Float](repeating: 0, count: a.count + b.count - 1)
        var produced: UInt64 = 0
        let status = a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                out.withUnsafeMutableBufferPointer { po in
                    n60_measure_convolve(
                        pa.baseAddress, UInt64(pa.count), pb.baseAddress, UInt64(pb.count),
                        po.baseAddress, UInt64(po.count), &produced)
                }
            }
        }
        return status == N60_MEASURE_OK ? Array(out.prefix(Int(produced))) : []
    }
}

/// A reusable core power-spectrum plan for many frames of one size (spectrogram columns, meter frames). `init`
/// allocates everything; `power(of:into:)` allocates nothing. One plan belongs to one worker thread at a time.
final class CoreSpectrumPlan {
    let size: Int
    private let plan: OpaquePointer

    /// Nil unless `size` is a power of two of at least 4 (and at most the measurement transform limit).
    init?(size: Int) {
        guard size >= 4 else { return nil }
        var handle: OpaquePointer?
        guard n60_measure_spectrum_plan_create(UInt64(size), &handle) == N60_MEASURE_OK, let handle else { return nil }
        self.size = size
        plan = handle
    }

    deinit { n60_measure_spectrum_plan_destroy(plan) }

    /// `samples` holds `size` values (already windowed); `power` receives size/2 + 1 values, |X[k]|^2 unnormalised.
    func power(of samples: UnsafePointer<Float>, into power: UnsafeMutablePointer<Double>) {
        _ = n60_measure_spectrum_plan_power(plan, samples, power)
    }
}

/// A reusable core complex DFT plan of one power-of-two size (`n60_measure_dft_plan_*`, measure v10, G90). It replaces
/// `vDSP_DFT_zop`: out of place, unnormalised in both directions (the inverse is not scaled by 1/size). `init` allocates
/// everything; `forward` and `inverse` allocate nothing. Worker threads only; one plan belongs to one thread at a time.
final class CoreDFTPlan {
    let size: Int
    private let plan: OpaquePointer

    /// Nil unless `size` is a power of two of at least 2 (and at most the measurement transform limit).
    init?(size: Int) {
        guard size >= 2 else { return nil }
        var handle: OpaquePointer?
        guard n60_measure_dft_plan_create(UInt64(size), &handle) == N60_MEASURE_OK, let handle else { return nil }
        self.size = size
        plan = handle
    }

    deinit { n60_measure_dft_plan_destroy(plan) }

    /// Every array holds `size` floats. exp(-i) kernel.
    func forward(
        _ inReal: UnsafePointer<Float>, _ inImaginary: UnsafePointer<Float>,
        _ outReal: UnsafeMutablePointer<Float>, _ outImaginary: UnsafeMutablePointer<Float>
    ) {
        _ = n60_measure_dft_plan_execute(plan, 0, inReal, inImaginary, outReal, outImaginary)
    }

    /// exp(+i) kernel, unscaled: the caller multiplies by 1/size.
    func inverse(
        _ inReal: UnsafePointer<Float>, _ inImaginary: UnsafePointer<Float>,
        _ outReal: UnsafeMutablePointer<Float>, _ outImaginary: UnsafeMutablePointer<Float>
    ) {
        _ = n60_measure_dft_plan_execute(plan, 1, inReal, inImaginary, outReal, outImaginary)
    }
}
