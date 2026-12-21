import Foundation

// E11 S12: distortion and compression against level (`e11.distortion-vs-level`).
//
// A series is one on-axis Lab protocol per planned level (-30, -24, -18, -12, -6 dBFS peak: the owner's rules of 7 Dec
// 2026, read from the core). The steps play in ascending order; after each capture the series is checked against the
// stop rule (3 % THD anywhere in the band, or 1 dB compression in any band against the lowest step). The first step
// that breaks the rule closes the series: it and every step above it are never played again. The clean-level limit is
// the highest step below the stop. Offering that limit to the per-output protection settings is a user action only.
//
// Lab captures play through `MultichannelCalibrationTransport`, which bypasses the graph, so "existing output protection
// active throughout" is enforced by refusing any step whose peak level is above the output's protection ceiling (the
// program limiter, the per-output ceiling and the hard limit): the step is recorded as a protection stop, never played.
// Everything here is offline Swift on the main actor or an analysis task; nothing runs on an audio callback.

enum SpeakerMeasurementLabLevelSeriesPolicy {
    /// The planned step levels, ascending; empty only if the core rejects its own defaults.
    static var plannedLevels: [Double] {
        (try? MeasurementCore.levelPlan()) ?? []
    }

    static func isPlannedLevel(_ level: Double) -> Bool {
        level.isFinite && plannedLevels.contains { abs($0 - level) < 1e-6 }
    }

    /// The multitone follows the sweep on repeat 0 of each step: one settling period, then two analysed periods.
    static let multitoneSettlePeriods = 1
    static let multitoneAnalysedPeriods = 2
    static var multitonePlayedPeriods: Int { multitoneSettlePeriods + multitoneAnalysedPeriods }

    static func playsMultitone(repeatIndex: Int) -> Bool { repeatIndex == 0 }

    /// E38 I15: with `e38.imd` on, the SMPTE pair then the DFD pair follow the multitone on repeat 0, each one settling
    /// period then two analysed periods (about 6 s more per step).
    static let twoToneSettlePeriods = 1
    static let twoToneAnalysedPeriods = 2
    static var twoTonePlayedPeriods: Int { twoToneSettlePeriods + twoToneAnalysedPeriods }

    /// The two-level comparison options for "lowest step against step k": the whole plan spans 24 dB.
    static var compressionOptions: SpeakerMeasurementLabLevelDependenceOptions {
        var options = SpeakerMeasurementLabLevelDependenceOptions()
        options.maximumExcitationStepDB = 24
        return options
    }

    /// One protocol per planned level, sharing a fresh series ID, from an on-axis template.
    static func makeProtocols(
        name: String,
        request: SpeakerMeasurementLabRequest,
        driverCaptureSource: MultichannelCalibrationSource? = nil,
        idFactory: () -> UUID = UUID.init
    ) throws -> [SpeakerMeasurementLabProtocol] {
        guard request.mode == .wholeSpeakerOnAxis || request.mode == .driverNearField else {
            throw SpeakerMeasurementLabSessionError.invalidProtocol
        }
        // E38 I15 S36: a routed way plays through its protected render, which takes at most -24 dBFS at its input.
        let levels = plannedLevels.filter {
            request.mode == .wholeSpeakerOnAxis || SpeakerMeasurementLabRoutedWayAcquisitionPlanner.levelRange.contains($0)
        }
        guard !levels.isEmpty else { throw SpeakerMeasurementLabSessionError.invalidProtocol }
        let seriesID = idFactory()
        return levels.map { level in
            SpeakerMeasurementLabProtocol(
                id: idFactory(),
                name: "\(name) · \(Int(level.rounded())) dBFS",
                request: request,
                excitationLevelDBFS: level,
                driverCaptureSource: driverCaptureSource,
                levelSeriesID: seriesID)
        }
    }
}

/// THD and multitone results of one series capture. The raw capture is not stored, so these are computed at capture time.
struct SpeakerMeasurementLabLevelDistortion: Codable, Equatable, Sendable {
    var thdFrequencyHz: [Double]
    var thdDB: [Double]
    var multitoneFrequencyHz: [Double]? = nil
    var multitoneDistortionAndNoiseDB: [Double]? = nil
    var multitoneTotalDistortionAndNoisePercent: Double? = nil
    /// E38 I15: SMPTE intermodulation and difference-frequency distortion, nil when the step played no two-tone periods
    /// (flag off, a later repeat, an older session) or the core could not analyse them. Old sessions decode.
    var imd: MeasurementCore.TwoToneResult? = nil
    var dfd: MeasurementCore.TwoToneResult? = nil
    /// E38 I15 S36 (G138): the way's pass band cannot hold an SMPTE pair, so none was played (DFD only).
    var smpteNotMeasurable: Bool? = nil

    var isFinite: Bool {
        thdFrequencyHz.count == thdDB.count
            && thdFrequencyHz.allSatisfy(\.isFinite) && thdDB.allSatisfy(\.isFinite)
            && (multitoneFrequencyHz?.count ?? 0) == (multitoneDistortionAndNoiseDB?.count ?? 0)
            && (multitoneDistortionAndNoiseDB ?? []).allSatisfy(\.isFinite)
            && (multitoneTotalDistortionAndNoisePercent ?? 0).isFinite
            && (imd?.isFinite ?? true) && (dfd?.isFinite ?? true)
    }
}

enum SpeakerMeasurementLabLevelSeriesStopReason: String, Codable, Equatable, Sendable {
    /// THD passed the limit at this step.
    case thd
    /// The response compressed past the limit against the lowest step.
    case compression
    /// This step's peak level is above the output's protection ceiling; it was refused before playing.
    case protectionCeiling
    /// THD or the two-level comparison could not be computed, so the step is not known to be safe.
    case analysisFailed

    var displayText: String {
        switch self {
        case .thd: return "THD passed the limit"
        case .compression: return "Compression passed the limit"
        case .protectionCeiling: return "Above the output protection ceiling (not played)"
        case .analysisFailed: return "Could not be analyzed (stopped to be safe)"
        }
    }
}

struct SpeakerMeasurementLabLevelSeriesStop: Codable, Equatable, Sendable {
    var seriesID: UUID
    var protocolID: UUID
    var levelDBFS: Double
    var reason: SpeakerMeasurementLabLevelSeriesStopReason
}

extension SpeakerMeasurementLabSession {
    /// The series' steps, ascending by level.
    func levelSeriesProtocols(_ seriesID: UUID) -> [SpeakerMeasurementLabProtocol] {
        protocols.filter { $0.levelSeriesID == seriesID }
            .sorted { ($0.excitationLevelDBFS ?? 0) < ($1.excitationLevelDBFS ?? 0) }
    }

    /// Each series ID once, in protocol order.
    var levelSeriesIDs: [UUID] {
        var seen = Set<UUID>()
        return protocols.compactMap(\.levelSeriesID).filter { seen.insert($0).inserted }
    }

    func levelSeriesStop(_ seriesID: UUID) -> SpeakerMeasurementLabLevelSeriesStop? {
        levelSeriesStops?.first { $0.seriesID == seriesID }
    }

    /// A step at or above its series' stop is closed: it is never played again and counts as done with what it has.
    func isClosedByLevelSeriesStop(_ labProtocol: SpeakerMeasurementLabProtocol) -> Bool {
        guard let seriesID = labProtocol.levelSeriesID,
              let stop = levelSeriesStop(seriesID),
              let level = labProtocol.excitationLevelDBFS else { return false }
        return level >= stop.levelDBFS - 1e-9
    }

    /// Series steps share mode, target and geometry and are stored ascending; each series has at most one stop, on one
    /// of its own steps, and no step above the stop has a capture (a protection stop's own step has none either).
    func validateLevelSeriesStops() throws {
        for seriesID in levelSeriesIDs {
            let members = protocols.filter { $0.levelSeriesID == seriesID }
            guard let first = members.first else { continue }
            let levels = members.compactMap(\.excitationLevelDBFS)
            guard levels.count == members.count,
                  zip(levels, levels.dropFirst()).allSatisfy({ $0 < $1 }),
                  members.allSatisfy({ $0.request == first.request }) else {
                throw SpeakerMeasurementLabSessionError.invalidSession
            }
        }
        var stoppedSeries = Set<UUID>()
        for stop in levelSeriesStops ?? [] {
            guard stoppedSeries.insert(stop.seriesID).inserted,
                  let step = protocols.first(where: { $0.id == stop.protocolID }),
                  step.levelSeriesID == stop.seriesID,
                  let level = step.excitationLevelDBFS,
                  abs(level - stop.levelDBFS) < 1e-6 else {
                throw SpeakerMeasurementLabSessionError.invalidSession
            }
            for member in protocols where member.levelSeriesID == stop.seriesID {
                guard let memberLevel = member.excitationLevelDBFS else { continue }
                let playedAfterStop = memberLevel > stop.levelDBFS + 1e-9
                    || (stop.reason == .protectionCeiling && member.id == stop.protocolID)
                if playedAfterStop && captures.contains(where: { $0.protocolID == member.id }) {
                    throw SpeakerMeasurementLabSessionError.invalidSession
                }
            }
        }
    }
}

/// What a series step plays and how its capture splits into the sweep part and the multitone part.
struct SpeakerMeasurementLabLevelSeriesExcitation: Equatable, Sendable {
    /// Played after the lead-in: the sweep, its tail of silence, then (repeat 0) the multitone periods.
    var outputSamples: [Float]
    /// The capture prefix the ordinary sweep analysis reads: the program's `captureFrameCount`.
    var sweepCaptureFrameCount: Int
    /// The first analysed multitone frame in the capture, or nil when this repeat plays no multitone.
    var multitoneStartFrame: Int?
    var multitonePeakDBFS: Double
    /// E38 I15: the first analysed frame of the SMPTE and DFD periods, nil unless `includeTwoTone` and repeat 0.
    var imdStartFrame: Int? = nil
    var dfdStartFrame: Int? = nil
    /// E38 I15 S36: a routed way's pass band; the two-tone tones and their analysis come from it. nil is the full band.
    var twoToneBand: ClosedRange<Double>? = nil
    /// E38 I15 S36 (G138): the band could not hold an SMPTE pair, so only the DFD pair was played.
    var smpteNotMeasurable = false

    /// `includeTwoTone` is the `e38.imd` decision, made by the caller (Swift reads the flag, nothing below does). Off:
    /// the excitation is byte-identical to the S12 one. The two-tone periods have the same peak as the step, so the
    /// protection refusal, which looks at the step's level before anything plays, covers them unchanged.
    static func make(program: RoomCorrectionSweepProgram, repeatIndex: Int, includeTwoTone: Bool = false) throws -> Self {
        let level = program.settings.levelDBFS
        guard level.isFinite, level <= MeasurementCore.LevelSeriesRules.hardCapDBFS + 1e-9 else {
            throw SpeakerMeasurementLabSessionError.invalidProtocol
        }
        var output = program.sweepSamples
        var multitoneStart: Int?
        var imdStart: Int?
        var dfdStart: Int?
        if SpeakerMeasurementLabLevelSeriesPolicy.playsMultitone(repeatIndex: repeatIndex) {
            let period = try MeasurementCore.makeMultitonePeriod(sampleRate: program.sampleRate, peakDBFS: level)
            output.append(contentsOf: [Float](repeating: 0, count: program.tailFrames))
            multitoneStart = program.leadInFrames + output.count
                + SpeakerMeasurementLabLevelSeriesPolicy.multitoneSettlePeriods * period.count
            for _ in 0..<SpeakerMeasurementLabLevelSeriesPolicy.multitonePlayedPeriods {
                output.append(contentsOf: period)
            }
            if includeTwoTone {
                let settle = SpeakerMeasurementLabLevelSeriesPolicy.twoToneSettlePeriods
                for kind in [MeasurementCore.TwoToneKind.smpte, .dfd] {
                    let pair = try MeasurementCore.makeTwoTonePeriod(
                        kind: kind, sampleRate: program.sampleRate, peakDBFS: level)
                    let start = program.leadInFrames + output.count + settle * pair.count
                    if kind == .smpte { imdStart = start } else { dfdStart = start }
                    for _ in 0..<SpeakerMeasurementLabLevelSeriesPolicy.twoTonePlayedPeriods {
                        output.append(contentsOf: pair)
                    }
                }
            }
        }
        return Self(
            outputSamples: output, sweepCaptureFrameCount: program.captureFrameCount,
            multitoneStartFrame: multitoneStart, multitonePeakDBFS: level,
            imdStartFrame: imdStart, dfdStartFrame: dfdStart)
    }

    /// E38 I15 S36: one step of a per-driver series. `program` is the way-band sweep; the mono source is the sweep, a tail
    /// of `tail + flushFrames` silence (so the way's delay and ring-out end before anything else) and, on repeat 0, the
    /// SMPTE then DFD pairs the core places in `passband` (an unfit kind is skipped, SMPTE reported as not measurable).
    /// No multitone: it is full-band, and the way's filters would leave most of its tones in the stop band.
    static func makeDriver(
        program: RoomCorrectionSweepProgram, flushFrames: Int, passband: ClosedRange<Double>,
        repeatIndex: Int, includeTwoTone: Bool
    ) throws -> Self {
        let level = program.settings.levelDBFS
        guard level.isFinite, level <= MeasurementCore.LevelSeriesRules.hardCapDBFS + 1e-9, flushFrames > 0 else {
            throw SpeakerMeasurementLabSessionError.invalidProtocol
        }
        var output = program.sweepSamples
        var result = Self(
            outputSamples: [], sweepCaptureFrameCount: program.captureFrameCount + flushFrames,
            multitoneStartFrame: nil, multitonePeakDBFS: level, twoToneBand: passband)
        if SpeakerMeasurementLabLevelSeriesPolicy.playsMultitone(repeatIndex: repeatIndex), includeTwoTone {
            output.append(contentsOf: [Float](repeating: 0, count: program.tailFrames + flushFrames))
            let settle = SpeakerMeasurementLabLevelSeriesPolicy.twoToneSettlePeriods
            for kind in [MeasurementCore.TwoToneKind.smpte, .dfd] {
                guard MeasurementCore.twoToneFits(kind: kind, sampleRate: program.sampleRate, band: passband) else {
                    if kind == .smpte { result.smpteNotMeasurable = true }
                    continue
                }
                let pair = try MeasurementCore.makeTwoTonePeriod(
                    kind: kind, sampleRate: program.sampleRate, peakDBFS: level, band: passband)
                let start = program.leadInFrames + output.count + settle * pair.count
                if kind == .smpte { result.imdStartFrame = start } else { result.dfdStartFrame = start }
                for _ in 0..<SpeakerMeasurementLabLevelSeriesPolicy.twoTonePlayedPeriods {
                    output.append(contentsOf: pair)
                }
            }
        }
        result.outputSamples = output
        return result
    }

    /// The part of `capture` the ordinary sweep analysis expects (`captureFrameCount` frames).
    func sweepCapture(_ capture: MultichannelCalibrationCapture) -> MultichannelCalibrationCapture {
        var trimmed = capture
        trimmed.samples = Array(capture.samples.prefix(sweepCaptureFrameCount))
        trimmed.referenceSamples = capture.referenceSamples.map { Array($0.prefix(sweepCaptureFrameCount)) }
        trimmed.seatSamples = capture.seatSamples.map { Array($0.prefix(sweepCaptureFrameCount)) }
        return trimmed
    }

    /// THD from the synchronised sweep (the S3 recipe in `MeasurementAnalysisModel.distortion(of:)`) and, when played,
    /// the multitone's distortion and noise between the tones. Allocates; never call from an audio callback.
    func analyze(rawCapture: [Float], program: RoomCorrectionSweepProgram) throws -> SpeakerMeasurementLabLevelDistortion {
        let settings = program.settings
        let sweep = program.singleSweep
        let start = program.leadInFrames
        let end = start + sweep.count + program.tailFrames
        guard end <= rawCapture.count, rawCapture.allSatisfy(\.isFinite),
              settings.endFrequencyHz > settings.startFrequencyHz, settings.startFrequencyHz > 0 else {
            throw MeasurementAnalysisError.invalidArguments
        }
        let observed = Array(rawCapture[start..<end])
        var excitation = [Float](repeating: 0, count: observed.count)
        excitation.replaceSubrange(0..<sweep.count, with: sweep)
        let response = try MeasurementCore.deconvolve(
            excitation: excitation, observed: observed,
            regularizationRatio: Double(RoomCorrectionMeasurementAnalyzer.regularizationPowerRatio))
        let info = MeasurementCore.SweepInfo(
            frameCount: sweep.count,
            sweepRateSeconds: settings.durationSeconds / log(settings.endFrequencyHz / settings.startFrequencyHz),
            durationSeconds: settings.durationSeconds)
        let distortion = try MeasurementCore.analyzeDistortion(
            response: response, sampleRate: program.sampleRate, sweep: info,
            startFrequencyHz: settings.startFrequencyHz, endFrequencyHz: settings.endFrequencyHz)
        var kept: [(Double, Double)] = []
        for (frequency, thd) in zip(distortion.frequencyHz, distortion.thdDB)
            where thd > MeasurementCore.DistortionResult.noDataDB + 0.5 && thd.isFinite {
            kept.append((frequency, thd))
        }
        var result = SpeakerMeasurementLabLevelDistortion(thdFrequencyHz: kept.map(\.0), thdDB: kept.map(\.1))
        if let multitoneStartFrame {
            let multitone = try MeasurementCore.analyzeMultitone(
                capture: rawCapture, startFrame: multitoneStartFrame,
                periods: SpeakerMeasurementLabLevelSeriesPolicy.multitoneAnalysedPeriods,
                sampleRate: program.sampleRate, peakDBFS: multitonePeakDBFS)
            result.multitoneFrequencyHz = multitone.frequencyHz
            result.multitoneDistortionAndNoiseDB = multitone.distortionAndNoiseDB
            result.multitoneTotalDistortionAndNoisePercent = multitone.totalDistortionAndNoisePercent
        }
        // E38 I15: a two-tone failure leaves its field nil; it never fails the step (IMD is reported, never a stop).
        func twoTone(_ kind: MeasurementCore.TwoToneKind, _ start: Int?) -> MeasurementCore.TwoToneResult? {
            start.flatMap {
                try? MeasurementCore.analyzeTwoTone(
                    kind: kind, capture: rawCapture, startFrame: $0,
                    periods: SpeakerMeasurementLabLevelSeriesPolicy.twoToneAnalysedPeriods,
                    sampleRate: program.sampleRate, peakDBFS: multitonePeakDBFS, band: twoToneBand)
            }
        }
        if smpteNotMeasurable { result.smpteNotMeasurable = true }
        result.imd = twoTone(.smpte, imdStartFrame)
        result.dfd = twoTone(.dfd, dfdStartFrame)
        return result
    }
}

/// One step's row in the series report.
struct SpeakerMeasurementLabLevelSeriesStepResult: Equatable, Sendable {
    var protocolID: UUID
    var levelDBFS: Double
    var captureCount: Int
    var repeatCount: Int
    /// THD (worst capture per frequency) and, above the lowest step, compression against the lowest step.
    var assessment: MeasurementCore.LevelStepAssessment?
    /// The step's THD curve as assessed (worst capture per frequency).
    var thdFrequencyHz: [Double]
    var thdPercent: [Double]
    var multitone: SpeakerMeasurementLabLevelDistortion?
    /// E38 I15: the worst (highest total) two-tone result over the step's captures that played them.
    var imd: MeasurementCore.TwoToneResult? = nil
    var dfd: MeasurementCore.TwoToneResult? = nil
    /// E38 I15 S36 (G138): a captured step whose way could not hold an SMPTE pair.
    var smpteNotMeasurable = false
    var closed: Bool
    /// E11 S12b (G5): a capture of this step used the shared-clock reference path, which plays no multitone.
    var sharedClockReference: Bool = false
}

struct SpeakerMeasurementLabLevelSeriesReport: Equatable, Sendable {
    var seriesID: UUID
    var source: MultichannelCalibrationSource
    var steps: [SpeakerMeasurementLabLevelSeriesStepResult]
    var stop: SpeakerMeasurementLabLevelSeriesStop?
    var verdict: MeasurementCore.LevelVerdict?
    /// Every open step is captured or the series stopped.
    var finished: Bool
    /// E38 I15 S36: a per-driver series (one routed way, through its protected render). Its clean level is the way's, so it
    /// is never offered as a whole-speaker output ceiling, and it stops on THD only.
    var perDriver = false

    /// The highest step known to be clean: below the stop, or the top step run when nothing stopped. nil until the
    /// series is finished, and when the lowest step already failed.
    var cleanLevelDBFS: Double? { finished ? verdict?.cleanLevelDBFS : nil }
}

/// The stop rule and the series reports. Pure functions of the session, so they are tested without hardware.
struct SpeakerMeasurementLabLevelSeriesEvaluator: Sendable {
    private let comparison = SpeakerMeasurementLabLevelDependenceAnalyzer()

    /// The stop the newest capture of `protocolID` triggers, or nil when the series continues.
    func stop(afterCaptureOf protocolID: UUID, in session: SpeakerMeasurementLabSession) -> SpeakerMeasurementLabLevelSeriesStop? {
        guard let step = session.protocols.first(where: { $0.id == protocolID }),
              let seriesID = step.levelSeriesID,
              session.levelSeriesStop(seriesID) == nil,
              let level = step.excitationLevelDBFS,
              let latest = session.captures.last(where: { $0.protocolID == protocolID }) else { return nil }
        func stopped(_ reason: SpeakerMeasurementLabLevelSeriesStopReason) -> SpeakerMeasurementLabLevelSeriesStop {
            SpeakerMeasurementLabLevelSeriesStop(seriesID: seriesID, protocolID: protocolID, levelDBFS: level, reason: reason)
        }
        guard let distortion = latest.levelDistortion, distortion.isFinite,
              let thd = try? MeasurementCore.assessLevelStep(
                  levelDBFS: level, thdFrequencyHz: distortion.thdFrequencyHz, thdDB: distortion.thdDB,
                  deltaFrequencyHz: [], transferDeltaDB: []) else {
            return stopped(.analysisFailed)
        }
        if thd.stoppedForTHD { return stopped(.thd) }

        // E38 I15 S36: a per-driver series stops on THD only; the compression comparison is whole-speaker on-axis (G150).
        guard step.request.mode == .wholeSpeakerOnAxis else { return nil }
        let captured = session.captures.filter { $0.protocolID == protocolID }.count
        let members = session.levelSeriesProtocols(seriesID)
        guard captured >= step.request.repeatCount, let lowest = members.first, lowest.id != protocolID else { return nil }
        switch compression(of: step, against: lowest, in: session) {
        case .none: return stopped(.analysisFailed)
        case .some(let assessment): return assessment.stoppedForCompression ? stopped(.compression) : nil
        }
    }

    func reports(for session: SpeakerMeasurementLabSession) -> [SpeakerMeasurementLabLevelSeriesReport] {
        session.levelSeriesIDs.compactMap { report(seriesID: $0, in: session) }
    }

    func report(seriesID: UUID, in session: SpeakerMeasurementLabSession) -> SpeakerMeasurementLabLevelSeriesReport? {
        let members = session.levelSeriesProtocols(seriesID)
        guard let lowest = members.first, let source = lowest.captureSource else { return nil }
        let stop = session.levelSeriesStop(seriesID)
        var rows: [SpeakerMeasurementLabLevelSeriesStepResult] = []
        var assessed: [MeasurementCore.LevelStepAssessment] = []
        for member in members {
            guard let level = member.excitationLevelDBFS else { continue }
            let captures = session.captures.filter { $0.protocolID == member.id }
            let curve = worstTHD(captures.compactMap(\.levelDistortion))
            let complete = captures.count >= member.request.repeatCount
            var assessment: MeasurementCore.LevelStepAssessment?
            if !curve.frequencyHz.isEmpty {
                if complete, member.id != lowest.id, let compared = compression(of: member, against: lowest, in: session) {
                    assessment = compared
                } else {
                    assessment = try? MeasurementCore.assessLevelStep(
                        levelDBFS: level, thdFrequencyHz: curve.frequencyHz, thdDB: curve.db,
                        deltaFrequencyHz: [], transferDeltaDB: [])
                }
            }
            // A step whose stop came from a failed analysis or the protection gate is never counted as clean.
            let failedHere = stop.map { $0.protocolID == member.id && ($0.reason == .analysisFailed || $0.reason == .protectionCeiling) } ?? false
            if var counted = assessment, !captures.isEmpty, stop.map({ level <= $0.levelDBFS + 1e-9 }) ?? true {
                if failedHere { counted.stoppedForTHD = true }
                if complete || stop?.protocolID == member.id { assessed.append(counted) }
            }
            rows.append(SpeakerMeasurementLabLevelSeriesStepResult(
                protocolID: member.id, levelDBFS: level, captureCount: captures.count,
                repeatCount: member.request.repeatCount, assessment: assessment,
                thdFrequencyHz: curve.frequencyHz, thdPercent: curve.db.map { 100 * n60_measure_db_to_gain($0) },
                multitone: captures.first(where: { $0.repeatIndex == 0 })?.levelDistortion.flatMap {
                    $0.multitoneFrequencyHz == nil ? nil : $0
                },
                imd: captures.compactMap { $0.levelDistortion?.imd }.max { $0.totalPercent < $1.totalPercent },
                dfd: captures.compactMap { $0.levelDistortion?.dfd }.max { $0.totalPercent < $1.totalPercent },
                smpteNotMeasurable: captures.contains { $0.levelDistortion?.smpteNotMeasurable == true },
                closed: session.isClosedByLevelSeriesStop(member),
                sharedClockReference: captures.contains { $0.sharedClockReference != nil }))
        }
        var verdict = assessed.isEmpty ? nil : try? MeasurementCore.levelVerdict(assessed)
        if stop?.reason == .protectionCeiling, var refused = verdict {
            // The refused step never ran: the clean level is the top step that did, unless that one stopped too.
            refused.reachedCap = false
            verdict = refused
        }
        let finished = stop != nil || members.allSatisfy { member in
            session.captures.filter { $0.protocolID == member.id }.count >= member.request.repeatCount
        }
        return SpeakerMeasurementLabLevelSeriesReport(
            seriesID: seriesID, source: source, steps: rows, stop: stop, verdict: verdict, finished: finished,
            perDriver: lowest.acousticSource == nil)
    }

    /// THD plus compression of `step` against `lowest`, through the existing two-level comparison. nil when either
    /// step's THD is missing or the comparison refuses the pair (unqualified evidence, mismatched geometry or grid).
    private func compression(
        of step: SpeakerMeasurementLabProtocol, against lowest: SpeakerMeasurementLabProtocol,
        in session: SpeakerMeasurementLabSession
    ) -> MeasurementCore.LevelStepAssessment? {
        guard let level = step.excitationLevelDBFS else { return nil }
        let curve = worstTHD(session.captures.filter { $0.protocolID == step.id }.compactMap(\.levelDistortion))
        guard !curve.frequencyHz.isEmpty,
              let report = try? comparison.analyze(
                  session: comparisonView(of: session), firstProtocolID: lowest.id, secondProtocolID: step.id,
                  options: SpeakerMeasurementLabLevelSeriesPolicy.compressionOptions) else { return nil }
        return try? MeasurementCore.assessLevelStep(
            levelDBFS: level, thdFrequencyHz: curve.frequencyHz, thdDB: curve.db,
            deltaFrequencyHz: report.frequenciesHz, transferDeltaDB: report.normalizedTransferDeltaDB)
    }

    /// The comparison validates the whole session; series stops are only bookkeeping for it, so it sees none.
    private func comparisonView(of session: SpeakerMeasurementLabSession) -> SpeakerMeasurementLabSession {
        var view = session
        view.levelSeriesStops = nil
        return view
    }

    /// Per frequency, the worst THD over the step's captures (captures on another grid are skipped).
    private func worstTHD(_ results: [SpeakerMeasurementLabLevelDistortion]) -> (frequencyHz: [Double], db: [Double]) {
        guard let first = results.first(where: { !$0.thdFrequencyHz.isEmpty }) else { return ([], []) }
        var worst = first.thdDB
        for other in results where other.thdFrequencyHz == first.thdFrequencyHz {
            for index in worst.indices { worst[index] = max(worst[index], other.thdDB[index]) }
        }
        return (first.thdFrequencyHz, worst)
    }
}

/// The protection ceiling a Lab step must stay under, and the user-accepted offer of a clean level as a ceiling.
enum SpeakerMeasurementLabLevelSeriesProtection {
    /// The output lane `source` plays through, from `AudioIOEngine.outputProtectionLanes`.
    static func lane(
        for source: MultichannelCalibrationSource, lanes: [AudioIOEngine.OutputProtectionLane]
    ) -> AudioIOEngine.OutputProtectionLane? {
        if let named = lanes.first(where: { $0.label == source.displayName && $0.isSub == source.isSubwoofer }) {
            return named
        }
        // A plain stereo session names its two lanes "Left" and "Right".
        switch source {
        case .speaker(.frontLeft): return lanes.first { $0.label == "Left" && !$0.isSub }
        case .speaker(.frontRight): return lanes.first { $0.label == "Right" && !$0.isSub }
        default: return nil
        }
    }

    /// The lowest active ceiling for `source`: the hard limit, the program limiter when on, and the output's own ceiling
    /// when it applies (a sub lane, or a program lane with "Independent per output"; lane ceilings act while the program
    /// limiter is on, E9 G19).
    static func ceilingDBFS(
        for source: MultichannelCalibrationSource, dynamics: DynamicsConfiguration,
        lanes: [AudioIOEngine.OutputProtectionLane]
    ) -> Double {
        var ceiling = Double(UnifiedGraphOutputProtection.hardLimitCeilingDB)
        guard dynamics.limiter.enabled else { return ceiling }
        ceiling = min(ceiling, dynamics.limiter.ceilingDB)
        if let settings = dynamics.outputProtection, let lane = lane(for: source, lanes: lanes),
           lane.isSub || settings.independent {
            let own = settings.lane(lane.index)
            if own.enabled, let laneCeiling = own.ceilingDB { ceiling = min(ceiling, laneCeiling) }
        }
        return ceiling
    }

    /// The stop to record instead of playing `step` when its peak level is above the ceiling; nil when it may play.
    static func refusal(
        for step: SpeakerMeasurementLabProtocol, dynamics: DynamicsConfiguration,
        lanes: [AudioIOEngine.OutputProtectionLane]
    ) -> SpeakerMeasurementLabLevelSeriesStop? {
        guard let seriesID = step.levelSeriesID, let level = step.excitationLevelDBFS,
              let source = step.acousticSource else { return nil }
        guard level > ceilingDBFS(for: source, dynamics: dynamics, lanes: lanes) + 1e-9 else { return nil }
        return SpeakerMeasurementLabLevelSeriesStop(
            seriesID: seriesID, protocolID: step.id, levelDBFS: level, reason: .protectionCeiling)
    }

    /// E11 S12b (G6): whether `report`'s stop is a protection-ceiling stop the current protection settings no longer
    /// refuse, so the series can continue from that step. A THD or compression stop is a measured result and never clears.
    static func canClearStop(
        _ report: SpeakerMeasurementLabLevelSeriesReport, in session: SpeakerMeasurementLabSession,
        dynamics: DynamicsConfiguration, lanes: [AudioIOEngine.OutputProtectionLane]
    ) -> Bool {
        guard let stop = report.stop, stop.reason == .protectionCeiling,
              let step = session.protocols.first(where: { $0.id == stop.protocolID }) else { return false }
        return refusal(for: step, dynamics: dynamics, lanes: lanes) == nil
    }

    struct Offer: Equatable, Sendable {
        var laneIndex: Int
        var laneLabel: String
        var ceilingDB: Double
        /// Lane ceilings act only while the program limiter is on (E9 G19); the dialog says so, nothing turns it on.
        var needsLimiter: Bool
        /// Setting a program lane's own ceiling turns on "Independent per output".
        var turnsOnIndependent: Bool

        /// The configuration with the offer accepted. Only the lane's ceiling (and Independent for a program lane) changes.
        func applied(to dynamics: DynamicsConfiguration) -> DynamicsConfiguration {
            var updated = dynamics
            var settings = updated.outputProtection ?? OutputProtectionSettings()
            var lane = settings.lane(laneIndex)
            lane.enabled = true
            lane.ceilingDB = ceilingDB
            settings.set(lane, at: laneIndex)
            if turnsOnIndependent { settings.independent = true }
            updated.outputProtection = settings
            return updated
        }
    }

    /// The offer of `report`'s clean level as `source`'s output ceiling, or nil when there is no clean level, the output
    /// has no protection lane, the level is outside the ceiling range, or the output's ceiling is already that low.
    static func offer(
        for report: SpeakerMeasurementLabLevelSeriesReport, dynamics: DynamicsConfiguration,
        lanes: [AudioIOEngine.OutputProtectionLane]
    ) -> Offer? {
        guard !report.perDriver, let clean = report.cleanLevelDBFS,
              let lane = lane(for: report.source, lanes: lanes),
              OutputProtectionSettings.ceilingRangeDB.contains(clean) else { return nil }
        let settings = dynamics.outputProtection ?? OutputProtectionSettings()
        let own = settings.lane(lane.index)
        if own.enabled, let current = own.ceilingDB, current <= clean + 1e-9 { return nil }
        return Offer(
            laneIndex: lane.index, laneLabel: lane.label, ceilingDB: clean,
            needsLimiter: !dynamics.limiter.enabled,
            turnsOnIndependent: !lane.isSub && !settings.independent)
    }
}

private extension MultichannelCalibrationSource {
    var isSubwoofer: Bool {
        if case .subwoofer = self { return true }
        return false
    }
}
