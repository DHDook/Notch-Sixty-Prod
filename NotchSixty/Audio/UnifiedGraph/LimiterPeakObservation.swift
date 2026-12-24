import Foundation

/// E38 S44 (G169): what the program limiter of a stereo session read since an observation began, for Measured headroom.
/// The core's values are read-and-reset and the meters read them too, so the graph host adds every read to this record,
/// whoever asked for it (`ProgramLimiterShares` does the same between the meters); no reader can take a peak away from it.
/// Peaks are the core's own true-peak readings; this only keeps the highest. Control plane, under the host lock.
struct LimiterPeakObservation: Equatable, Sendable {
    struct Output: Equatable, Sendable {
        /// Highest true peak at the limiter's input and output (linear) and its deepest reduction (dB).
        var inputTruePeakLinear: Float = 0
        /// The input peak with the Dynamic Gain Rider's attenuation taken out (the core's figure; equal while the rider is idle).
        var preRiderTruePeakLinear: Float = 0
        var outputTruePeakLinear: Float = 0
        var gainReductionDB: Float = 0
        /// The most the Dynamic Gain Rider took since it began (dB).
        var gainRiderAttenuationDB: Float = 0
        /// The latest read: the limiter's sustained reduction (dB, a 1 s follower).
        var sustainedGainReductionDB: Float = 0
        /// The latest read: about what that would be without the Dynamic Gain Rider (the core's figure; equal while it is idle).
        var preRiderSustainedGainReductionDB: Float = 0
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
    var preRiderTruePeakLinear: Float { outputs.values.map(\.preRiderTruePeakLinear).max() ?? 0 }
    var outputTruePeakLinear: Float { outputs.values.map(\.outputTruePeakLinear).max() ?? 0 }
    var gainReductionDB: Float { outputs.values.map(\.gainReductionDB).max() ?? 0 }
    var gainRiderAttenuationDB: Float { outputs.values.map(\.gainRiderAttenuationDB).max() ?? 0 }
    var sustainedGainReductionDB: Float { outputs.values.map(\.sustainedGainReductionDB).max() ?? 0 }
    var preRiderSustainedGainReductionDB: Float { outputs.values.map(\.preRiderSustainedGainReductionDB).max() ?? 0 }
    /// The output with the highest peak on its way to the limiter, the rider's attenuation taken out; the lower lane when they are equal, nil before anything played.
    var loudestOutput: Int? {
        outputs.filter { $0.value.preRiderTruePeakLinear > 0 }
            .min { ($1.value.preRiderTruePeakLinear, $0.key) < ($0.value.preRiderTruePeakLinear, $1.key) }?.key
    }

    /// The program limiter of output `lane`: the linked group's stage, or that output's own with Independent per output on.
    static func isProgramLimiter(stageId: UInt32, lane: UInt32) -> Bool {
        lane < 2 && (stageId == N60_LSTAGE_PROTECTION || stageId == UnifiedGraphOutputProtection.userLaneStageBase + lane)
    }

    mutating func add(_ reading: n60_dynamics_readback, lane: UInt32) {
        var output = outputs[Int(lane)] ?? Output()
        output.inputTruePeakLinear = max(output.inputTruePeakLinear, reading.inTruePeak)
        output.preRiderTruePeakLinear = max(output.preRiderTruePeakLinear, reading.inTruePeakPreRider)
        output.gainRiderAttenuationDB = max(output.gainRiderAttenuationDB, reading.riderMaxDb)
        output.sustainedGainReductionDB = reading.sustainedNowDb
        output.preRiderSustainedGainReductionDB = reading.sustainedPreRiderDb
        output.outputTruePeakLinear = max(output.outputTruePeakLinear, reading.outTruePeak)
        output.gainReductionDB = max(output.gainReductionDB, reading.grMaxDb)
        output.guardActive = reading.guardActive != 0
        outputs[Int(lane)] = output
        safetyClampEvents += UInt64(reading.reserved)
    }
}

/// What each reader of the program limiter has not seen yet (E38 S46). The core resets its peaks on a read, so of several
/// readers only the first would get them: every read is kept here for the others. Control plane, under the host lock.
struct ProgramLimiterShares {
    /// The stereo overlay (every caller of the engine's diagnostics snapshot shares it, the meters first), the diagnostics
    /// record of a session without one, and the per-output list.
    enum Reader: CaseIterable { case meters, record, outputs }

    private struct Key: Hashable { var reader: Reader; var stageId: UInt32; var lane: UInt32 }
    private var pending: [Key: n60_dynamics_readback] = [:]

    /// `fresh` was just read from the core. Returns it with what others read since `reader` last asked; nil only collects.
    mutating func take(_ fresh: n60_dynamics_readback, stageId: UInt32, lane: UInt32, for reader: Reader?) -> n60_dynamics_readback {
        var result = fresh
        for other in Reader.allCases {
            let key = Key(reader: other, stageId: stageId, lane: lane)
            if other == reader {
                if let earlier = pending.removeValue(forKey: key) { result.keepMaxima(of: earlier) }
            } else {
                var kept = fresh
                if let earlier = pending[key] { kept.keepMaxima(of: earlier) }
                pending[key] = kept
            }
        }
        return result
    }
}

extension n60_dynamics_readback {
    /// Adds an earlier read of the same limiter: the values the core resets on a read; the present state stays as it is here.
    mutating func keepMaxima(of earlier: Self) {
        grMaxDb = max(grMaxDb, earlier.grMaxDb)
        inTruePeak = max(inTruePeak, earlier.inTruePeak)
        outTruePeak = max(outTruePeak, earlier.outTruePeak)
        inTruePeakPreRider = max(inTruePeakPreRider, earlier.inTruePeakPreRider)
        riderMaxDb = max(riderMaxDb, earlier.riderMaxDb)
        reserved &+= earlier.reserved  // safety clamps
    }

    /// Folds in another output's limiter: the highest of each figure; the guard only when it is on at both.
    mutating func formHighest(with other: Self) {
        keepMaxima(of: other)
        grNowDb = max(grNowDb, other.grNowDb)
        riderNowDb = max(riderNowDb, other.riderNowDb)
        sustainedNowDb = max(sustainedNowDb, other.sustainedNowDb)
        sustainedPreRiderDb = max(sustainedPreRiderDb, other.sustainedPreRiderDb)
        effectiveReleaseMs = max(effectiveReleaseMs, other.effectiveReleaseMs)
        guardActive = min(guardActive, other.guardActive)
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

    /// True-peak detection is on in the running graph, even when its limiter has not reported yet.
    var limiterGuardIsPublished: Bool { transportSession?.unifiedGraphReadback?.limiterGuardIsPublished == true }

    func endLimiterPeakObservation() {
        transportSession?.unifiedGraphReadback?.endLimiterObservation()
    }
}
