import Foundation

// E33 S8 (design note 18): off-callback analysis meters. They run on the analysis worker's queue, allocate only at
// construction and on a sample-rate change, and have no engine or flag dependency. The worker feeds them only while their
// card is visible. E21 S15 part 2 (G92): the meter maths lives in libn60core (`n60/measure.h` v12); these types gather
// samples, call the core and hand its readings to the views.

// MARK: - Core meter handle

/// One libn60core analysis meter (`n60_measure_meter_*`, measure v12, E21 S15 part 2, G92): the maths lives in the core;
/// this class only passes buffers in and readings out. Worker thread only; `init` allocates, the rest does not. A meter
/// whose create failed (out of memory) reads nothing.
final class CoreAnalysisMeter {
    let kind: UInt32
    private let handle: OpaquePointer?
    private var values: [Double]

    init(kind: UInt32, sampleRate: Double) {
        self.kind = kind
        var meter: OpaquePointer?
        handle = n60_measure_meter_create(kind, sampleRate, &meter) == N60_MEASURE_OK ? meter : nil
        values = [Double](repeating: .nan, count: Int(n60_measure_meter_value_count(kind)))
    }

    deinit { n60_measure_meter_destroy(handle) }

    func reset() { n60_measure_meter_reset(handle) }

    func process(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
        let frames = min(left.count, right.count)
        guard frames > 0, let l = left.baseAddress, let r = right.baseAddress else { return }
        _ = n60_measure_meter_process(handle, l, r, UInt64(frames))
    }

    func process(left: [Float], right: [Float]) {
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in process(left: l, right: r) }
        }
    }

    /// The kind's readings; nil entries are "no reading".
    func read() -> [Double?] {
        let count = values.count
        let status = values.withUnsafeMutableBufferPointer { n60_measure_meter_read(handle, $0.baseAddress, UInt32(count)) }
        guard status == N60_MEASURE_OK else { return [Double?](repeating: nil, count: count) }
        return values.map { $0.isNaN ? nil : $0 }
    }
}

// MARK: - PLR, PSR and crest (D1)

struct PeakCrestReadout: Equatable, Sendable {
    /// True peak since the last Reset, dBTP; nil until a block completes.
    var truePeakMaxDBTP: Double?
    /// True peak over the last 3 s.
    var truePeakRecentDBTP: Double?
    /// Crest factor over 300 ms: sample peak minus RMS, the larger of the two channels, dB.
    var crestDB: Double?
}

/// True peak (maximum and last 3 s) and the 300 ms crest factor of a stereo pair, from the core
/// (`N60_MEASURE_METER_PEAK_CREST`: 4x polyphase interpolator, 100 ms blocks).
final class PeakCrestMeter {
    let sampleRate: Double
    private let meter: CoreAnalysisMeter

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        meter = CoreAnalysisMeter(kind: N60_MEASURE_METER_PEAK_CREST, sampleRate: sampleRate)
    }

    func reset() { meter.reset() }
    func process(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) { meter.process(left: left, right: right) }
    func process(left: [Float], right: [Float]) { meter.process(left: left, right: right) }

    func readout() -> PeakCrestReadout {
        let v = meter.read()
        return PeakCrestReadout(truePeakMaxDBTP: v[0], truePeakRecentDBTP: v[1], crestDB: v[2])
    }

    /// PLR = true-peak maximum minus integrated loudness; PSR = true peak (last 3 s) minus short-term loudness.
    static func plr(truePeakMaxDBTP: Double?, integratedLUFS: Double?) -> Double? {
        guard let truePeakMaxDBTP, let integratedLUFS else { return nil }
        return truePeakMaxDBTP - integratedLUFS
    }
}

// MARK: - Balance (D5)

/// K-weighted short-term (3 s) level difference, left minus right, in dB, from the core (`N60_MEASURE_METER_BALANCE`).
final class BalanceMeter {
    static let clampDB = N60_MEASURE_BALANCE_CLAMP_DB

    let sampleRate: Double
    private let meter: CoreAnalysisMeter

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        meter = CoreAnalysisMeter(kind: N60_MEASURE_METER_BALANCE, sampleRate: sampleRate)
    }

    func reset() { meter.reset() }
    func process(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) { meter.process(left: left, right: right) }
    func process(left: [Float], right: [Float]) { meter.process(left: left, right: right) }

    /// nil until one second is measured or while both sides are silent. One silent side clamps to +/-30 dB.
    func balanceDB() -> Double? { meter.read()[0] }
}

// MARK: - Per-band correlation (D6)

/// L/R correlation in three bands split at 200 Hz and 2 kHz over 300 ms, from the core
/// (`N60_MEASURE_METER_BAND_CORRELATION`). Each band reads -1...+1; nil while a band is silent or filling.
final class BandCorrelationMeter {
    static let bandCount = 3

    let sampleRate: Double
    private let meter: CoreAnalysisMeter

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        meter = CoreAnalysisMeter(kind: N60_MEASURE_METER_BAND_CORRELATION, sampleRate: sampleRate)
    }

    func reset() { meter.reset() }
    func process(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) { meter.process(left: left, right: right) }
    func process(left: [Float], right: [Float]) { meter.process(left: left, right: right) }

    func correlations() -> [Double?] { meter.read() }
}

// MARK: - Headroom strip (D7)

/// One point on the headroom strip: where in the chain, and the peak with its hold.
struct HeadroomPoint: Equatable, Sendable {
    let id: String
    let title: String
    var peakDBFS: Double
    var holdDBFS: Double
    /// E33 S17: on a wide session, the channel that holds the peak.
    var worstChannel: String?
    /// Distance below full scale, dB (never negative).
    var headroomDB: Double { max(-holdDBFS, 0) }
}

/// Peak hold at the input, post-EQ and output meter points, from the hub's own readings (no second reader).
/// On a wide session it has two points (programme and output), each naming its worst channel (E33 S17).
/// A post-dynamics point (between post-EQ and output) joins on a stereo session while the after-dynamics analyser tap
/// (graph stage 621) is readable, and leaves when it is not (E33 G5).
struct HeadroomStripModel: Equatable, Sendable {
    static let floorDB = -120.0
    private(set) var points: [HeadroomPoint] = HeadroomStripModel.stereoPoints

    private static var stereoPoints: [HeadroomPoint] {
        [
            HeadroomPoint(id: "input", title: "Input", peakDBFS: floorDB, holdDBFS: floorDB),
            HeadroomPoint(id: "postEQ", title: "Post-EQ", peakDBFS: floorDB, holdDBFS: floorDB),
            HeadroomPoint(id: "output", title: "Output", peakDBFS: floorDB, holdDBFS: floorDB),
        ]
    }

    private static var stereoPointsWithDynamics: [HeadroomPoint] {
        var all = stereoPoints
        all.insert(HeadroomPoint(id: "postDynamics", title: "Post-dynamics", peakDBFS: floorDB, holdDBFS: floorDB), at: 2)
        return all
    }

    /// Linear peak of the newest tap window (both lanes), or nil when the window is empty.
    static func peak(of window: (left: [Float], right: [Float])) -> Float? {
        guard !window.left.isEmpty || !window.right.isEmpty else { return nil }
        let left = window.left.withUnsafeBufferPointer { n60_measure_peak_abs($0.baseAddress, UInt64($0.count)) }
        let right = window.right.withUnsafeBufferPointer { n60_measure_peak_abs($0.baseAddress, UInt64($0.count)) }
        return max(left, right)
    }

    private static var widePoints: [HeadroomPoint] {
        [
            HeadroomPoint(id: "input", title: "Program", peakDBFS: floorDB, holdDBFS: floorDB),
            HeadroomPoint(id: "output", title: "Output", peakDBFS: floorDB, holdDBFS: floorDB),
        ]
    }

    private static func decibels(_ linear: Float) -> Double {
        n60_measure_floored_db(Double(linear), 1e-6, floorDB)
    }

    /// `peaks` are linear maxima since the last call (the hub's read-and-reset values), keyed by point id.
    mutating func update(peaks: [String: Float]) {
        let wantsDynamics = peaks["postDynamics"] != nil
        if points.count != (wantsDynamics ? 4 : 3) {
            // Keep the holds of the points both layouts share.
            let old = points
            points = wantsDynamics ? Self.stereoPointsWithDynamics : Self.stereoPoints
            for i in points.indices {
                if let kept = old.first(where: { $0.id == points[i].id }) { points[i] = kept }
            }
        }
        for i in points.indices {
            guard let linear = peaks[points[i].id] else { continue }
            let db = Self.decibels(linear)
            points[i].peakDBFS = db
            points[i].holdDBFS = max(points[i].holdDBFS, db)
        }
    }

    /// Wide session: the worst channel of the programme and of the physical outputs since the last call.
    mutating func updateWide(program: [ProductionTransportChannelMeter], output: [ProductionTransportChannelMeter]) {
        if points.count != 2 { points = Self.widePoints }
        for (i, channels) in [program, output].enumerated() {
            guard let worst = WideHeadroom.worst(channels) else { continue }
            let db = Self.decibels(worst.peakLinear)
            points[i].peakDBFS = db
            if db >= points[i].holdDBFS { points[i].worstChannel = worst.label }
            points[i].holdDBFS = max(points[i].holdDBFS, db)
        }
    }

    mutating func reset() {
        for i in points.indices { points[i].holdDBFS = Self.floorDB; points[i].peakDBFS = Self.floorDB; points[i].worstChannel = nil }
    }
}

// MARK: - Dropout counter

/// Dropout events, frames and last time from the transport's cumulative underrun and overrun frame counts.
/// An event is one observation in which either count rose. Reset clears the totals and rebaselines.
struct DropoutCounter: Equatable, Sendable {
    private(set) var events = 0
    private(set) var frames: UInt64 = 0
    private(set) var lastEvent: Date?
    private var lastUnderrun: UInt64?
    private var lastOverrun: UInt64?

    /// Whether the card and the Dashboard would show the same thing; the last counter readings are not shown.
    func showsSame(as other: DropoutCounter) -> Bool {
        events == other.events && frames == other.frames && lastEvent == other.lastEvent
    }

    mutating func observe(underrunFrames: UInt64, overrunFrames: UInt64, now: Date) {
        defer { lastUnderrun = underrunFrames; lastOverrun = overrunFrames }
        guard let lastUnderrun, let lastOverrun else { return }
        // A lower count means a new transport session: rebaseline without an event.
        guard underrunFrames >= lastUnderrun, overrunFrames >= lastOverrun else { return }
        let delta = (underrunFrames - lastUnderrun) + (overrunFrames - lastOverrun)
        guard delta > 0 else { return }
        events += 1
        frames += delta
        lastEvent = now
    }

    mutating func reset() {
        events = 0
        frames = 0
        lastEvent = nil
        lastUnderrun = nil
        lastOverrun = nil
    }
}

// MARK: - Third-octave RTA (D8)

/// The 31 IEC 61260 third-octave bands the RTA reads (20 Hz to 20 kHz): display labels here, centres from the core.
enum RTABandMap {
    /// Index `n` -> centre `1000 * 10^(n/10)`, n = -17...13 (20 Hz...19.95 kHz).
    static let bandIndices = Array(-17...13)
    static let bandCount = Int(N60_MEASURE_THIRD_OCTAVE_BANDS)
    static func centre(_ n: Int) -> Double { n60_measure_third_octave_centre(UInt32(clamping: n + 17)) }
    static let nominal: [Double] = [
        20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800,
        1_000, 1_250, 1_600, 2_000, 2_500, 3_150, 4_000, 5_000, 6_300, 8_000, 10_000, 12_500, 16_000, 20_000,
    ]
}

/// 31 third-octave bars, 20 Hz to 20 kHz, from the core (`N60_MEASURE_METER_THIRD_OCTAVE`): bands from 1 kHz up from an
/// FFT of the full-rate signal, the 17 below from a 32,768-point FFT of the signal decimated to at most 50 kHz.
final class ThirdOctaveRTA {
    static let lowSize = Int(N60_MEASURE_THIRD_OCTAVE_LOW_SIZE)
    static let lowBandCount = Int(N60_MEASURE_THIRD_OCTAVE_LOW_BANDS)
    static let floorDB = Float(N60_MEASURE_THIRD_OCTAVE_FLOOR_DB)

    let sampleRate: Double
    let decimation: Int
    let highSize: Int
    private let meter: CoreAnalysisMeter

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        decimation = Int(n60_measure_third_octave_decimation(sampleRate))
        highSize = Int(n60_measure_third_octave_high_size(sampleRate))
        meter = CoreAnalysisMeter(kind: N60_MEASURE_METER_THIRD_OCTAVE, sampleRate: sampleRate)
    }

    func reset() { meter.reset() }
    func ingest(left: [Float], right: [Float]) { meter.process(left: left, right: right) }
    func ingest(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) { meter.process(left: left, right: right) }

    /// Band levels in dBFS (a full-scale sine reads 0 dB in its band), 31 values, or nil until both windows fill.
    /// Left and right are combined by averaging power.
    func bandLevelsDB() -> [Float]? {
        let levels = meter.read()
        guard levels.allSatisfy({ $0 != nil }) else { return nil }
        return levels.map { Float($0 ?? N60_MEASURE_THIRD_OCTAVE_FLOOR_DB) }
    }
}

// MARK: - Worker feed

struct AnalysisMeterReadout: Equatable, Sendable {
    /// True peak maximum since Reset, dBTP, minus integrated loudness (output).
    var plr: Double?
    /// True peak over the last 3 s minus short-term loudness.
    var psr: Double?
    var crestDB: Double?
    var truePeakMaxDBTP: Double?
    var truePeakRecentDBTP: Double?
    /// K-weighted short-term left minus right, dB.
    var balanceDB: Double?
    /// Low (below 200 Hz), mid (200 Hz to 2 kHz), high (above 2 kHz).
    var correlation: [Double?] = [nil, nil, nil]
}

/// Owns the D1, D5, D6 and D8 meters for one transport session and feeds them from the analysis capture's
/// output channels. Each part runs only while its card is visible (`setActive`); a hidden part keeps no
/// state and does no work. Separate from the worker so it is testable without a bridge.
final class ProductionAnalysisMeterFeed {
    private var peakCrest: PeakCrestMeter?
    private var balance: BalanceMeter?
    private var correlation: BandCorrelationMeter?
    private var rta: ThirdOctaveRTA?
    private var metersActive = false
    private var rtaActive = false
    private var rate = 0.0
    private var left: [Float] = []
    private var right: [Float] = []
    private var viewLeft: [Float] = []
    private var viewRight: [Float] = []

    var isMeterActive: Bool { metersActive }
    var isRTAActive: Bool { rtaActive }

    func setActive(meters: Bool, rta wantsRTA: Bool, sampleRate: Double) {
        guard sampleRate > 0 else { return }
        if rate != sampleRate {
            peakCrest = nil; balance = nil; correlation = nil; rta = nil
            rate = sampleRate
        }
        if meters {
            if peakCrest == nil {
                peakCrest = PeakCrestMeter(sampleRate: sampleRate)
                balance = BalanceMeter(sampleRate: sampleRate)
                correlation = BandCorrelationMeter(sampleRate: sampleRate)
            }
        } else {
            peakCrest = nil; balance = nil; correlation = nil
        }
        if wantsRTA {
            if rta == nil { rta = ThirdOctaveRTA(sampleRate: sampleRate) }
        } else {
            rta = nil
        }
        metersActive = meters
        rtaActive = wantsRTA
    }

    func reset() {
        peakCrest?.reset(); balance?.reset(); correlation?.reset()
    }

    func ingest(_ frames: UnsafeBufferPointer<N60AnalysisFrame>) {
        ingest(frames, rtaView: nil)
    }

    /// E33 S17: the meters read the output pair as it is; the RTA reads `rtaView` (the chosen Left, Right, Mid or Side
    /// view, the same samples on both sides) when given.
    func ingest(_ frames: UnsafeBufferPointer<N60AnalysisFrame>, rtaView: AnalysisView?) {
        guard (metersActive || rtaActive), !frames.isEmpty else { return }
        let count = frames.count
        if left.count < count {
            left = [Float](repeating: 0, count: count)
            right = [Float](repeating: 0, count: count)
        }
        for i in 0..<count {
            left[i] = frames[i].outputLeft
            right[i] = frames[i].outputRight
        }
        let viewed = rtaActive && rtaView != nil && rtaView != .standard
        if viewed, let rtaView {
            StereoViewTransform.apply(rtaView, left: left, right: right, frames: count, outLeft: &viewLeft, outRight: &viewRight)
        }
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                let lv = UnsafeBufferPointer(rebasing: l[0..<count])
                let rv = UnsafeBufferPointer(rebasing: r[0..<count])
                if metersActive {
                    peakCrest?.process(left: lv, right: rv)
                    balance?.process(left: lv, right: rv)
                    correlation?.process(left: lv, right: rv)
                }
                if rtaActive, !viewed { rta?.ingest(left: lv, right: rv) }
            }
        }
        if viewed {
            viewLeft.withUnsafeBufferPointer { l in
                viewRight.withUnsafeBufferPointer { r in
                    rta?.ingest(left: UnsafeBufferPointer(rebasing: l[0..<count]),
                                right: UnsafeBufferPointer(rebasing: r[0..<count]))
                }
            }
        }
    }

    func meterReadout(loudness: LoudnessReadout?) -> AnalysisMeterReadout? {
        guard metersActive, let peakCrest, let balance, let correlation else { return nil }
        let peaks = peakCrest.readout()
        var out = AnalysisMeterReadout()
        out.truePeakMaxDBTP = peaks.truePeakMaxDBTP
        out.truePeakRecentDBTP = peaks.truePeakRecentDBTP
        out.crestDB = peaks.crestDB
        out.plr = PeakCrestMeter.plr(truePeakMaxDBTP: peaks.truePeakMaxDBTP, integratedLUFS: loudness?.integrated)
        if let recent = peaks.truePeakRecentDBTP, let shortTerm = loudness?.shortTerm {
            out.psr = recent - shortTerm
        }
        out.balanceDB = balance.balanceDB()
        out.correlation = correlation.correlations()
        return out
    }

    /// E33 S17: the view changed, so the band windows start again.
    func resetRTA() { rta?.reset() }

    func rtaLevels() -> [Float] {
        guard rtaActive, let levels = rta?.bandLevelsDB() else { return [] }
        return levels
    }
}
