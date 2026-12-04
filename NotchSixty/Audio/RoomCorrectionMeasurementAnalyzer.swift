import Accelerate
import Foundation

struct RoomCorrectionMeasurementAnalysis: Equatable, Sendable {
    var sampleRate: Double
    var left: RoomCorrectionChannelMeasurement
    var right: RoomCorrectionChannelMeasurement
}

enum RoomCorrectionMeasurementAnalysisError: Error, Equatable, LocalizedError {
    case invalidSampleRate(Double)
    case captureLength(pass: RoomCorrectionMeasurementPass, expected: Int, actual: Int)
    case nonFiniteCapture(pass: RoomCorrectionMeasurementPass)
    case invalidSweep
    case transformTooLarge(required: Int)
    case transformSetupFailed(Int)
    case unusableExcitation
    case directArrivalNotFound(pass: RoomCorrectionMeasurementPass)
    case invalidMicrophoneCalibration
    case tooMuchNoise(rejected: Int, total: Int)

    var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let sampleRate):
            return "Room measurement analysis sample rate \(sampleRate) Hz is invalid."
        case .captureLength(let pass, let expected, let actual):
            return "Room measurement \(pass.rawValue) capture contains \(actual) frames; \(expected) were expected."
        case .nonFiniteCapture(let pass):
            return "Room measurement \(pass.rawValue) capture contains non-finite samples."
        case .invalidSweep:
            return "Room measurement sweep data is invalid or incomplete."
        case .transformTooLarge(let required):
            return "Room measurement analysis requires an unsupported FFT size for \(required) frames."
        case .transformSetupFailed(let size):
            return "Room measurement analysis could not create an Accelerate transform of \(size) frames."
        case .unusableExcitation:
            return "Room measurement excitation does not contain enough spectral energy for deconvolution."
        case .directArrivalNotFound(let pass):
            return "Room measurement \(pass.rawValue) response does not contain a reliable direct arrival."
        case .invalidMicrophoneCalibration:
            return "The selected microphone calibration curve is invalid."
        case .tooMuchNoise(let rejected, let total):
            return "Too much noise: \(rejected) of \(total) repeats rejected; measure again."
        }
    }
}

/// Offline analysis for one paired room-measurement capture. Nothing in this
/// type runs on the Core Audio callback. It uses regularized frequency-domain
/// deconvolution of the exact ESS program that produced the capture, derives a
/// time-domain impulse response, removes bulk acoustic delay from reported
/// transfer-function phase, and emits the persistence models used by the room
/// correction project.
struct RoomCorrectionMeasurementAnalyzer: Sendable {
    static let responsePointCount = 512
    static let maximumTransformSize = 8_388_608
    static let regularizationPowerRatio: Float = 1.0e-10
    static let directArrivalThresholdRatio: Float = 0.10
    static let lowSNRWarningDB = 20.0
    /// The core's default repeat-rejection coherence threshold (`n60_measure_average_defaults`).
    static let minimumRepeatCoherence = 0.9
    /// Impulse-response analysis window around the direct arrival (REW-style
    /// room window). The left side keeps the onset while excluding log-sweep
    /// harmonic-distortion impulses, which deconvolve to negative time and wrap
    /// to the end of the circular IR. The right side keeps the room's modal
    /// decay and excludes the late noise tail.
    static let leftWindowSeconds = 0.010
    static let rightWindowSeconds = 0.500
    /// Fraction of the right window given to its half-Hann taper.
    static let rightWindowTaperFraction = 0.25

    /// E21 S5: run arrival search, window and response grid in libn60core instead of Swift and vDSP. Resolved from
    /// `e21.core-designers` when the analyzer is made; parity tests set it explicitly.
    var useCoreMaths = FeatureFlags.isEnabledProcessWide(.coreDesigners)

    func analyze(
        capture: RoomCorrectionCalibrationCapture,
        plan: RoomCorrectionMeasurementPlan,
        microphoneCalibration: RoomCorrectionMicrophoneCalibration? = nil,
        capturedAt: Date = Date()
    ) throws -> RoomCorrectionMeasurementAnalysis {
        let sampleRate = plan.program.sampleRate
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSampleRate(sampleRate)
        }
        try validateProgram(plan.program)
        try validateCalibration(microphoneCalibration)

        let left = try analyzeChannel(
            rawCapture: capture.left,
            pass: .left,
            expectedFrameCount: plan.leftPass.captureFrameCount,
            program: plan.program,
            calibration: microphoneCalibration,
            capturedAt: capturedAt
        )
        let right = try analyzeChannel(
            rawCapture: capture.right,
            pass: .right,
            expectedFrameCount: plan.rightPass.captureFrameCount,
            program: plan.program,
            calibration: microphoneCalibration,
            capturedAt: capturedAt
        )
        return RoomCorrectionMeasurementAnalysis(
            sampleRate: sampleRate,
            left: left,
            right: right
        )
    }

    func analyzeSingleChannel(
        rawCapture: [Float],
        program: RoomCorrectionSweepProgram,
        microphoneCalibration: RoomCorrectionMicrophoneCalibration? = nil,
        repeatArrivals: [Double]? = nil,
        capturedAt: Date = Date()
    ) throws -> RoomCorrectionChannelMeasurement {
        guard program.sampleRate.isFinite, program.sampleRate > 0 else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSampleRate(program.sampleRate)
        }
        try validateProgram(program)
        try validateCalibration(microphoneCalibration)
        return try analyzeChannel(
            rawCapture: rawCapture,
            pass: .left,
            expectedFrameCount: program.captureFrameCount,
            program: program,
            calibration: microphoneCalibration,
            capturedAt: capturedAt,
            repeatArrivals: repeatArrivals
        )
    }

    /// E24 S5b1: the per-repeat direct-arrival frames of one capture (nil for a single sweep). A multi-microphone pass
    /// computes them on its primary seat and hands them to every seat's analysis, so the seats stay on one timeline.
    func repeatArrivals(rawCapture: [Float], program: RoomCorrectionSweepProgram) throws -> [Double]? {
        guard program.repeatCount > 1 else { return nil }
        try validateProgram(program)
        let start = program.leadInFrames
        guard rawCapture.count == program.captureFrameCount, start < rawCapture.count else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSweep
        }
        return try segmentsAndArrivals(observed: Array(rawCapture[start...]), program: program, pass: .left).arrivals
    }

    private func analyzeChannel(
        rawCapture: [Float],
        pass: RoomCorrectionMeasurementPass,
        expectedFrameCount: Int,
        program: RoomCorrectionSweepProgram,
        calibration: RoomCorrectionMicrophoneCalibration?,
        capturedAt: Date,
        repeatArrivals: [Double]? = nil
    ) throws -> RoomCorrectionChannelMeasurement {
        guard rawCapture.count == expectedFrameCount else {
            throw RoomCorrectionMeasurementAnalysisError.captureLength(
                pass: pass,
                expected: expectedFrameCount,
                actual: rawCapture.count
            )
        }
        guard rawCapture.allSatisfy(\.isFinite) else {
            throw RoomCorrectionMeasurementAnalysisError.nonFiniteCapture(pass: pass)
        }

        let sweepStart = program.leadInFrames
        let sweepEnd = sweepStart + program.sweepSamples.count
        guard sweepStart >= 0,
              sweepEnd <= rawCapture.count,
              sweepStart < rawCapture.count else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSweep
        }

        // Lead-in is excluded from the transfer estimate but retained in rawCapture
        // so it can provide an environmental/electrical noise-floor estimate.
        var observed = Array(rawCapture[sweepStart...])
        guard observed.count >= program.sweepSamples.count else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSweep
        }
        let single = program.singleSweep
        var repeatSummary: RepeatSummary?
        if program.repeatCount > 1 {
            let averaged = try averageRepeats(
                observed: observed, program: program, pass: pass, sharedArrivals: repeatArrivals)
            observed = averaged.samples
            repeatSummary = averaged.summary
        }
        var excitation = [Float](repeating: 0, count: observed.count)
        for index in single.indices {
            excitation[index] = single[index]
        }

        let transformSize = try Self.transformSize(requiredFrames: observed.count)
        // Regularised division in the portable core (double precision), returning the full circular response.
        let fullImpulse = try MeasurementCore.deconvolve(
            excitation: excitation,
            observed: observed,
            regularizationRatio: Double(Self.regularizationPowerRatio)
        )
        let arrivalFrame: Int
        let response: RoomCorrectionFrequencyResponse
        if useCoreMaths {
            guard let arrival = try MeasurementCore.directArrival(
                impulse: fullImpulse, sampleRate: program.sampleRate, tailFrames: program.tailFrames) else {
                throw RoomCorrectionMeasurementAnalysisError.directArrivalNotFound(pass: pass)
            }
            arrivalFrame = arrival
            response = try makeCoreFrequencyResponse(
                windowed: MeasurementCore.windowedImpulse(
                    fullImpulse, arrivalFrame: arrival, sampleRate: program.sampleRate),
                sampleRate: program.sampleRate, settings: program.settings,
                arrivalFrame: arrival, calibration: calibration)
        } else {
            let dft = try RoomCorrectionDFT(size: transformSize)
            arrivalFrame = try directArrivalFrame(
                impulse: fullImpulse,
                sampleRate: program.sampleRate,
                tailFrames: program.tailFrames,
                pass: pass
            )
            let windowed = dft.forward(
                Self.windowedImpulse(
                    fullImpulse,
                    arrivalFrame: arrivalFrame,
                    sampleRate: program.sampleRate
                )
            )
            response = try makeFrequencyResponse(
                transferReal: windowed.real,
                transferImaginary: windowed.imaginary,
                transformSize: transformSize,
                sampleRate: program.sampleRate,
                settings: program.settings,
                directArrivalFrame: arrivalFrame,
                calibration: calibration
            )
        }

        let impulseFrameCount = min(
            fullImpulse.count / 2,
            max(
                arrivalFrame + program.tailFrames,
                Int((program.sampleRate * 0.5).rounded())
            )
        )
        let impulseResponse = Array(fullImpulse.prefix(max(1, impulseFrameCount)))
        var quality = makeQuality(
            rawCapture: rawCapture,
            program: program,
            arrivalFrame: arrivalFrame
        )
        if let repeatSummary {
            quality.repeatCount = program.repeatCount
            quality.rejectedRepeats = repeatSummary.rejected
            quality.rejectedRepeatReasons = repeatSummary.reasons
            quality.driftPPM = repeatSummary.driftPPM
            if repeatSummary.driftWarning {
                quality.warnings.append(String(
                    format: "Clock drift of %.0f ppm between repeats; the average may smear high frequencies.",
                    repeatSummary.driftPPM))
            }
        }

        return RoomCorrectionChannelMeasurement(
            capturedAt: capturedAt,
            rawCapture: rawCapture,
            impulseResponse: impulseResponse,
            transferFunction: response,
            quality: quality
        )
    }

    /// Circularly windowed copy of the deconvolved impulse response: half-Hann
    /// rise over the left window, flat, then a half-Hann fall over the last
    /// `rightWindowTaperFraction` of the right window. Samples outside are zero.
    static func windowedImpulse(
        _ impulse: [Float],
        arrivalFrame: Int,
        sampleRate: Double
    ) -> [Float] {
        let count = impulse.count
        guard count > 0, sampleRate.isFinite, sampleRate > 0 else { return impulse }
        let left = max(1, min(Int((leftWindowSeconds * sampleRate).rounded()), count / 4))
        let right = max(2, min(Int((rightWindowSeconds * sampleRate).rounded()), count / 2))
        let taper = max(1, Int((Double(right) * rightWindowTaperFraction).rounded()))
        let flatEnd = right - taper
        var result = [Float](repeating: 0, count: count)
        for offset in -left..<right {
            let weight: Double
            if offset < 0 {
                weight = 0.5 - 0.5 * cos(Double.pi * Double(offset + left) / Double(left))
            } else if offset < flatEnd {
                weight = 1
            } else {
                weight = 0.5 + 0.5 * cos(Double.pi * Double(offset - flatEnd) / Double(taper))
            }
            let index = ((arrivalFrame + offset) % count + count) % count
            result[index] = impulse[index] * Float(weight)
        }
        return result
    }

    struct RepeatSummary: Equatable {
        var rejected: [Int]
        var reasons: [String]
        var driftPPM: Double
        var driftWarning: Bool
    }

    /// Splits the observed train into its repeat periods and finds each repeat's direct arrival, with a repeat whose
    /// arrival strays more than a millisecond from the median moved onto the median (corrupted, not shifted: coherence
    /// rejects it). All repeats share one device clock.
    private func segmentsAndArrivals(
        observed: [Float],
        program: RoomCorrectionSweepProgram,
        pass: RoomCorrectionMeasurementPass,
        skipArrivals: Bool = false
    ) throws -> (segments: [[Float]], arrivals: [Double]) {
        let count = program.repeatCount
        let period = program.repeatPeriodFrames
        let single = program.singleSweep
        // E24 S13c (G9): a routed way's analysis program extends the last tail by the render's flush frames, so the
        // observed train may run past `count` whole periods; each repeat is still one period from its own start.
        guard period >= single.count, program.tailFrames >= period - single.count,
              observed.count == (count - 1) * period + single.count + program.tailFrames else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSweep
        }
        var excitation = [Float](repeating: 0, count: period)
        for index in single.indices { excitation[index] = single[index] }
        var segments: [[Float]] = []
        var arrivals: [Double] = []
        for r in 0..<count {
            let segment = Array(observed[(r * period)..<((r + 1) * period)])
            segments.append(segment)
            if skipArrivals { continue }
            let response = try MeasurementCore.deconvolve(
                excitation: excitation, observed: segment,
                regularizationRatio: Double(Self.regularizationPowerRatio))
            arrivals.append(Double(
                (try? directArrivalFrame(
                    impulse: response, sampleRate: program.sampleRate,
                    tailFrames: program.tailFrames, pass: pass)) ?? -1))
        }
        if skipArrivals { return (segments, []) }
        let valid = arrivals.filter { $0 >= 0 }.sorted()
        guard !valid.isEmpty else {
            throw RoomCorrectionMeasurementAnalysisError.directArrivalNotFound(pass: pass)
        }
        let median = valid[valid.count / 2]
        let tolerance = program.sampleRate * 0.001
        arrivals = arrivals.map { $0 >= 0 && abs($0 - median) <= tolerance ? $0 : median }
        // E24 S13c (G9): the onset of a band-limited response (a routed way's passband sweep) wanders by tens of frames
        // between repeats, which misaligns them before the coherence check. The repeats share one clock and one
        // excitation, so each repeat's shift against the first comes from correlating whole periods; a shift beyond the
        // tolerance, or a failed correlation, keeps the onset reading above.
        let base = arrivals[0]
        for r in 1..<count {
            if let shift = Self.periodShift(of: segments[r], against: segments[0], sampleRate: program.sampleRate),
               abs(shift) <= tolerance {
                arrivals[r] = base + shift
            }
        }
        return (segments, arrivals)
    }

    /// Sub-sample shift (frames, later is positive) of one repeat period against another: the reference period, less
    /// a margin at each end, is the correlation template. Nil when the correlation finds no clear peak.
    static func periodShift(of segment: [Float], against reference: [Float], sampleRate: Double) -> Double? {
        let margin = max(8, Int((sampleRate * 0.002).rounded(.up)))
        guard segment.count == reference.count, reference.count > 4 * margin else { return nil }
        let template = Array(reference[margin..<(reference.count - margin)])
        guard let arrival = try? MeasurementCore.findArrival(
            template: template, in: segment, sampleRate: sampleRate, minimumPeakDB: 0) else { return nil }
        return arrival.frames - Double(margin)
    }

    /// Splits the observed train into its repeat periods, aligns them on each repeat's own direct
    /// arrival and averages the accepted ones (design note 9). The result has the same length as one
    /// period, so the rest of the analysis runs on it exactly as it does for a single sweep.
    private func averageRepeats(
        observed: [Float],
        program: RoomCorrectionSweepProgram,
        pass: RoomCorrectionMeasurementPass,
        sharedArrivals: [Double]? = nil
    ) throws -> (samples: [Float], summary: RepeatSummary) {
        let count = program.repeatCount
        let period = program.repeatPeriodFrames
        let computed = try segmentsAndArrivals(
            observed: observed, program: program, pass: pass, skipArrivals: sharedArrivals != nil)
        let segments = computed.segments
        var arrivals = computed.arrivals
        if let sharedArrivals {
            guard sharedArrivals.count == count else { throw RoomCorrectionMeasurementAnalysisError.invalidSweep }
            arrivals = sharedArrivals
        }
        let result: MeasurementCore.AverageResult
        do {
            result = try MeasurementCore.averageRepeats(
                segments, arrivals: arrivals, sampleRate: program.sampleRate, repeatPeriodFrames: period)
        } catch {
            throw RoomCorrectionMeasurementAnalysisError.tooMuchNoise(rejected: count, total: count)
        }
        if count >= 3, result.acceptedCount < 2 {
            throw RoomCorrectionMeasurementAnalysisError.tooMuchNoise(
                rejected: result.rejectedRepeats.count, total: count)
        }
        let reasons = result.rejectedRepeats.map { index in
            index < result.coherence.count && result.coherence[index] < Self.minimumRepeatCoherence
                ? "low coherence" : "level differs from the other repeats"
        }
        return (result.samples, RepeatSummary(
            rejected: result.rejectedRepeats, reasons: reasons,
            driftPPM: result.driftPPM, driftWarning: result.driftWarning))
    }

    private func validateProgram(_ program: RoomCorrectionSweepProgram) throws {
        guard program.sampleRate.isFinite,
              program.sampleRate > 0,
              !program.sweepSamples.isEmpty,
              program.sweepSamples.allSatisfy(\.isFinite),
              program.leadInFrames >= 0,
              program.tailFrames >= 0,
              program.settings.sampleRate.isFinite,
              abs(program.settings.sampleRate - program.sampleRate) < 0.5 else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSweep
        }
    }

    private func validateCalibration(_ calibration: RoomCorrectionMicrophoneCalibration?) throws {
        guard let calibration else { return }
        guard calibration.schemaVersion == RoomCorrectionMicrophoneCalibration.currentSchemaVersion,
              calibration.points.count >= 2 else {
            throw RoomCorrectionMeasurementAnalysisError.invalidMicrophoneCalibration
        }
        var previousFrequency = 0.0
        for point in calibration.points {
            guard point.frequencyHz.isFinite,
                  point.frequencyHz > previousFrequency,
                  point.gainDB.isFinite else {
                throw RoomCorrectionMeasurementAnalysisError.invalidMicrophoneCalibration
            }
            previousFrequency = point.frequencyHz
        }
    }

    private func directArrivalFrame(
        impulse: [Float],
        sampleRate: Double,
        tailFrames: Int,
        pass: RoomCorrectionMeasurementPass
    ) throws -> Int {
        let minimumSearch = Int((sampleRate * 0.25).rounded())
        let searchCount = min(
            impulse.count / 2,
            max(tailFrames, minimumSearch, 1)
        )
        guard searchCount > 0 else {
            throw RoomCorrectionMeasurementAnalysisError.directArrivalNotFound(pass: pass)
        }

        var peak: Float = 0
        var globalPeakIndex = 0
        for index in 0..<searchCount {
            let magnitude = abs(impulse[index])
            if magnitude > peak {
                peak = magnitude
                globalPeakIndex = index
            }
        }
        guard peak.isFinite, peak > 1.0e-8 else {
            throw RoomCorrectionMeasurementAnalysisError.directArrivalNotFound(pass: pass)
        }

        // Prefer the earliest credible onset rather than a later reflection that
        // happens to be the largest peak. The short local-peak search rejects a
        // single threshold-crossing sample while keeping the direct wavefront.
        let threshold = peak * Self.directArrivalThresholdRatio
        let onset = (0..<searchCount).first { abs(impulse[$0]) >= threshold }
            ?? globalPeakIndex
        let localPeakSpan = max(1, Int((sampleRate * 0.003).rounded()))
        let localEnd = min(searchCount, onset + localPeakSpan)
        var arrival = onset
        var arrivalMagnitude = abs(impulse[onset])
        if onset + 1 < localEnd {
            for index in (onset + 1)..<localEnd {
                let magnitude = abs(impulse[index])
                if magnitude > arrivalMagnitude {
                    arrivalMagnitude = magnitude
                    arrival = index
                }
            }
        }
        return arrival
    }

    /// The core's log-grid response, plus the microphone calibration (a Swift-side lookup added to the magnitude).
    private func makeCoreFrequencyResponse(
        windowed: [Float],
        sampleRate: Double,
        settings: RoomCorrectionSweepSettings,
        arrivalFrame: Int,
        calibration: RoomCorrectionMicrophoneCalibration?
    ) throws -> RoomCorrectionFrequencyResponse {
        var grid = try MeasurementCore.responseGrid(
            windowed: windowed, sampleRate: sampleRate,
            startHz: settings.startFrequencyHz, endHz: settings.endFrequencyHz,
            pointCount: Self.responsePointCount, arrivalFrames: arrivalFrame)
        if let calibration {
            for index in grid.frequenciesHz.indices {
                do {
                    grid.magnitudeDB[index] += try calibration.gainDB(at: grid.frequenciesHz[index])
                } catch {
                    throw RoomCorrectionMeasurementAnalysisError.invalidMicrophoneCalibration
                }
            }
        }
        return RoomCorrectionFrequencyResponse(
            frequenciesHz: grid.frequenciesHz, magnitudeDB: grid.magnitudeDB, phaseRadians: grid.phaseRadians)
    }

    private func makeFrequencyResponse(
        transferReal: [Float],
        transferImaginary: [Float],
        transformSize: Int,
        sampleRate: Double,
        settings: RoomCorrectionSweepSettings,
        directArrivalFrame: Int,
        calibration: RoomCorrectionMicrophoneCalibration?
    ) throws -> RoomCorrectionFrequencyResponse {
        let nyquist = sampleRate * 0.5
        let minimumFrequency = max(
            settings.startFrequencyHz,
            sampleRate / Double(transformSize)
        )
        let maximumFrequency = min(
            settings.endFrequencyHz,
            nyquist * 0.98
        )
        guard minimumFrequency.isFinite,
              maximumFrequency.isFinite,
              minimumFrequency > 0,
              maximumFrequency > minimumFrequency else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSweep
        }

        let pointCount = Self.responsePointCount
        let ratio = maximumFrequency / minimumFrequency
        var frequencies = [Double](repeating: 0, count: pointCount)
        var magnitudes = [Double](repeating: 0, count: pointCount)
        var wrappedPhases = [Double](repeating: 0, count: pointCount)

        // Each point represents the band between its geometric neighbours.
        // Average power over every FFT bin in that band instead of sampling a
        // single bin, which aliases comb filtering and noise at high frequency.
        let halfStep = sqrt(pow(ratio, 1.0 / Double(pointCount - 1)))
        let binsPerHz = Double(transformSize) / sampleRate
        let nyquistBin = transformSize / 2
        for point in 0..<pointCount {
            let fraction = Double(point) / Double(pointCount - 1)
            let frequency = minimumFrequency * pow(ratio, fraction)
            let binPosition = frequency * binsPerHz
            let bin = min(
                nyquistBin,
                max(1, Int(binPosition.rounded()))
            )
            let lowerBin = max(1, Int(ceil(frequency / halfStep * binsPerHz)))
            let upperBin = min(nyquistBin, Int(floor(frequency * halfStep * binsPerHz)))
            var magnitude: Double
            if upperBin > lowerBin {
                var power = 0.0
                for index in lowerBin...upperBin {
                    let re = Double(transferReal[index])
                    let im = Double(transferImaginary[index])
                    power += re * re + im * im
                }
                magnitude = sqrt(power / Double(upperBin - lowerBin + 1))
            } else {
                magnitude = hypot(Double(transferReal[bin]), Double(transferImaginary[bin]))
            }
            let real = Double(transferReal[bin])
            let imaginary = Double(transferImaginary[bin])
            if !magnitude.isFinite { magnitude = 0 }
            var magnitudeDB = 20.0 * log10(max(magnitude, 1.0e-12))
            if let calibration {
                do {
                    // Calibration points are stored as correction gain, so they
                    // are added to the measured transfer magnitude.
                    magnitudeDB += try calibration.gainDB(at: frequency)
                } catch {
                    throw RoomCorrectionMeasurementAnalysisError.invalidMicrophoneCalibration
                }
            }

            // Remove only bulk propagation/device delay. Acoustic phase relative
            // to the direct arrival remains available for later mixed-phase design.
            let delayCorrection = 2.0 * Double.pi
                * Double(bin) * Double(directArrivalFrame) / Double(transformSize)
            let phase = Self.wrapPhase(atan2(imaginary, real) + delayCorrection)

            frequencies[point] = frequency
            magnitudes[point] = magnitudeDB
            wrappedPhases[point] = phase
        }

        return RoomCorrectionFrequencyResponse(
            frequenciesHz: frequencies,
            magnitudeDB: magnitudes,
            phaseRadians: Self.unwrapPhases(wrappedPhases)
        )
    }

    private func makeQuality(
        rawCapture: [Float],
        program: RoomCorrectionSweepProgram,
        arrivalFrame: Int
    ) -> RoomCorrectionMeasurementQuality {
        let playbackPeak = Self.peakDBFS(program.sweepSamples)
        let capturePeak = Self.peakDBFS(rawCapture)
        let clipped = rawCapture.contains { abs($0) >= 0.999 }

        let leadCount = min(program.leadInFrames, rawCapture.count)
        let noiseRMS = leadCount > 0
            ? Self.rms(Array(rawCapture.prefix(leadCount)))
            : nil
        let sweepStart = min(program.leadInFrames, rawCapture.count)
        let sweepEnd = min(sweepStart + program.singleSweep.count, rawCapture.count)
        let signalRMS = sweepStart < sweepEnd
            ? Self.rms(Array(rawCapture[sweepStart..<sweepEnd]))
            : nil

        let noiseFloor = noiseRMS.flatMap(Self.amplitudeDBFS)
        let signalLevel = signalRMS.flatMap(Self.amplitudeDBFS)
        let snr: Double? = if let signalLevel, let noiseFloor {
            signalLevel - noiseFloor
        } else {
            nil
        }

        var warnings: [String] = []
        if clipped {
            warnings.append("Capture reached digital full scale; lower sweep level or microphone gain and measure again.")
        }
        if let snr, snr < Self.lowSNRWarningDB {
            warnings.append("Estimated measurement SNR is below \(Int(Self.lowSNRWarningDB)) dB.")
        }
        if leadCount == 0 {
            warnings.append("No lead-in interval was available for a noise-floor estimate.")
        }
        if program.tailFrames > 0,
           arrivalFrame > Int(Double(program.tailFrames) * 0.8) {
            warnings.append("Direct arrival is unusually late in the capture window; verify device synchronization and microphone routing.")
        }

        return RoomCorrectionMeasurementQuality(
            clipped: clipped,
            playbackPeakDBFS: playbackPeak,
            capturePeakDBFS: capturePeak,
            estimatedNoiseFloorDBFS: noiseFloor,
            estimatedSNRDB: snr,
            sweepComplete: true,
            directArrivalSeconds: Double(arrivalFrame) / program.sampleRate,
            usableLowHz: program.settings.startFrequencyHz,
            usableHighHz: min(
                program.settings.endFrequencyHz,
                program.sampleRate * 0.5 * 0.98
            ),
            warnings: warnings
        )
    }

    private static func transformSize(requiredFrames: Int) throws -> Int {
        guard requiredFrames > 1 else {
            throw RoomCorrectionMeasurementAnalysisError.invalidSweep
        }
        var size = 1
        while size < requiredFrames {
            guard size <= Self.maximumTransformSize / 2 else {
                throw RoomCorrectionMeasurementAnalysisError.transformTooLarge(required: requiredFrames)
            }
            size <<= 1
        }
        guard size <= Self.maximumTransformSize else {
            throw RoomCorrectionMeasurementAnalysisError.transformTooLarge(required: requiredFrames)
        }
        return size
    }

    private static func peakDBFS(_ samples: [Float]) -> Double? {
        guard let peak = samples.lazy.map({ abs(Double($0)) }).max(), peak > 0 else { return nil }
        return 20.0 * log10(peak)
    }

    private static func rms(_ samples: [Float]) -> Double? {
        guard !samples.isEmpty else { return nil }
        var sum = 0.0
        for sample in samples {
            let value = Double(sample)
            sum += value * value
        }
        let value = sqrt(sum / Double(samples.count))
        return value.isFinite ? value : nil
    }

    private static func amplitudeDBFS(_ amplitude: Double) -> Double? {
        guard amplitude.isFinite, amplitude > 0 else { return nil }
        return 20.0 * log10(amplitude)
    }

    private static func wrapPhase(_ phase: Double) -> Double {
        var result = phase
        while result > .pi { result -= 2.0 * .pi }
        while result < -.pi { result += 2.0 * .pi }
        return result
    }

    private static func unwrapPhases(_ phases: [Double]) -> [Double] {
        guard !phases.isEmpty else { return [] }
        var result = phases
        for index in 1..<result.count {
            var current = result[index]
            let previous = result[index - 1]
            while current - previous > .pi { current -= 2.0 * .pi }
            while current - previous < -.pi { current += 2.0 * .pi }
            result[index] = current
        }
        return result
    }
}

private struct RoomCorrectionSpectrum {
    var real: [Float]
    var imaginary: [Float]
}

/// Small retained wrapper around Accelerate's out-of-place complex DFT. It is
/// intentionally local to the offline analyzer; realtime DSP never owns or
/// touches these large transform buffers.
private final class RoomCorrectionDFT {
    let size: Int
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    private let zeroImaginary: [Float]

    init(size: Int) throws {
        guard let forward = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD) else {
            throw RoomCorrectionMeasurementAnalysisError.transformSetupFailed(size)
        }
        guard let inverse = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .INVERSE) else {
            vDSP_DFT_DestroySetup(forward)
            throw RoomCorrectionMeasurementAnalysisError.transformSetupFailed(size)
        }
        self.size = size
        forwardSetup = forward
        inverseSetup = inverse
        zeroImaginary = [Float](repeating: 0, count: size)
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    func forward(_ source: [Float]) -> RoomCorrectionSpectrum {
        precondition(source.count <= size)
        var padded = [Float](repeating: 0, count: size)
        for index in source.indices {
            padded[index] = source[index]
        }
        var real = [Float](repeating: 0, count: size)
        var imaginary = [Float](repeating: 0, count: size)

        padded.withUnsafeBufferPointer { inputReal in
            zeroImaginary.withUnsafeBufferPointer { inputImaginary in
                real.withUnsafeMutableBufferPointer { outputReal in
                    imaginary.withUnsafeMutableBufferPointer { outputImaginary in
                        vDSP_DFT_Execute(
                            forwardSetup,
                            inputReal.baseAddress!,
                            inputImaginary.baseAddress!,
                            outputReal.baseAddress!,
                            outputImaginary.baseAddress!
                        )
                    }
                }
            }
        }
        return RoomCorrectionSpectrum(real: real, imaginary: imaginary)
    }

    func inverse(real: [Float], imaginary: [Float]) -> [Float] {
        precondition(real.count == size && imaginary.count == size)
        var outputReal = [Float](repeating: 0, count: size)
        var outputImaginary = [Float](repeating: 0, count: size)

        real.withUnsafeBufferPointer { inputReal in
            imaginary.withUnsafeBufferPointer { inputImaginary in
                outputReal.withUnsafeMutableBufferPointer { resultReal in
                    outputImaginary.withUnsafeMutableBufferPointer { resultImaginary in
                        vDSP_DFT_Execute(
                            inverseSetup,
                            inputReal.baseAddress!,
                            inputImaginary.baseAddress!,
                            resultReal.baseAddress!,
                            resultImaginary.baseAddress!
                        )
                    }
                }
            }
        }

        let scale = 1.0 / Float(size)
        for index in outputReal.indices {
            outputReal[index] *= scale
        }
        return outputReal
    }
}


// MARK: - PR43 advanced acoustic diagnostics

struct RoomCorrectionDiagnosticSeries: Equatable, Sendable {
    var x: [Double]
    var y: [Double]

    init(x: [Double], y: [Double]) {
        self.x = x
        self.y = y
    }
}

struct RoomCorrectionAcousticDiagnostics: Equatable, Sendable {
    var impulse: RoomCorrectionDiagnosticSeries
    var step: RoomCorrectionDiagnosticSeries
    var energyTimeCurveDB: RoomCorrectionDiagnosticSeries
    var energyDecayDB: RoomCorrectionDiagnosticSeries
    var groupDelayMilliseconds: RoomCorrectionDiagnosticSeries?
}

struct RoomCorrectionAcousticDiagnosticsPair: Equatable, Sendable {
    var left: RoomCorrectionAcousticDiagnostics
    var right: RoomCorrectionAcousticDiagnostics
}

enum RoomCorrectionAcousticDiagnosticsError: Error, Equatable, LocalizedError {
    case invalidSampleRate(Double)
    case emptyImpulse
    case nonFiniteImpulse
    case unusableImpulse
    case invalidTransferFunction

    var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let sampleRate):
            return "Acoustic diagnostics sample rate \(sampleRate) Hz is invalid."
        case .emptyImpulse:
            return "Acoustic diagnostics require a non-empty impulse response."
        case .nonFiniteImpulse:
            return "Acoustic diagnostics cannot analyze non-finite impulse samples."
        case .unusableImpulse:
            return "Acoustic diagnostics could not find usable impulse-response energy."
        case .invalidTransferFunction:
            return "Acoustic diagnostics require a finite, strictly increasing frequency grid with matching unwrapped phase data."
        }
    }
}

/// Offline-only derivation of advanced acoustic diagnostics from the PR40
/// measurement products. This analyzer never runs on the realtime audio path.
struct RoomCorrectionAcousticDiagnosticsAnalyzer: Sendable {
    static let displayFloorDB = -120.0
    static let energyTimeSmoothingSeconds = 0.001

    func analyze(
        _ analysis: RoomCorrectionMeasurementAnalysis
    ) throws -> RoomCorrectionAcousticDiagnosticsPair {
        RoomCorrectionAcousticDiagnosticsPair(
            left: try analyze(
                impulseResponse: analysis.left.impulseResponse,
                transferFunction: analysis.left.transferFunction,
                sampleRate: analysis.sampleRate,
                referenceArrivalSeconds: analysis.left.quality.directArrivalSeconds
            ),
            right: try analyze(
                impulseResponse: analysis.right.impulseResponse,
                transferFunction: analysis.right.transferFunction,
                sampleRate: analysis.sampleRate,
                referenceArrivalSeconds: analysis.right.quality.directArrivalSeconds
            )
        )
    }

    func analyze(
        impulseResponse: [Float],
        transferFunction: RoomCorrectionFrequencyResponse?,
        sampleRate: Double,
        referenceArrivalSeconds: Double? = nil
    ) throws -> RoomCorrectionAcousticDiagnostics {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw RoomCorrectionAcousticDiagnosticsError.invalidSampleRate(sampleRate)
        }
        guard !impulseResponse.isEmpty else {
            throw RoomCorrectionAcousticDiagnosticsError.emptyImpulse
        }
        guard impulseResponse.allSatisfy(\.isFinite) else {
            throw RoomCorrectionAcousticDiagnosticsError.nonFiniteImpulse
        }

        let impulse = impulseResponse.map(Double.init)
        let peak = impulse.reduce(0.0) { max($0, abs($1)) }
        let energy = impulse.map { $0 * $0 }
        let totalEnergy = energy.reduce(0, +)
        guard peak.isFinite, peak > 1.0e-12,
              totalEnergy.isFinite, totalEnergy > 1.0e-24 else {
            throw RoomCorrectionAcousticDiagnosticsError.unusableImpulse
        }

        let arrival = (referenceArrivalSeconds?.isFinite == true)
            ? max(referenceArrivalSeconds ?? 0, 0)
            : 0
        let timeMilliseconds = impulse.indices.map {
            (Double($0) / sampleRate - arrival) * 1_000.0
        }
        let normalizedImpulse = impulse.map { $0 / peak }

        var runningStep = 0.0
        var stepValues = [Double]()
        stepValues.reserveCapacity(impulse.count)
        for sample in impulse {
            runningStep += sample
            stepValues.append(runningStep)
        }
        let stepPeak = stepValues.reduce(0.0) { max($0, abs($1)) }
        if stepPeak > 1.0e-12 {
            for index in stepValues.indices {
                stepValues[index] /= stepPeak
            }
        }

        let smoothingFrames = max(
            1,
            Int((sampleRate * Self.energyTimeSmoothingSeconds).rounded())
        )
        var smoothedEnergy = [Double](repeating: 0, count: energy.count)
        var movingEnergy = 0.0
        for index in energy.indices {
            movingEnergy += energy[index]
            if index >= smoothingFrames {
                movingEnergy -= energy[index - smoothingFrames]
            }
            let activeFrames = min(index + 1, smoothingFrames)
            smoothedEnergy[index] = movingEnergy / Double(activeFrames)
        }
        let maximumSmoothedEnergy = smoothedEnergy.max() ?? 0
        guard maximumSmoothedEnergy.isFinite, maximumSmoothedEnergy > 1.0e-24 else {
            throw RoomCorrectionAcousticDiagnosticsError.unusableImpulse
        }
        let etc = smoothedEnergy.map {
            Self.decibels(powerRatio: $0 / maximumSmoothedEnergy)
        }

        var reverseEnergy = [Double](repeating: 0, count: energy.count)
        var accumulated = 0.0
        for index in energy.indices.reversed() {
            accumulated += energy[index]
            reverseEnergy[index] = accumulated
        }
        let edc = reverseEnergy.map {
            Self.decibels(powerRatio: $0 / totalEnergy)
        }

        return RoomCorrectionAcousticDiagnostics(
            impulse: RoomCorrectionDiagnosticSeries(
                x: timeMilliseconds,
                y: normalizedImpulse
            ),
            step: RoomCorrectionDiagnosticSeries(
                x: timeMilliseconds,
                y: stepValues
            ),
            energyTimeCurveDB: RoomCorrectionDiagnosticSeries(
                x: timeMilliseconds,
                y: etc
            ),
            energyDecayDB: RoomCorrectionDiagnosticSeries(
                x: timeMilliseconds,
                y: edc
            ),
            groupDelayMilliseconds: try makeGroupDelay(transferFunction)
        )
    }

    private func makeGroupDelay(
        _ response: RoomCorrectionFrequencyResponse?
    ) throws -> RoomCorrectionDiagnosticSeries? {
        guard let response else { return nil }
        guard let phase = response.phaseRadians else { return nil }
        let frequencies = response.frequenciesHz
        guard frequencies.count >= 2,
              phase.count == frequencies.count,
              frequencies.allSatisfy({ $0.isFinite && $0 > 0 }),
              phase.allSatisfy(\.isFinite) else {
            throw RoomCorrectionAcousticDiagnosticsError.invalidTransferFunction
        }
        for index in frequencies.indices.dropFirst() {
            guard frequencies[index] > frequencies[index - 1] else {
                throw RoomCorrectionAcousticDiagnosticsError.invalidTransferFunction
            }
        }

        var delay = [Double](repeating: 0, count: frequencies.count)
        for index in frequencies.indices {
            let lower = index == frequencies.startIndex ? index : index - 1
            let upper = index == frequencies.index(before: frequencies.endIndex) ? index : index + 1
            let deltaFrequency = frequencies[upper] - frequencies[lower]
            guard deltaFrequency.isFinite, deltaFrequency > 0 else {
                throw RoomCorrectionAcousticDiagnosticsError.invalidTransferFunction
            }
            let deltaPhase = phase[upper] - phase[lower]
            delay[index] = -deltaPhase / (2.0 * Double.pi * deltaFrequency) * 1_000.0
        }
        return RoomCorrectionDiagnosticSeries(x: frequencies, y: delay)
    }

    private static func decibels(powerRatio: Double) -> Double {
        guard powerRatio.isFinite, powerRatio > 0 else { return displayFloorDB }
        return max(displayFloorDB, 10.0 * log10(powerRatio))
    }
}
