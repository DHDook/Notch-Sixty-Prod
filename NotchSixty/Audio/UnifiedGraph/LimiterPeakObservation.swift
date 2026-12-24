import Foundation

/// E38 S44 (G169): what the program limiter of a stereo session read since an observation began, for Measured headroom.
/// The core's values are read-and-reset and the meters read them too, so the graph host adds every read to this record,
/// whoever asked for it; no reader can take a peak away from the observation. Peaks are the core's own true-peak readings;
/// this only keeps the highest. Control plane, under the host lock.
struct LimiterPeakObservation: Equatable, Sendable {
    struct Output: Equatable, Sendable {
        /// Highest true peak at the limiter's input and output (linear) and its deepest reduction (dB).
        var inputTruePeakLinear: Float = 0
        var outputTruePeakLinear: Float = 0
        var gainReductionDB: Float = 0
        /// The latest read: the limiter ran with true-peak detection.
        var guardActive = false
    }

    /// By output lane: 0 is left, 1 is right.
    var outputs: [Int: Output] = [:]
    var safetyClampEvents: UInt64 = 0
    /// A new graph was published since it began. The old one plays on until the swap and its last peaks cannot be read any
    /// more, so the record may miss some: the observation has to start again.
    var graphReplaced = false

    /// True-peak detection is on at every output, and at least one output was read.
    var guardActive: Bool { !outputs.isEmpty && outputs.values.allSatisfy(\.guardActive) }
    var inputTruePeakLinear: Float { outputs.values.map(\.inputTruePeakLinear).max() ?? 0 }
    var outputTruePeakLinear: Float { outputs.values.map(\.outputTruePeakLinear).max() ?? 0 }
    var gainReductionDB: Float { outputs.values.map(\.gainReductionDB).max() ?? 0 }
    /// The output with the highest peak at the limiter; the lower lane when they are equal, nil before anything played.
    var loudestOutput: Int? {
        outputs.filter { $0.value.inputTruePeakLinear > 0 }
            .min { ($1.value.inputTruePeakLinear, $0.key) < ($0.value.inputTruePeakLinear, $1.key) }?.key
    }

    /// The program limiter of output `lane`: the linked group's stage, or that output's own with Independent per output on.
    static func isProgramLimiter(stageId: UInt32, lane: UInt32) -> Bool {
        lane < 2 && (stageId == N60_LSTAGE_PROTECTION || stageId == UnifiedGraphOutputProtection.userLaneStageBase + lane)
    }

    mutating func add(_ reading: n60_dynamics_readback, lane: UInt32) {
        var output = outputs[Int(lane)] ?? Output()
        output.inputTruePeakLinear = max(output.inputTruePeakLinear, reading.inTruePeak)
        output.outputTruePeakLinear = max(output.outputTruePeakLinear, reading.outTruePeak)
        output.gainReductionDB = max(output.gainReductionDB, reading.grMaxDb)
        output.guardActive = reading.guardActive != 0
        outputs[Int(lane)] = output
        safetyClampEvents += UInt64(reading.reserved)
    }
}

/// Which kind of session renders, as far as Measured headroom is concerned (E38 S44, G169).
enum MeasuredHeadroomSession: Equatable, Sendable {
    case stereo, multichannel, headphones
}

extension AudioIOEngine {
    /// nil while nothing plays.
    var measuredHeadroomSession: MeasuredHeadroomSession? {
        if transportSession != nil { return .stereo }
        if nChannelTransportSession != nil { return .multichannel }
        return binauralHeadphoneTransportSession == nil ? nil : .headphones
    }

    /// Starts a fresh observation of the stereo limiter. False when no graph renders a stereo session.
    func beginLimiterPeakObservation() -> Bool {
        guard let host = transportSession?.unifiedGraphReadback else { return false }
        host.beginLimiterObservation()
        return true
    }

    /// The observation so far, brought up to date; nil when none runs on the present session.
    func limiterPeakObservation() -> LimiterPeakObservation? {
        transportSession?.unifiedGraphReadback?.updatedLimiterObservation()
    }

    /// Dynamic Gain Rider is on, or was in this session (it lets go slowly, by an amount the graph does not report).
    var gainRiderAffectsLimiterPeaks: Bool {
        dynamicsConfiguration.gainRider.enabled || transportSession?.unifiedGraphReadback?.hasRunGainRider == true
    }

    func endLimiterPeakObservation() {
        transportSession?.unifiedGraphReadback?.endLimiterObservation()
    }
}
