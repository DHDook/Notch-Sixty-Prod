import Foundation

// E33 S9 (design note 18, D2 and D3): the spectrogram and the bit-activity meter. The maths (window, transform, row
// bands, dB scale, colour map, fixed-point words and the lattice fit) is libn60core's `n60_measure_live_spectrogram_*`
// and `n60_measure_bit_activity_*` (measure ABI v15, E21 S15 part 3d, G94); these types gather samples, call the core
// and hand the results to the views. They run on the analysis worker's queue, allocate only at construction and on a
// sample-rate or window change, never per frame, and the worker feeds them only while their card is visible.

// MARK: - D2 spectrogram

enum SpectrogramWindow: String, CaseIterable, Sendable {
    case tenSeconds, sixtySeconds

    var seconds: Double { self == .tenSeconds ? 10 : 60 }
    var title: String { self == .tenSeconds ? "10 s" : "60 s" }
}

/// An immutable copy of the image ring for drawing. Column-major, `rows` bytes per column; row 0 is the lowest
/// frequency. Column `totalColumns % columns` is the oldest once the ring is full.
struct SpectrogramSnapshot: Equatable, Sendable {
    var image: [UInt8]
    var rows: Int
    var columns: Int
    /// Columns written since the feed started; the newest column index is `totalColumns - 1`.
    var totalColumns: Int
    var window: SpectrogramWindow
    var minHz: Double
    var maxHz: Double
    /// FFT bin spacing, Hz.
    var binHz: Double

    /// RGBA pixels, `columns` wide and `rows` high, oldest column on the left and the lowest frequency at the bottom.
    func rgbaPixels() -> [UInt8] {
        guard rows > 0, columns > 0, image.count == rows * columns else { return [] }
        var out = [UInt8](repeating: 0, count: rows * columns * 4)
        image.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                _ = n60_measure_live_spectrogram_rgba(
                    src.baseAddress, UInt32(rows), UInt32(columns), UInt64(max(totalColumns, 0)), dst.baseAddress)
            }
        }
        return out
    }

    /// The row whose band contains `hz`, or nil outside the displayed range.
    func row(forHz hz: Double) -> Int? {
        let row = n60_measure_live_spectrogram_row_for_hz(minHz, maxHz, UInt32(clamping: rows), hz)
        return row < 0 ? nil : Int(row)
    }
}

/// Viridis-style perceptually uniform map, 256 entries of RGB (the core's `n60_measure_live_spectrogram_colour_map`).
enum SpectrogramColourMap {
    static let table: [UInt8] = {
        var out = [UInt8](repeating: 0, count: 256 * 3)
        out.withUnsafeMutableBufferPointer { n60_measure_live_spectrogram_colour_map($0.baseAddress) }
        return out
    }()
}

/// Worker FFT frames into a ring image, log frequency 20 Hz to 20 kHz (or to 0.45 of the rate when lower). Levels
/// are mono (mean of the two channels), Hann-windowed, one-sided: a full-scale sine reads 0 dBFS, stored as
/// `(dBFS + 100) / 100` in 0...255. A thin owner of the core's live spectrogram.
final class SpectrogramRing {
    static let rows = Int(N60_MEASURE_LIVE_SPECTROGRAM_ROWS)
    static let columns = Int(N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS)
    static let floorDB = Float(N60_MEASURE_LIVE_SPECTROGRAM_FLOOR_DB)

    let sampleRate: Double
    let window: SpectrogramWindow
    let fftSize: Int
    /// Samples between columns.
    let hop: Int
    let minHz: Double
    let maxHz: Double
    let binHz: Double

    private let core: OpaquePointer

    /// Sample count at which column `index` (counting from 0) is complete.
    static func columnEndSample(index: Int, fftSize: Int, hop: Int) -> Int {
        Int(n60_measure_live_spectrogram_column_end_sample(UInt64(index), UInt64(fftSize), UInt64(hop)))
    }

    init(sampleRate: Double, window: SpectrogramWindow) {
        self.sampleRate = sampleRate
        self.window = window
        var handle: OpaquePointer?
        // The rate comes from a running transport (finite, positive, at most 384 kHz); the core only fails on an
        // invalid rate or an exhausted heap.
        guard n60_measure_live_spectrogram_create(sampleRate, window.seconds, &handle) == N60_MEASURE_OK, let handle else {
            fatalError("n60_measure_live_spectrogram_create failed at \(sampleRate) Hz")
        }
        core = handle
        var info = n60_measure_live_spectrogram_info()
        info.struct_size = UInt32(MemoryLayout<n60_measure_live_spectrogram_info>.size)
        _ = n60_measure_live_spectrogram_get_info(handle, &info)
        fftSize = Int(info.fft_size)
        hop = Int(info.hop)
        minHz = info.min_hz
        maxHz = info.max_hz
        binHz = info.bin_hz
    }

    deinit { n60_measure_live_spectrogram_destroy(core) }

    var totalColumns: Int { Int(n60_measure_live_spectrogram_total_columns(core)) }

    /// Address of the image storage; the tests compare it across ingests to show the ring never reallocates.
    var imageStorageAddress: UnsafeRawPointer? {
        n60_measure_live_spectrogram_image(core).map { UnsafeRawPointer($0) }
    }

    func reset() { n60_measure_live_spectrogram_reset(core) }

    func ingest(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
        let frames = min(left.count, right.count)
        guard frames > 0 else { return }
        _ = n60_measure_live_spectrogram_push_stereo(core, left.baseAddress, 1, right.baseAddress, 1, UInt64(frames))
    }

    func ingest(_ frames: UnsafeBufferPointer<N60AnalysisFrame>) {
        guard let base = frames.baseAddress, !frames.isEmpty else { return }
        let stride = UInt64(MemoryLayout<N60AnalysisFrame>.stride / MemoryLayout<Float>.stride)
        UnsafeRawPointer(base).withMemoryRebound(to: Float.self, capacity: frames.count * Int(stride)) { floats in
            _ = n60_measure_live_spectrogram_push_stereo(
                core, floats + Self.outputLeftOffset, stride, floats + Self.outputRightOffset, stride, UInt64(frames.count))
        }
    }

    private static let outputLeftOffset = MemoryLayout<N60AnalysisFrame>.offset(of: \.outputLeft)! / MemoryLayout<Float>.stride
    private static let outputRightOffset = MemoryLayout<N60AnalysisFrame>.offset(of: \.outputRight)! / MemoryLayout<Float>.stride

    func snapshot() -> SpectrogramSnapshot {
        let count = Self.rows * Self.columns
        let image = n60_measure_live_spectrogram_image(core).map { Array(UnsafeBufferPointer(start: $0, count: count)) }
        return SpectrogramSnapshot(
            image: image ?? [UInt8](repeating: 0, count: count), rows: Self.rows, columns: Self.columns,
            totalColumns: totalColumns, window: window, minHz: minHz, maxHz: maxHz, binHz: binHz
        )
    }

    /// Centre frequency of a row, Hz.
    func rowCentreHz(_ row: Int) -> Double {
        n60_measure_live_spectrogram_row_centre_hz(minHz, maxHz, UInt32(Self.rows), UInt32(clamping: row))
    }
}

// MARK: - D3 bit activity

struct BitActivityChannel: Equatable, Sendable {
    /// Bit i (0 = least significant) is set when that bit of the 24-bit two's-complement sample has been both 0
    /// and 1 since the reset.
    var toggledMask: UInt32 = 0
    /// Lowest set bit seen, from which the effective depth follows; nil until a non-zero sample.
    var depthBits: Int?
    /// True when every bit toggles but the sample values sit on a coarser lattice (a gain-scaled shorter word).
    var scaledStepLSB: Double?
    var samples: Int = 0
    var verdict: Verdict = .silent

    static let bits = 24

    var toggledCount: Int { toggledMask.nonzeroBitCount }

    enum Verdict: Equatable, Sendable {
        case silent
        case exact(bits: Int)
        case scaled(approximateBits: Int)
    }

    var text: String {
        switch verdict {
        case .silent: return "No signal"
        case .exact(let bits): return "\(bits)-bit content"
        case .scaled(let bits): return "Scaled, not bit-exact (about \(bits)-bit)"
        }
    }
}

/// Which of 24 fixed-point bits toggle per channel, and the effective word depth (the core's
/// `n60_measure_bit_activity_*`). Samples are the program input, converted as `round(x * 2^23)` clamped to the
/// 24-bit range.
final class BitActivityMeter {
    static let latticeWindow = Int(N60_MEASURE_BIT_ACTIVITY_WINDOW)

    let channelCount: Int
    private let core: OpaquePointer

    /// E33 S17: `channelCount` is 2 for a stereo bridge and the programme channel count on a wide session.
    init(channelCount: Int = 2) {
        let n = min(max(channelCount, 1), Int(N60_MEASURE_BIT_ACTIVITY_MAX_CHANNELS))
        self.channelCount = n
        var handle: OpaquePointer?
        guard n60_measure_bit_activity_create(UInt32(n), &handle) == N60_MEASURE_OK, let handle else {
            fatalError("n60_measure_bit_activity_create failed for \(n) channels")
        }
        core = handle
    }

    deinit { n60_measure_bit_activity_destroy(core) }

    func reset() { n60_measure_bit_activity_reset(core) }

    static func fixedPoint(_ x: Float) -> Int32 { n60_measure_bit_fixed_point(x) }

    func process(channel c: Int, samples: UnsafeBufferPointer<Float>) {
        guard c >= 0, c < channelCount, let base = samples.baseAddress, !samples.isEmpty else { return }
        _ = n60_measure_bit_activity_push(core, UInt32(c), base, 1, UInt64(samples.count))
    }

    func process(left: [Float], right: [Float]) {
        guard channelCount >= 2 else { return }
        left.withUnsafeBufferPointer { process(channel: 0, samples: $0) }
        right.withUnsafeBufferPointer { process(channel: 1, samples: $0) }
    }

    func process(_ frames: UnsafeBufferPointer<N60AnalysisFrame>) {
        guard channelCount >= 2, let base = frames.baseAddress, !frames.isEmpty else { return }
        let stride = UInt64(MemoryLayout<N60AnalysisFrame>.stride / MemoryLayout<Float>.stride)
        let left = MemoryLayout<N60AnalysisFrame>.offset(of: \.inputLeft)! / MemoryLayout<Float>.stride
        let right = MemoryLayout<N60AnalysisFrame>.offset(of: \.inputRight)! / MemoryLayout<Float>.stride
        UnsafeRawPointer(base).withMemoryRebound(to: Float.self, capacity: frames.count * Int(stride)) { floats in
            _ = n60_measure_bit_activity_push(core, 0, floats + left, stride, UInt64(frames.count))
            _ = n60_measure_bit_activity_push(core, 1, floats + right, stride, UInt64(frames.count))
        }
    }

    func readout() -> [BitActivityChannel] {
        (0..<channelCount).map { c in
            var r = n60_measure_bit_activity_channel()
            r.struct_size = UInt32(MemoryLayout<n60_measure_bit_activity_channel>.size)
            var channel = BitActivityChannel()
            guard n60_measure_bit_activity_readout(core, UInt32(c), &r) == N60_MEASURE_OK else { return channel }
            channel.samples = Int(r.samples)
            channel.toggledMask = r.toggled_mask
            channel.depthBits = r.depth_bits > 0 ? Int(r.depth_bits) : nil
            channel.scaledStepLSB = r.has_scaled_step != 0 ? r.scaled_step_lsb : nil
            switch r.verdict {
            case N60_MEASURE_BIT_VERDICT_EXACT: channel.verdict = .exact(bits: Int(r.verdict_bits))
            case N60_MEASURE_BIT_VERDICT_SCALED: channel.verdict = .scaled(approximateBits: Int(r.verdict_bits))
            default: channel.verdict = .silent
            }
            return channel
        }
    }
}

// MARK: - Worker feed

/// Owns the D2 ring and the D3 meter for one transport session; each runs only while its card is visible.
final class ProductionSpectrogramFeed {
    private var ring: SpectrogramRing?
    private var bits: BitActivityMeter?
    private var rate = 0.0
    private var window = SpectrogramWindow.tenSeconds
    private var cached: SpectrogramSnapshot?
    private var cachedColumns = -1
    private var viewScratchL: [Float] = []
    private var viewScratchR: [Float] = []

    var isSpectrogramActive: Bool { ring != nil }
    var isBitActivityActive: Bool { bits != nil }

    func setActive(spectrogram: Bool, window newWindow: SpectrogramWindow, bitActivity: Bool, sampleRate: Double) {
        // The core ring accepts finite rates up to 768 kHz; anything else leaves the cards idle.
        guard sampleRate > 0, sampleRate.isFinite, sampleRate <= 768_000 else { return }
        if rate != sampleRate {
            ring = nil; bits = nil; cached = nil
            rate = sampleRate
        }
        if spectrogram {
            if ring == nil || window != newWindow {
                ring = SpectrogramRing(sampleRate: sampleRate, window: newWindow)
                cached = nil; cachedColumns = -1
            }
        } else {
            ring = nil; cached = nil; cachedColumns = -1
        }
        window = newWindow
        if bitActivity {
            if bits == nil { bits = BitActivityMeter() }
        } else {
            bits = nil
        }
    }

    func resetBitActivity() { bits?.reset() }

    /// E33 S17: the view changed, so the image starts again.
    func resetSpectrogram() { ring?.reset(); cached = nil; cachedColumns = -1 }

    /// E33 S17: wide sessions. `bitChannels` is the programme channel count; `ringLeft`/`ringRight` are the selected
    /// view for the spectrogram image (the same samples on both sides for a one-channel view).
    func setActiveWide(
        spectrogram: Bool, window newWindow: SpectrogramWindow, bitActivity: Bool, bitChannels: Int, sampleRate: Double
    ) {
        setActive(spectrogram: spectrogram, window: newWindow, bitActivity: false, sampleRate: sampleRate)
        if bitActivity {
            if bits == nil || bits?.channelCount != bitChannels { bits = BitActivityMeter(channelCount: bitChannels) }
        } else {
            bits = nil
        }
    }

    func ingestWide(viewLeft: UnsafeBufferPointer<Float>, viewRight: UnsafeBufferPointer<Float>) {
        ring?.ingest(left: viewLeft, right: viewRight)
    }

    func ingestBits(channel: Int, samples: UnsafeBufferPointer<Float>) {
        guard bits != nil, channel < (bits?.channelCount ?? 0) else { return }
        bits?.process(channel: channel, samples: samples)
    }

    func ingest(_ frames: UnsafeBufferPointer<N60AnalysisFrame>) {
        ingest(frames, view: .standard)
    }

    /// E33 S17: the image follows the chosen Left, Right, Mid or Side view; bit activity always reads the program input.
    func ingest(_ frames: UnsafeBufferPointer<N60AnalysisFrame>, view: AnalysisView) {
        guard !frames.isEmpty else { return }
        if let ring {
            if view == .standard {
                ring.ingest(frames)
            } else {
                if viewScratchL.count < frames.count {
                    viewScratchL = [Float](repeating: 0, count: frames.count)
                    viewScratchR = viewScratchL
                }
                // Gather the output pair out of the four-float frames (a plain copy in the core).
                let stride = UInt32(MemoryLayout<N60AnalysisFrame>.stride / MemoryLayout<Float>.stride)
                let left = UInt32(MemoryLayout<N60AnalysisFrame>.offset(of: \.outputLeft)! / MemoryLayout<Float>.stride)
                let right = UInt32(MemoryLayout<N60AnalysisFrame>.offset(of: \.outputRight)! / MemoryLayout<Float>.stride)
                UnsafeRawPointer(frames.baseAddress!).withMemoryRebound(to: Float.self, capacity: frames.count * Int(stride)) { f in
                    n60_measure_deinterleave(f, stride, left, UInt64(frames.count), &viewScratchL)
                    n60_measure_deinterleave(f, stride, right, UInt64(frames.count), &viewScratchR)
                }
                StereoViewTransform.applyInPlace(view, left: &viewScratchL, right: &viewScratchR, frames: frames.count)
                viewScratchL.withUnsafeBufferPointer { l in
                    viewScratchR.withUnsafeBufferPointer { r in
                        ring.ingest(left: UnsafeBufferPointer(rebasing: l[0..<frames.count]),
                                    right: UnsafeBufferPointer(rebasing: r[0..<frames.count]))
                    }
                }
            }
        }
        bits?.process(frames)
    }

    func spectrogramSnapshot() -> SpectrogramSnapshot? {
        guard let ring else { return nil }
        if ring.totalColumns != cachedColumns || cached == nil {
            cached = ring.snapshot()
            cachedColumns = ring.totalColumns
        }
        return cached
    }

    func bitActivity() -> [BitActivityChannel] { bits?.readout() ?? [] }
}
