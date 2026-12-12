import Foundation

// E24 S3c (design note 8): the post-apply prediction when more than one lane reaches the main seat (joint bass).
//
// A lane-0 sweep enters ahead of bass management, so the main seat hears the mains and the subwoofers together. The
// prediction sums each path's complex response at the main seat: the room (that source's impulse response there), through
// its lane stage (delay-removed, like every lane of a plan), its extra delay, its gain and its polarity. Magnitude is the
// 1/6-octave power average of the sum, as for a single path; group delay comes from the sum's phase.
//
// Realtime: none (control thread, offline). Allocation: allocates freely. Sample rate: any rate to 384 kHz. Channels: one
// path per contributing source. Reset: pure function.

/// One source's contribution at the main seat.
struct RoomCorrectionPredictionPath: Sendable {
    /// The source's room impulse response at the main seat and its direct arrival (sub-sample).
    var roomImpulse: [Float]
    var arrivalFrames: Double
    /// The lane's stage in the installed plan; nil when the lane carries no correction.
    var stage: RoomCorrectionLaneStage?
    /// Delay added on the path (a sub's calibrated delay, a main's alignment delay).
    var delaySeconds = 0.0
    var gainDB = 0.0
    var polarityInverted = false
}

extension RoomCorrectionPostApplyVerifier {
    /// The summed prediction at the main seat. The time origin is the first path's arrival.
    static func prediction(
        paths: [RoomCorrectionPredictionPath], declaredLatencyFrames: UInt32, sampleRate: Double,
        criteria: RoomCorrectionPostApplyCriteria
    ) throws -> RoomCorrectionBandedResponse {
        guard let first = paths.first else { throw RoomCorrectionPostApplyError.invalidImpulse }
        // E21 S15 part 3j (G115): the evaluation grid, each path's DFT and the banded reduction run in the core.
        let origin = first.arrivalFrames
        let centres = criteria.centres(sampleRate: sampleRate)
        let per = UInt32(max(0, criteria.bandsPerOctave))
        // Evaluation frequencies: per centre, per sub-frequency: f, f (1 - eps), f (1 + eps).
        var frequencies = [Double](repeating: 0, count: centres.count * Int(N60_MEASURE_POSTAPPLY_SUBS) * 3)
        guard n60_measure_postapply_frequencies(centres, UInt64(centres.count), per, &frequencies) == N60_MEASURE_OK else {
            throw RoomCorrectionPostApplyError.invalidImpulse
        }
        // G121: every path's analysis window is checked before any stage response is computed, so a path that is both
        // invalid and staged reports `invalidImpulse`, never a filter-response error.
        for path in paths where n60_measure_postapply_window_ok(
            path.roomImpulse, UInt64(path.roomImpulse.count), path.arrivalFrames, Int64(N60_MEASURE_POSTAPPLY_PRE_FRAMES), criteria.analysisSeconds, sampleRate) == 0 {
            throw RoomCorrectionPostApplyError.invalidImpulse
        }
        var totalRe = [Double](repeating: 0, count: frequencies.count)
        var totalIm = [Double](repeating: 0, count: frequencies.count)
        for path in paths {
            var stageMagnitude: [Double]?, stagePhase: [Double]?
            if let stage = path.stage {
                let response = try RoomCorrectionCore.filterResponse(
                    sampleRate: sampleRate, taps: stage.taps, twoBand: stage.twoBand,
                    declaredLatencyFrames: declaredLatencyFrames, frequencies: frequencies)
                guard response.magnitudeDB.count == frequencies.count, response.phaseRadians.count == frequencies.count else {
                    throw RoomCorrectionPostApplyError.invalidImpulse
                }
                stageMagnitude = response.magnitudeDB
                stagePhase = response.phaseRadians
            }
            let status = n60_measure_postapply_add_path(
                path.roomImpulse, UInt64(path.roomImpulse.count), path.arrivalFrames, origin, criteria.analysisSeconds,
                sampleRate, frequencies, UInt64(frequencies.count), stageMagnitude, stagePhase, path.gainDB,
                path.polarityInverted ? 1 : 0, path.delaySeconds, &totalRe, &totalIm)
            guard status == N60_MEASURE_OK else { throw RoomCorrectionPostApplyError.invalidImpulse }
        }
        var magnitude = [Double](repeating: 0, count: centres.count)
        var delay = [Double](repeating: 0, count: centres.count)
        guard n60_measure_postapply_reduce(
            totalRe, totalIm, frequencies, UInt64(centres.count), &magnitude, &delay) == N60_MEASURE_OK else {
            throw RoomCorrectionPostApplyError.invalidImpulse
        }
        return RoomCorrectionBandedResponse(centres: centres, magnitudeDB: magnitude, groupDelaySeconds: delay)
    }
}

/// One source of the joint-bass design as the main seat measured it (E24 S11): the speakers first, then the subwoofers, in
/// the bass design's channel order. A source without a usable measurement carries nil `impulse`.
struct RoomCorrectionJointBassSource: Sendable {
    var isSubwoofer: Bool
    var impulse: [Float]?
    var directArrivalSeconds: Double?
    /// The subwoofer's calibrated gain, delay and polarity (ignored for a speaker).
    var gainDB = 0.0
    var delayMilliseconds = 0.0
    var polarityInverted = false
}

extension RoomCorrectionPostApplyVerifier {
    /// The prediction paths for a sweep on `measuredLane` with the joint bass installed: that lane's main and every
    /// subwoofer, one path each, from the main seat's own measurements (the generator sits ahead of bass management).
    /// `mainLanes` and `subLanes` are the bass plan's lanes in source order; `laneDelays` are the installed alignment delays.
    /// A source with no measurement is skipped. The bass-management crossover is not modelled (an E22 bench item).
    static func jointBassPaths(
        sources: [RoomCorrectionJointBassSource], mainLanes: [Int], subLanes: [Int],
        plan: RoomCorrectionLanePlan, measuredLane: Int, laneDelays: [RoomCorrectionLaneDelay], sampleRate: Double
    ) -> [RoomCorrectionPredictionPath] {
        func stage(_ lane: Int) -> RoomCorrectionLaneStage? {
            plan.stages.first { $0.laneMask & (1 << UInt64(lane)) != 0 }
        }
        var paths: [RoomCorrectionPredictionPath] = []
        var mainIndex = 0, subIndex = 0
        for source in sources {
            let isSub = source.isSubwoofer
            let mainLane = isSub ? nil : (mainIndex < mainLanes.count ? mainLanes[mainIndex] : nil)
            let subLane = isSub ? (subIndex < subLanes.count ? subLanes[subIndex] : nil) : nil
            if isSub { subIndex += 1 } else { mainIndex += 1 }
            guard let impulse = source.impulse, let arrival = source.directArrivalSeconds else { continue }
            var path = RoomCorrectionPredictionPath(roomImpulse: impulse, arrivalFrames: arrival * sampleRate)
            if isSub {
                guard let lane = subLane else { continue }
                let range = PhysicalSubwooferCalibration.gainRangeDB
                path.stage = stage(lane)
                path.gainDB = min(range.upperBound, max(range.lowerBound, source.gainDB))
                path.delaySeconds = min(PhysicalSubwooferCalibration.delayRangeMilliseconds.upperBound,
                                        max(0, source.delayMilliseconds)) / 1_000
                path.polarityInverted = source.polarityInverted
            } else {
                guard mainLane == measuredLane else { continue }
                path.stage = stage(measuredLane)
                path.delaySeconds = laneDelays.first { $0.lane == measuredLane }?.seconds ?? 0
            }
            paths.append(path)
        }
        return paths
    }
}
