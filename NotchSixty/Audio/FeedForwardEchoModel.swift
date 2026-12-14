import Foundation

/// E4 S22b2: how the speakers leak into the reference microphone, at the feed-forward core's
/// decimated rate fd, with a per-tap error bound from repeated sweeps.
///
/// Allocation and threading: control plane only (built after a measurement, read when a shadow
/// starts). Nothing here runs on an audio thread.
struct FeedForwardEchoPath: Codable, Equatable, Sendable {
    /// Whole fd samples of delay before the first tap.
    var bulkDelay: Int
    /// Mean of the repeats.
    var taps: [Float]
    /// Largest deviation across the repeats plus three sigma of the pre-arrival noise, per tap.
    /// All zero when only one repeat exists (a v1 store).
    var bound: [Float]

    // E21 S15 part 3l: the sums run in the core.
    var l1: Double { n60_anc_l1(taps, UInt32(taps.count)) }
    var upperL1: Double { n60_anc_upper_l1(taps, bound, UInt32(min(taps.count, bound.count))) }
}

/// E26 S7c: one hardware output's leakage into the reference microphone (class A: left main, right main and the sub
/// each swept alone). `feeds` names the program feeds the output carries (0 left, 1 right); the sub carries both.
struct FeedForwardOutputEcho: Codable, Equatable, Sendable {
    var role: String
    var outputChannel: Int
    var feeds: [Int]
    var path: FeedForwardEchoPath
}

struct FeedForwardEchoModel: Codable, Equatable, Sendable {
    /// fd, Hz.
    var sampleRate: Double
    var nativeSampleRate: Double
    var repeats: Int
    var left: FeedForwardEchoPath
    var right: FeedForwardEchoPath
    /// Smallest per-band coherence of the repeats over 25-150 Hz; nil for one repeat.
    var coherence: Double?
    /// Sum of repeat deviations over sum of mean magnitudes, the worse speaker.
    var repeatDeviation: Double?
    var capturedAt: Date
    /// E26 S7c: the per-output paths behind `left` and `right` on a direct multi-output arrangement; nil elsewhere.
    /// The stability check bounds the loop per output, so a strong coupling from one output cannot hide in a sum.
    var outputs: [FeedForwardOutputEcho]? = nil

    static let maximumTaps = 512
    static let maximumBulkDelay = 512
    static let minimumRepeats = 3
    static let onsetFraction: Float = 0.1
    static let tailFraction: Float = 0.0316  // 30 dB below the peak
    static let onsetMarginSeconds = 0.001
    static let sigmaMultiplier = 3.0
    static let minimumCoherence = 0.85
}

enum FeedForwardEchoModelError: Error, Equatable, LocalizedError {
    case unsupportedRate
    case repeatsMissing
    case silentLeakage
    case delayTooLong

    var errorDescription: String? {
        switch self {
        case .unsupportedRate: return "The leakage measurement's sample rate is not supported."
        case .repeatsMissing: return "Each speaker needs the same number of repeated leakage sweeps."
        case .silentLeakage: return "A speaker's leakage into the reference microphone was silent."
        case .delayTooLong: return "The speaker to reference delay is longer than the echo model allows."
        }
    }
}

enum FeedForwardEchoModelBuilder {
    /// `left` and `right` hold one native-rate impulse response per sweep.
    static func build(
        left: [[Float]], right: [[Float]], nativeSampleRate: Double, capturedAt: Date
    ) throws -> FeedForwardEchoModel {
        let factor = Int(N60AncDecimationFactor(nativeSampleRate))
        guard factor > 0 else { throw FeedForwardEchoModelError.unsupportedRate }
        guard !left.isEmpty, left.count == right.count else { throw FeedForwardEchoModelError.repeatsMissing }
        let fd = nativeSampleRate / Double(factor)
        let l = try side(left, nativeSampleRate: nativeSampleRate, factor: factor, fd: fd)
        let r = try side(right, nativeSampleRate: nativeSampleRate, factor: factor, fd: fd)
        return FeedForwardEchoModel(
            sampleRate: fd, nativeSampleRate: nativeSampleRate, repeats: left.count,
            left: l.path, right: r.path,
            coherence: left.count > 1 ? min(l.coherence, r.coherence) : nil,
            repeatDeviation: left.count > 1 ? max(l.deviation, r.deviation) : nil,
            capturedAt: capturedAt
        )
    }

    /// An impulse response to fd: the core's own decimation filter, with its delay removed.
    /// Output j is the response at native time D j - 1 (to within one native frame).
    static func decimate(_ ir: [Float], nativeSampleRate: Double) -> [Float] {
        guard let decimator = N60AncDecimatorCreate(nativeSampleRate) else { return [] }
        defer { N60AncDecimatorDestroy(decimator) }
        let factor = Int(N60AncDecimationFactor(nativeSampleRate))
        let padded = ir.map { $0.isFinite ? $0 : 0 } + [Float](repeating: 0, count: 16 * factor)
        var out = [Float](repeating: 0, count: padded.count / factor + 2)
        let written = Int(N60AncDecimatorProcess(
            decimator, padded, UInt32(padded.count), &out, UInt32(out.count)
        ))
        // The filter's group delay is 8 D native frames: the first 7 outputs precede time zero.
        let skip = 7
        guard written > skip else { return [] }
        // Subsampling an impulse response divides its DC gain by D: scale it back so the fd path
        // has the loudspeaker-to-microphone gain the programme actually sees.
        let gain = Float(factor)
        return out[skip..<written].map { $0 * gain }
    }

    static func side(
        _ repeats: [[Float]], nativeSampleRate: Double, factor: Int, fd: Double
    ) throws -> (path: FeedForwardEchoPath, coherence: Double, deviation: Double) {
        let decimated = repeats.map { decimate($0, nativeSampleRate: nativeSampleRate) }
        // E21 S15 part 3l: the mean, onset, tail, bound and coherence maths run in the core (n60_anc_echo_side).
        let flat = decimated.flatMap { $0 }
        let lengths = decimated.map { UInt32($0.count) }
        let margin = Int((FeedForwardEchoModel.onsetMarginSeconds * fd).rounded())
        let capacity = FeedForwardEchoModel.maximumTaps
        var taps = [Float](repeating: 0, count: capacity), bound = [Float](repeating: 0, count: capacity)
        var result = n60_anc_echo_side_result()
        let status = n60_anc_echo_side(
            flat, lengths, UInt32(decimated.count), FeedForwardEchoModel.onsetFraction,
            FeedForwardEchoModel.tailFraction, Int32(clamping: margin), UInt32(capacity),
            Int32(FeedForwardEchoModel.maximumBulkDelay), FeedForwardEchoModel.sigmaMultiplier,
            &taps, &bound, &result
        )
        if status == N60_ANC_ERR_DELAY { throw FeedForwardEchoModelError.delayTooLong }
        guard status == N60_ANC_DESIGN_OK else { throw FeedForwardEchoModelError.silentLeakage }
        let count = Int(result.tapCount)
        return (
            FeedForwardEchoPath(
                bulkDelay: Int(result.bulkDelay), taps: Array(taps[0..<count]), bound: Array(bound[0..<count])
            ),
            decimated.count > 1 ? coherence(flat, lengths, fd: fd) : 1,
            result.deviation
        )
    }

    /// |sum H_i|^2 / (N sum |H_i|^2) per band over 25-150 Hz: 1 when the repeats agree in
    /// magnitude and phase. Bands with almost no energy are left out.
    private static func coherence(_ flat: [Float], _ lengths: [UInt32], fd: Double) -> Double {
        let grid = QuietZoneFeedForwardSurveyGrid.frequenciesHz
        return n60_anc_repeat_coherence(flat, lengths, UInt32(lengths.count), grid, UInt32(grid.count), fd)
    }
}

/// The leakage stability check (E4 S22b2). PR98's maths (repeat deviation at most 0.10, and the
/// sum over speakers of the inflated path L1 times the weight L1 at most 0.10) on the in-app
/// echo model and the current shadow weights.
enum FeedForwardLeakageStabilityCheck {
    static let maximumRepeatDeviation = 0.10
    static let maximumLoopGain = 0.10

    enum Verdict: Equatable, Sendable {
        case passed(loopGain: Double)
        case notChecked(String)
        case refused(String)

        var wouldBeRefused: Bool { if case .refused = self { return true } else { return false } }
    }

    static func evaluate(model: FeedForwardEchoModel?, weightsLeft: [Float], weightsRight: [Float]) -> Verdict {
        guard let model else { return .notChecked("not checked: measure leakage again") }
        guard model.repeats >= FeedForwardEchoModel.minimumRepeats,
              let coherence = model.coherence, let deviation = model.repeatDeviation
        else { return .notChecked("not checked: measure leakage again") }
        guard coherence >= FeedForwardEchoModel.minimumCoherence else {
            return .refused(String(format: "leakage: repeats not coherent (%.2f)", coherence))
        }
        guard deviation <= maximumRepeatDeviation else {
            return .refused(String(format: "leakage: repeats differ by %.0f%%", deviation * 100))
        }
        let l1 = { (w: [Float]) in n60_anc_l1(w, UInt32(w.count)) }
        var loop = model.left.upperL1 * l1(weightsLeft) + model.right.upperL1 * l1(weightsRight)
        // E26 S7c: on a direct multi-output arrangement each output's own bound counts against every feed it carries.
        if let outputs = model.outputs {
            let perOutput = outputs.reduce(0.0) { total, output in
                total + output.feeds.reduce(0.0) { sum, feed in
                    sum + output.path.upperL1 * l1(feed == 0 ? weightsLeft : weightsRight)
                }
            }
            loop = max(loop, perOutput)
        }
        guard loop.isFinite, loop <= maximumLoopGain else {
            return .refused(String(format: "leakage: loop gain %.3f over %.2f", loop, maximumLoopGain))
        }
        return .passed(loopGain: loop)
    }
}

/// The live feed-forward arm gate (E4 S25b). Pure policy: whether the filter may be armed. Arming is
/// the only way anti-noise plays, so every condition must hold. The live-output authorisation is the
/// owner's approval of 2 Nov 2026, expressed only as the user's explicit request in
/// `FeedForwardLiveArmingController` (armed Quiet Zone, never persisted).
/// Owner decision of 31 Oct 2026 (S25 option 2): the model-error bound in the stability check is
/// accepted as the gate once echo removal has been verified at `minimumVerifiedRemovalDecibels`.
enum FeedForwardLiveArmGate {
    static let minimumVerifiedRemovalDecibels = 20.0
    static let removalNotVerifiedMessage = "echo removal is not verified at 20 dB"

    struct Inputs: Equatable, Sendable {
        var featureEnabled: Bool
        /// The separate live-output approval (QuietZoneFeedForwardAcceptanceGate.liveOutputAuthorization).
        var liveOutputAuthorized: Bool
        var stability: FeedForwardLeakageStabilityCheck.Verdict
        /// Echo removal verified in the shadow, dB; nil when not yet verified.
        var verifiedRemovalDecibels: Double?
        var leadSeconds: Double
        var requiredLeadSeconds: Double
        var referenceLive: Bool
    }

    enum Decision: Equatable, Sendable {
        case allowed
        case refused(String)

        var isAllowed: Bool { self == .allowed }
    }

    static func decide(_ input: Inputs) -> Decision {
        guard input.featureEnabled else { return .refused("feed-forward live is off") }
        guard input.liveOutputAuthorized else { return .refused("live output is not authorized") }
        switch input.stability {
        case .passed: break
        case .notChecked(let reason), .refused(let reason): return .refused(reason)
        }
        guard let removal = input.verifiedRemovalDecibels, removal.isFinite,
              removal >= minimumVerifiedRemovalDecibels
        else { return .refused(removalNotVerifiedMessage) }
        guard input.leadSeconds.isFinite, input.requiredLeadSeconds.isFinite,
              input.leadSeconds >= input.requiredLeadSeconds
        else { return .refused("reference lead is shorter than the budget") }
        guard input.referenceLive else { return .refused("reference stream is not live") }
        return .allowed
    }
}
