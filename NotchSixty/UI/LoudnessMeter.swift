import Foundation

// E28 S2: ITU-R BS.1770-4 / EBU R128 loudness.
//
// Public sources: ITU-R BS.1770-4 (K-weighting, channel weights, gating),
// EBU Tech 3341 (momentary / short-term / integrated, -70 LUFS and -10 LU
// gates) and EBU Tech 3342 (loudness range, -70 LUFS and -20 LU gates, 10th to
// 95th percentile). Everything here runs on the analysis worker, never on the
// audio callback: it allocates freely and takes no part in the render path.
// E21 S15 part 3b (G96): the maths runs in the core (n60/measure.h, measure ABI v14).

// MARK: - Channel positions

/// Semantic position of one metered channel, enough to choose the BS.1770-4
/// Table 3 weight. Azimuth is the absolute angle from the centre line (the
/// sign does not matter); elevation is in degrees above the ear plane.
struct LoudnessChannelPosition: Equatable, Sendable {
    var azimuthDegrees: Double
    var elevationDegrees: Double
    var isLFE: Bool

    /// BS.1770-4 Table 3: 1.0 for L, R, C and any channel within 60 degrees of
    /// the centre line or elevated 30 degrees or more; 1.41 (+1.5 dB) for
    /// channels beside and behind the listener below 30 degrees elevation; LFE
    /// is excluded.
    var weight: Double {
        n60_measure_loudness_channel_weight(azimuthDegrees, elevationDegrees, isLFE ? 1 : 0)
    }

    static let surroundWeight = N60_MEASURE_LOUDNESS_SURROUND_WEIGHT

    static let left = LoudnessChannelPosition(azimuthDegrees: 30, elevationDegrees: 0, isLFE: false)
    static let right = LoudnessChannelPosition(azimuthDegrees: 30, elevationDegrees: 0, isLFE: false)
    static let centre = LoudnessChannelPosition(azimuthDegrees: 0, elevationDegrees: 0, isLFE: false)
    static let lfe = LoudnessChannelPosition(azimuthDegrees: 0, elevationDegrees: 0, isLFE: true)
    static let leftSurround = LoudnessChannelPosition(azimuthDegrees: 110, elevationDegrees: 0, isLFE: false)
    static let rightSurround = LoudnessChannelPosition(azimuthDegrees: 110, elevationDegrees: 0, isLFE: false)
    static let leftRearSurround = LoudnessChannelPosition(azimuthDegrees: 135, elevationDegrees: 0, isLFE: false)
    static let rightRearSurround = LoudnessChannelPosition(azimuthDegrees: 135, elevationDegrees: 0, isLFE: false)
    static let leftHeight = LoudnessChannelPosition(azimuthDegrees: 30, elevationDegrees: 45, isLFE: false)
    static let rightHeight = LoudnessChannelPosition(azimuthDegrees: 30, elevationDegrees: 45, isLFE: false)
    static let leftRearHeight = LoudnessChannelPosition(azimuthDegrees: 135, elevationDegrees: 45, isLFE: false)
    static let rightRearHeight = LoudnessChannelPosition(azimuthDegrees: 135, elevationDegrees: 45, isLFE: false)

    static let stereo: [LoudnessChannelPosition] = [.left, .right]

    /// E9 S10: a driven subwoofer feed in the wide Output reading. It is what the room hears, so it counts at weight 1.0
    /// (a centre-like position, not the excluded LFE role); only Output carries these channels.
    static let subwooferFeed = LoudnessChannelPosition(azimuthDegrees: 0, elevationDegrees: 0, isLFE: false)

    /// The sub-feed positions that follow `programChannels` roles in an Output plane of `outputChannels` channels.
    static func subwooferFeeds(outputChannels: Int, programChannels: Int) -> [LoudnessChannelPosition] {
        [LoudnessChannelPosition](repeating: .subwooferFeed, count: max(0, outputChannels - programChannels))
    }
}

// MARK: - K-weighting

/// One K-weighting stage's coefficients (a0 = 1), as the core designs them. E21 S15 part 3b (G96): the filtering and
/// the magnitude maths live in the core; this only carries the numbers for display and tests.
struct LoudnessBiquad: Equatable, Sendable {
    var b0: Double, b1: Double, b2: Double
    var a1: Double, a2: Double

    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    init(_ c: [Double]) { self.init(b0: c[0], b1: c[1], b2: c[2], a1: c[3], a2: c[4]) }

    var coefficients: [Double] { [b0, b1, b2, a1, a2] }

    /// Magnitude of the transfer function at `frequency` (the core's section magnitude).
    func magnitude(at frequency: Double, sampleRate: Double) -> Double {
        n60_eq_section_magnitude(coefficients, sampleRate, frequency)
    }
}

/// The two-stage K-weighting filter (high shelf, then RLB high-pass) the core's loudness meter runs at a rate
/// (`n60_measure_kweighting_design`: bilinear transform of the analogue prototypes, which reproduce the BS.1770-4
/// coefficients published for 48 kHz to better than 1e-9).
struct KWeightingFilter: Equatable, Sendable {
    let shelf: LoudnessBiquad
    let highPass: LoudnessBiquad

    init(sampleRate: Double) {
        var s = [Double](repeating: 0, count: 5)
        var h = [Double](repeating: 0, count: 5)
        if n60_measure_kweighting_design(sampleRate, &s, &h) != N60_MEASURE_OK {
            s = [1, 0, 0, 0, 0]
            h = [1, 0, 0, 0, 0]
        }
        shelf = LoudnessBiquad(s)
        highPass = LoudnessBiquad(h)
    }

    func magnitude(at frequency: Double, sampleRate: Double) -> Double {
        shelf.magnitude(at: frequency, sampleRate: sampleRate)
            * highPass.magnitude(at: frequency, sampleRate: sampleRate)
    }
}

// MARK: - Readout

struct LoudnessReadout: Equatable, Sendable {
    /// LUFS; nil until the window has filled (0.4 s, 3 s) or while it is silent.
    var momentary: Double?
    var shortTerm: Double?
    /// Gated integrated loudness; nil until a block passes the absolute gate.
    var integrated: Double?
    /// Loudness range in LU (EBU Tech 3342); nil until a window passes the gates.
    var range: Double?
    var momentaryMax: Double?
    var shortTermMax: Double?
    /// Capture frames were lost while integrating, so the value may be low.
    var isGapped: Bool
    /// Seconds of audio included in the integrated measurement.
    var measuredSeconds: Double

    static let empty = LoudnessReadout(
        momentary: nil, shortTerm: nil, integrated: nil, range: nil,
        momentaryMax: nil, shortTermMax: nil, isGapped: false, measuredSeconds: 0
    )
}

// MARK: - Meter

/// Multichannel BS.1770-4 loudness meter. E21 S15 part 3b (G96): the K-weighting, the 100 ms sub-blocks (a 400 ms
/// gating block is the mean of the last four, a 3 s short-term window of the last thirty), the 0.01 dB gating
/// histograms (E32 S3) and the exact gates run in the core (`n60_measure_loudness_*`); this wraps one core meter.
/// A copy shares the core meter, so keep one owner (each feed holds its own).
struct LoudnessMeter {
    static let offsetLU = N60_MEASURE_LOUDNESS_OFFSET_LU
    static let absoluteGateLUFS = N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS
    static let integratedRelativeGateLU = N60_MEASURE_LOUDNESS_INTEGRATED_GATE_LU
    static let rangeRelativeGateLU = N60_MEASURE_LOUDNESS_RANGE_GATE_LU
    static let momentarySubBlocks = 4
    static let shortTermSubBlocks = 30
    /// The integrated and range histories keep the most recent 24 hours.
    static let maxHistory = Int(N60_MEASURE_LOUDNESS_MAX_HISTORY)

    /// Owns the core meter; destroys it with the last copy.
    private final class Handle {
        let meter: OpaquePointer?
        init(sampleRate: Double, weights: [Double]) {
            var made: OpaquePointer?
            if n60_measure_loudness_create(sampleRate, weights, UInt32(weights.count), &made) != N60_MEASURE_OK { made = nil }
            meter = made
        }
        deinit { n60_measure_loudness_destroy(meter) }
    }

    let sampleRate: Double
    let channels: [LoudnessChannelPosition]
    let subBlockFrames: Int
    private let handle: Handle

    init(sampleRate: Double, channels: [LoudnessChannelPosition] = LoudnessChannelPosition.stereo) {
        self.sampleRate = sampleRate
        self.channels = channels
        handle = Handle(sampleRate: sampleRate, weights: channels.map(\.weight))
        subBlockFrames = max(Int(n60_measure_loudness_sub_block_frames(handle.meter)), 1)
    }

    /// Entries kept per history; tests lower it to reach a trim quickly.
    var historyLimit: Int {
        get { Int(n60_measure_loudness_history_limit(handle.meter)) }
        set { n60_measure_loudness_set_history_limit(handle.meter, UInt32(clamping: newValue)) }
    }

    static func loudness(power: Double) -> Double { n60_measure_loudness_from_power(power) }

    static func power(loudness: Double) -> Double { n60_measure_loudness_to_power(loudness) }

    /// Feeds equal-length planar channel buffers, one per configured channel (the shortest sets the length).
    mutating func process(_ buffers: [UnsafeBufferPointer<Float>]) {
        guard buffers.count == channels.count else { return }
        let frames = buffers.map(\.count).min() ?? 0
        guard frames > 0 else { return }
        let planes: [UnsafePointer<Float>?] = buffers.map(\.baseAddress)
        _ = n60_measure_loudness_process_planar(handle.meter, planes, UInt32(planes.count), UInt64(frames))
    }

    mutating func process(planar: [[Float]]) {
        guard planar.count == channels.count else { return }
        let frames = planar.map(\.count).min() ?? 0
        guard frames > 0 else { return }
        // The pointers stay valid because `planar` outlives the nested calls.
        withExtendedLifetime(planar) {
            var views: [UnsafeBufferPointer<Float>] = []
            views.reserveCapacity(planar.count)
            func gather(_ i: Int) {
                if i == planar.count {
                    process(views)
                    return
                }
                planar[i].withUnsafeBufferPointer { buffer in
                    views.append(UnsafeBufferPointer(rebasing: buffer[0..<frames]))
                    gather(i + 1)
                }
            }
            gather(0)
        }
    }

    /// Interleaved frames read in place: channel c of frame n at `frames[n * stride + c]`, `stride` at least the
    /// channel count (a wider stride skips the trailing values).
    mutating func process(interleaved frames: UnsafePointer<Float>, stride: Int, frameCount: Int) {
        guard frameCount > 0, stride >= channels.count else { return }
        _ = n60_measure_loudness_process_interleaved(handle.meter, frames, UInt32(stride), UInt64(frameCount))
    }

    /// Adds one block and one short-term window without audio (tests reach the 24 h trim this way).
    mutating func appendSyntheticForTesting(blockPower: Double, shortTermPower: Double) {
        _ = n60_measure_loudness_append_synthetic(handle.meter, blockPower, shortTermPower)
    }

    /// The input stopped being contiguous (the window was hidden, or capture
    /// frames were dropped). Momentary and short-term windows restart; the
    /// integrated history is kept, and marked gapped when frames were lost.
    mutating func markDiscontinuity(gapped lost: Bool) {
        n60_measure_loudness_mark_discontinuity(handle.meter, lost ? 1 : 0)
    }

    /// Clears every measurement, including integrated loudness, range, maxima
    /// and the gapped flag.
    mutating func reset() {
        n60_measure_loudness_reset(handle.meter)
    }

    /// Readout for the display. The integrated and range values are recomputed
    /// at most once per second of new blocks; use `exactReadout()` in tests.
    mutating func readout() -> LoudnessReadout { read(exact: false) }

    mutating func exactReadout() -> LoudnessReadout { read(exact: true) }

    private func read(exact: Bool) -> LoudnessReadout {
        var r = n60_measure_loudness_readout()
        r.structSize = UInt32(MemoryLayout<n60_measure_loudness_readout>.size)
        guard n60_measure_loudness_read(handle.meter, exact ? 1 : 0, &r) == N60_MEASURE_OK else { return .empty }
        func value(_ v: Double) -> Double? { v.isNaN ? nil : v }
        return LoudnessReadout(
            momentary: value(r.momentary),
            shortTerm: value(r.shortTerm),
            integrated: value(r.integrated),
            range: value(r.range),
            momentaryMax: value(r.momentaryMax),
            shortTermMax: value(r.shortTermMax),
            isGapped: r.gapped != 0,
            measuredSeconds: r.measuredSeconds
        )
    }

    // MARK: Gating (the core's exact gates, so the tests can call them directly)

    /// Tech 3341 / BS.1770-4 two-stage gate over 400 ms block powers.
    static func integratedLoudness(blockPowers: [Double]) -> Double? {
        let value = n60_measure_loudness_integrated(blockPowers, UInt64(blockPowers.count))
        return value.isNaN ? nil : value
    }

    /// Tech 3342: gate short-term windows at -70 LUFS and 20 LU under their
    /// power mean, then the spread between the 10th and 95th percentiles.
    static func loudnessRange(shortTermPowers: [Double]) -> Double? {
        let value = n60_measure_loudness_range(shortTermPowers, UInt64(shortTermPowers.count))
        return value.isNaN ? nil : value
    }
}

// MARK: - True-peak maximum

/// Highest true peak since the last Reset, fed from the engine's 4x protection
/// detector through the meter hub (no second true-peak implementation).
struct TruePeakMaxHold: Equatable, Sendable {
    private(set) var maxDBTP: Double?

    mutating func update(dbtp: Double) {
        guard dbtp.isFinite, dbtp > ProductionMeterMath.floorDB else { return }
        maxDBTP = max(maxDBTP ?? -.infinity, dbtp)
    }

    mutating func reset() { maxDBTP = nil }
}

// MARK: - Feed from the analysis capture

/// Owns the Input and Output loudness meters for one transport session and
/// turns analysis frames and demand changes into meter calls. The worker holds
/// one of these; it is separate so the behaviour is testable without a bridge.
final class ProductionLoudnessFeed {
    private(set) var input: LoudnessMeter?
    private(set) var output: LoudnessMeter?
    private var active = false
    private var lastDropped: UInt64 = 0

    var isActive: Bool { active }

    /// `active` follows the loudness demand. Resuming after a pause restarts
    /// the momentary and short-term windows but keeps the integrated history.
    func setActive(_ nowActive: Bool, sampleRate: Double) {
        if nowActive {
            ensureMeters(sampleRate: sampleRate)
            if !active {
                input?.markDiscontinuity(gapped: false)
                output?.markDiscontinuity(gapped: false)
            }
        }
        active = nowActive
    }

    func reset() {
        input?.reset()
        output?.reset()
    }

    /// The sample rate changed: a new filter set, and the old measurement no
    /// longer describes the new signal path, so everything restarts.
    func ensureMeters(sampleRate: Double) {
        guard sampleRate > 0 else { return }
        if input?.sampleRate != sampleRate {
            input = LoudnessMeter(sampleRate: sampleRate)
            output = LoudnessMeter(sampleRate: sampleRate)
        }
    }

    func ingest(_ frames: UnsafeBufferPointer<N60AnalysisFrame>) {
        guard active, let base = frames.baseAddress, !frames.isEmpty, input != nil, output != nil else { return }
        // N60AnalysisFrame is four floats (input L, R, output L, R): the core reads each pair in place, stride 4.
        let stride = MemoryLayout<N60AnalysisFrame>.stride / MemoryLayout<Float>.stride
        base.withMemoryRebound(to: Float.self, capacity: frames.count * stride) { floats in
            input?.process(interleaved: floats, stride: stride, frameCount: frames.count)
            output?.process(interleaved: floats + 2, stride: stride, frameCount: frames.count)
        }
    }

    /// Call after draining. A rising dropped-frame counter means the ring
    /// overflowed, so the signal has a hole: integrated becomes "gapped".
    func noteDroppedFrames(_ total: UInt64) {
        if active, total > lastDropped {
            input?.markDiscontinuity(gapped: true)
            output?.markDiscontinuity(gapped: true)
        }
        lastDropped = total
    }

    func readouts() -> (input: LoudnessReadout, output: LoudnessReadout)? {
        guard active, input != nil, output != nil else { return nil }
        return (input!.readout(), output!.readout())
    }
}

// MARK: - Wide sessions (E28 S6b)

extension LoudnessChannelPosition {
    /// BS.1770-4 position of a semantic program role (ITU-R BS.2051 nominal angles). The weight follows
    /// `weight`: the surround and rear roles get +1.5 dB, height roles and the LFE follow Table 3.
    init(role: OutputProgramRole) {
        switch role {
        case .frontLeft, .frontRight: self = .left
        case .frontCenter: self = .centre
        case .lowFrequencyEffects: self = .lfe
        case .sideLeft, .sideRight: self = LoudnessChannelPosition(azimuthDegrees: 90, elevationDegrees: 0, isLFE: false)
        case .rearLeft, .rearRight: self = .leftRearSurround
        case .wideLeft, .wideRight: self = LoudnessChannelPosition(azimuthDegrees: 60, elevationDegrees: 0, isLFE: false)
        case .topFrontLeft, .topFrontRight: self = .leftHeight
        case .topMiddleLeft, .topMiddleRight:
            self = LoudnessChannelPosition(azimuthDegrees: 90, elevationDegrees: 45, isLFE: false)
        case .topRearLeft, .topRearRight: self = .leftRearHeight
        }
    }

    static func positions(for roles: [OutputProgramRole]) -> [LoudnessChannelPosition] {
        roles.map { LoudnessChannelPosition(role: $0) }
    }
}

/// Loudness feed for the N-channel and binaural sessions: interleaved Input and Output frames drained from the bridge's
/// `N60LoudnessCapture`, one meter per side with that side's own channel positions. Output is nil when the session cannot
/// map its output back to program roles (a routed lane map). Runs on the analysis queue only.
final class WideLoudnessFeed {
    let inputPositions: [LoudnessChannelPosition]
    let outputPositions: [LoudnessChannelPosition]?
    private(set) var input: LoudnessMeter
    private(set) var output: LoudnessMeter?
    private var active = false
    private var lastDropped: UInt64 = 0

    var isActive: Bool { active }

    init(sampleRate: Double, inputPositions: [LoudnessChannelPosition], outputPositions: [LoudnessChannelPosition]?) {
        self.inputPositions = inputPositions
        self.outputPositions = outputPositions
        input = LoudnessMeter(sampleRate: sampleRate, channels: inputPositions)
        output = outputPositions.map { LoudnessMeter(sampleRate: sampleRate, channels: $0) }
    }

    /// Resuming after a pause restarts the momentary and short-term windows but keeps the integrated history.
    func setActive(_ nowActive: Bool) {
        if nowActive, !active {
            input.markDiscontinuity(gapped: false)
            output?.markDiscontinuity(gapped: false)
        }
        active = nowActive
    }

    func reset() {
        input.reset()
        output?.reset()
    }

    /// `inputFrames` and `outputFrames` are interleaved with the position count as the stride (read in place).
    func ingest(input inputFrames: UnsafePointer<Float>, output outputFrames: UnsafePointer<Float>?, frames: Int) {
        guard active, frames > 0 else { return }
        input.process(interleaved: inputFrames, stride: inputPositions.count, frameCount: frames)
        if let outputPositions, output != nil, let outputFrames {
            output?.process(interleaved: outputFrames, stride: outputPositions.count, frameCount: frames)
        }
    }

    /// A rising dropped-frame counter means the ring overflowed, so the signal has a hole.
    func noteDroppedFrames(_ total: UInt64) {
        if active, total > lastDropped {
            input.markDiscontinuity(gapped: true)
            output?.markDiscontinuity(gapped: true)
        }
        lastDropped = total
    }

    func readouts() -> (input: LoudnessReadout, output: LoudnessReadout?)? {
        guard active else { return nil }
        return (input.readout(), output?.readout())
    }
}
