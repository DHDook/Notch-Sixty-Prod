import Foundation

/// E35 S2: the CROSSTALK stage's parameter list (graph ABI v58) from the core designer (`n60/xtc.h`, E35 S1).
///
/// Control thread only (the design allocates and runs FFTs; it never runs on an audio callback). The list is
/// `[T, m, strength, headroom dB]` followed by the four filters of `T` taps in the order speaker L from input L, L from R,
/// R from L, R from R. The filters are always designed at strength 1: the stage's own live strength mixes them with the
/// input delayed by the same latency, and the declared headroom is the strength-1 figure, which bounds every strength.
/// Regularisation is the constant default (owner decision, 5 Dec 2026: one beta, never tied to the volume).
///
/// Nothing in production builds this yet: E35 S3 (`e35/page-and-setup`) wires the page, behind `e35.speaker-3d`.
struct CrosstalkCancellerDesign: Equatable, Sendable {
    /// Why a design was refused, with a sentence for the page.
    enum Refusal: Error, Equatable, Sendable {
        case rate(Double)
        case geometry
        case unusableResponses
        case strength(Double)
        case failed(Int32)

        var reason: String {
            switch self {
            case .rate(let rate):
                return "3D sound from two speakers needs a sample rate from 44.1 to 384 kHz (the output runs at \(Int(rate)) Hz)."
            case .geometry:
                return "The speakers must be in front of the listening seat, one on each side, and not too close together."
            case .unusableResponses:
                return "The in-ear measurement is empty, too long or too quiet to design from. Measure again."
            case .strength(let value):
                return "Strength \(value) is outside 0 to 1."
            case .failed(let code):
                return "The canceller could not be designed (code \(code))."
            }
        }
    }

    /// The stage parameters (`4 + 4 T` values).
    let parameters: [Float]
    let tapCount: UInt32
    /// Frames of delay through the stage: one 256-frame partition plus the design's modelling delay.
    let latencyFrames: UInt32
    /// The headroom the output needs for this canceller at full strength (declared to the headroom assistant, E9).
    let headroomDB: Double
    /// Own ear against other ear at the listening seat, as designed (200 Hz to 8 kHz).
    let predictedSeparationDB: Double

    static let partitionFrames: UInt32 = 256

    /// Model mode: free-field speakers at plus and minus `halfAngleDegrees` and `distanceMeters` from the head centre.
    static func model(
        sampleRate: Double, halfAngleDegrees: Double, distanceMeters: Double, strength: Double
    ) throws -> CrosstalkCancellerDesign {
        var geometry = n60_xtc_geometry()
        guard n60_xtc_geometry_symmetric(halfAngleDegrees, distanceMeters, &geometry) == N60_XTC_OK else {
            throw Refusal.geometry
        }
        return try design(sampleRate: sampleRate, strength: strength) { options, out, capacity, info in
            n60_xtc_design_model(options, &geometry, out, capacity, info)
        }
    }

    /// Measured mode: the four speaker-to-ear impulse responses at the seat, on one time base, at `sampleRate`.
    static func measured(
        sampleRate: Double, leftToLeft: [Float], leftToRight: [Float], rightToLeft: [Float], rightToRight: [Float],
        strength: Double
    ) throws -> CrosstalkCancellerDesign {
        let length = [leftToLeft.count, leftToRight.count, rightToLeft.count, rightToRight.count]
        guard Set(length).count == 1, let frames = length.first, frames > 0, frames <= Int(N60_XTC_MAX_RESPONSE_FRAMES) else {
            throw Refusal.unusableResponses
        }
        return try leftToLeft.withUnsafeBufferPointer { ll in
            try leftToRight.withUnsafeBufferPointer { lr in
                try rightToLeft.withUnsafeBufferPointer { rl in
                    try rightToRight.withUnsafeBufferPointer { rr in
                        var responses = n60_xtc_responses(
                            struct_size: UInt32(MemoryLayout<n60_xtc_responses>.size), length: UInt32(frames),
                            left_speaker_left_ear: ll.baseAddress, left_speaker_right_ear: lr.baseAddress,
                            right_speaker_left_ear: rl.baseAddress, right_speaker_right_ear: rr.baseAddress)
                        return try design(sampleRate: sampleRate, strength: strength) { options, out, capacity, info in
                            n60_xtc_design_measured(options, &responses, out, capacity, info)
                        }
                    }
                }
            }
        }
    }

    private static func design(
        sampleRate: Double, strength: Double,
        _ run: (UnsafePointer<n60_xtc_options>, UnsafeMutablePointer<Float>, UInt64, UnsafeMutablePointer<n60_xtc_info>) -> Int32
    ) throws -> CrosstalkCancellerDesign {
        guard strength.isFinite, (0...1).contains(strength) else { throw Refusal.strength(strength) }
        var options = n60_xtc_options()
        guard n60_xtc_defaults(sampleRate, &options) == N60_XTC_OK else { throw Refusal.rate(sampleRate) }
        options.strength = 1
        let taps = Int(options.tap_count)
        var info = n60_xtc_info()
        info.struct_size = UInt32(MemoryLayout<n60_xtc_info>.size)
        var filters = [Float](repeating: 0, count: 4 * taps)
        let status = filters.withUnsafeMutableBufferPointer { out in
            run(&options, out.baseAddress!, UInt64(out.count), &info)
        }
        switch status {
        case N60_XTC_OK: break
        case N60_XTC_ERR_RATE: throw Refusal.rate(sampleRate)
        case N60_XTC_ERR_GEOMETRY: throw Refusal.geometry
        case N60_XTC_ERR_UNUSABLE: throw Refusal.unusableResponses
        default: throw Refusal.failed(status)
        }
        let headroom = max(0, info.headroom_db)
        // The stage refuses a declared headroom above 60 dB; never understate it by clamping.
        guard headroom.isFinite, headroom <= 60 else { throw Refusal.failed(N60_XTC_ERR_ARGUMENT) }
        // Round the declared figure up, never down, so the Float the stage carries never understates the design's.
        var declared = Float(headroom)
        if Double(declared) < headroom { declared = declared.nextUp }
        var parameters: [Float] = [Float(taps), Float(info.latency_frames), Float(strength), declared]
        parameters += filters
        return CrosstalkCancellerDesign(
            parameters: parameters, tapCount: UInt32(taps), latencyFrames: partitionFrames + info.latency_frames,
            headroomDB: Double(declared), predictedSeparationDB: info.predicted_separation_db)
    }
}
