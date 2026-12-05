import Foundation

/// E38 S1: Swift owner of one `n60_measure_movavg` accumulator (moving-microphone spatial average).
///
/// The excitation is the generator's periodic band pink (type 6) at the rate's period; each whole period of mic
/// samples is one frame, power-averaged and divided by the exact excitation power, so the result is the magnitude of
/// the speaker-to-mic response averaged over the positions the mic passed through. Off the realtime thread only: S2
/// feeds it from the capture pipeline's block sink, never from an audio callback. Not thread-safe; one owner.
final class MovingMicAverager {
    enum Kind: UInt32 {
        case discard = 0  // N60_MEASURE_MOVAVG_DISCARD
        case noise = 1  // N60_MEASURE_MOVAVG_NOISE
        case signal = 2  // N60_MEASURE_MOVAVG_SIGNAL
    }

    enum Failure: Error, Equatable {
        case invalidArguments(Int32)
        case tooFewFrames
        case tooManyRejected
        case noSignal
        case invalidMicrophoneCalibration
        case core(Int32)
    }

    struct Status: Equatable {
        var acceptedFrames: Int
        var rejectedFrames: Int
        var rejectedClipped: Int
        var rejectedDropout: Int
        var rejectedLevel: Int
        var noiseFrames: Int
        var lastFrameLevelDB: Double
        var frameSpreadDB: Double
        var usableLowHz: Double
        var usableHighHz: Double
        var noiseFramesSkipped: Int
        var refusedFrames: Int
    }

    struct Result: Equatable {
        var frequenciesHz: [Double]
        var magnitudeDB: [Double]
        /// Cell SNR in dB per grid point (+240 when the take had no noise frames).
        var snrDB: [Double]
        var status: Status
    }

    let params: n60_measure_movavg_params
    private let handle: OpaquePointer

    var sampleRate: Double { params.sample_rate }
    var periodFrames: Int { Int(params.period_frames) }
    var gridPoints: Int { Int(params.grid_points) }

    /// The generator period for a rate (smallest power of two of at least one second, clamped); 0 for a bad rate.
    static func period(sampleRate: Double) -> Int { Int(n60_measure_movavg_period(sampleRate)) }

    static func defaults(sampleRate: Double) -> n60_measure_movavg_params {
        var params = n60_measure_movavg_params()
        n60_measure_movavg_defaults(sampleRate, &params)
        return params
    }

    /// One period of the excitation exactly as the generator's table holds it, times the level.
    static func excitation(params: n60_measure_movavg_params, seed: UInt32) throws -> [Float] {
        var params = params
        var out = [Float](repeating: 0, count: Int(params.period_frames))
        let capacity = UInt64(out.count)
        let status = out.withUnsafeMutableBufferPointer { n60_measure_movavg_excitation(&params, seed, $0.baseAddress, capacity) }
        guard status == N60_MEASURE_OK else { throw Failure.invalidArguments(status) }
        return out
    }

    init(params: n60_measure_movavg_params) throws {
        var params = params
        var handle: OpaquePointer?
        let status = n60_measure_movavg_create(&params, &handle)
        guard status == N60_MEASURE_OK, let handle else { throw Failure.invalidArguments(status) }
        self.params = params
        self.handle = handle
    }

    convenience init(sampleRate: Double) throws {
        try self.init(params: Self.defaults(sampleRate: sampleRate))
    }

    deinit { n60_measure_movavg_destroy(handle) }

    /// Appends mono mic samples of one kind; `dropout` marks the frame they land in as rejected.
    func push(_ samples: UnsafeBufferPointer<Float>, kind: Kind, dropout: Bool = false) throws {
        let flags: UInt32 = dropout ? UInt32(N60_MEASURE_MOVAVG_DROPOUT) : 0
        let status = n60_measure_movavg_push(handle, samples.baseAddress, UInt64(samples.count), kind.rawValue, flags)
        guard status == N60_MEASURE_OK else { throw Failure.core(status) }
    }

    func push(_ samples: [Float], kind: Kind, dropout: Bool = false) throws {
        try samples.withUnsafeBufferPointer { try push($0, kind: kind, dropout: dropout) }
    }

    /// The running average so far (uncalibrated), for a live view.
    func snapshot() throws -> (frequenciesHz: [Double], magnitudeDB: [Double], status: Status) {
        var hz = [Double](repeating: 0, count: gridPoints)
        var db = [Double](repeating: 0, count: gridPoints)
        var st = n60_measure_movavg_status()
        let capacity = UInt64(gridPoints)
        let status = hz.withUnsafeMutableBufferPointer { h in
            db.withUnsafeMutableBufferPointer { d in
                n60_measure_movavg_snapshot(handle, h.baseAddress, d.baseAddress, capacity, &st)
            }
        }
        guard status == N60_MEASURE_OK else { throw Failure.core(status) }
        return (hz, db, Self.status(st))
    }

    /// The final average. A microphone calibration is added per grid point the same way the sweep analyser adds it.
    func finish(calibration: RoomCorrectionMicrophoneCalibration? = nil) throws -> Result {
        var hz = [Double](repeating: 0, count: gridPoints)
        var db = [Double](repeating: 0, count: gridPoints)
        var snr = [Double](repeating: 0, count: gridPoints)
        var st = n60_measure_movavg_status()
        let capacity = UInt64(gridPoints)
        let status = hz.withUnsafeMutableBufferPointer { h in
            db.withUnsafeMutableBufferPointer { d in
                snr.withUnsafeMutableBufferPointer { s in
                    n60_measure_movavg_finish(handle, h.baseAddress, d.baseAddress, s.baseAddress, capacity, &st)
                }
            }
        }
        switch status {
        case N60_MEASURE_OK: break
        case N60_MEASURE_ERR_MOVAVG_TOO_FEW: throw Failure.tooFewFrames
        case N60_MEASURE_ERR_MOVAVG_REJECTED: throw Failure.tooManyRejected
        case N60_MEASURE_ERR_MOVAVG_NO_SIGNAL: throw Failure.noSignal
        default: throw Failure.core(status)
        }
        if let calibration {
            for index in hz.indices {
                do { db[index] += try calibration.gainDB(at: hz[index]) } catch {
                    throw Failure.invalidMicrophoneCalibration
                }
            }
        }
        return Result(frequenciesHz: hz, magnitudeDB: db, snrDB: snr, status: Self.status(st))
    }

    private static func status(_ s: n60_measure_movavg_status) -> Status {
        Status(
            acceptedFrames: Int(s.accepted_frames), rejectedFrames: Int(s.rejected_frames),
            rejectedClipped: Int(s.rejected_clipped), rejectedDropout: Int(s.rejected_dropout),
            rejectedLevel: Int(s.rejected_level), noiseFrames: Int(s.noise_frames),
            lastFrameLevelDB: s.last_frame_level_db, frameSpreadDB: s.frame_spread_db,
            usableLowHz: s.usable_low_hz, usableHighHz: s.usable_high_hz,
            noiseFramesSkipped: Int(s.noise_frames_skipped), refusedFrames: Int(s.refused_frames))
    }
}
