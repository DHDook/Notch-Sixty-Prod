import Accelerate
import Foundation

struct ProductionSpectrumBand: Identifiable, Equatable, Sendable {
    let frequencyHz: Double
    let inputDB: Float
    let outputDB: Float
    let inputPeakHoldDB: Float
    let outputPeakHoldDB: Float

    var id: Double { frequencyHz }
}

struct ProductionGoniometerPoint: Equatable, Sendable {
    let x: Float
    let y: Float
}

struct ProductionAnalysisSnapshot: Equatable, Sendable {
    var demandMask: UInt32 = 0
    var sampleRate: Double = 0
    var availableFrames: UInt32 = 0
    var capturedFrames: UInt64 = 0
    var droppedFrames: UInt64 = 0
    var spectrum: [ProductionSpectrumBand] = []
    var phaseCorrelation: Float = 0
    var phaseCorrelationValid = false
    var goniometer: [ProductionGoniometerPoint] = []
    /// BS.1770-4 loudness of the stereo capture (after the fold), nil unless the
    /// loudness demand is held.
    var loudnessInput: LoudnessReadout?
    var loudnessOutput: LoudnessReadout?
    /// E33 S8: PLR, PSR, crest, balance and per-band correlation of the output; nil unless that demand is held.
    var analysisMeters: AnalysisMeterReadout?
    /// E33 S8: 31 third-octave band levels in dBFS (20 Hz...20 kHz); empty unless the RTA demand is held or while filling.
    var rtaBandsDB: [Float] = []
    /// E33 S9: the spectrogram image ring; nil unless that demand is held.
    var spectrogram: SpectrogramSnapshot?
    /// E33 S9: per-channel bit activity of the program input; empty unless that demand is held.
    var bitActivity: [BitActivityChannel] = []
    /// E33 S11 (G72): the role name of each bit-activity channel on a wide or binaural session; empty on a stereo bridge or
    /// when the session has no roles, so the card falls back to the transport's labels.
    var bitChannelNames: [String] = []
    /// E21 S14 part 4 (G85): the capture ring could not allocate its planes at the first demand, so nothing is captured and
    /// every readout stays empty. The views say so instead of showing a ring that never fills.
    var captureUnavailable = false

    static let empty = ProductionAnalysisSnapshot()
}

/// Worker-only demand bits above the bridge's own two. A loudness request also
/// carries the bridge's STEREO bit so the capture ring runs; the worker then
/// drops its stereo views (E28 S2, G7: no bridge change is needed).
enum ProductionAnalysisDemand {
    static let loudness: UInt32 = 1 << 2
    /// One-shot command: clear the loudness measurement, then carry on.
    static let resetLoudness: UInt32 = 1 << 3
    /// E33 S8: PLR and crest, balance and per-band correlation (Levels cards).
    static let analysisMeters: UInt32 = 1 << 4
    /// E33 S8: third-octave RTA bars (Spectrum > RTA).
    static let rta: UInt32 = 1 << 5
    /// One-shot command: clear the analysis meters' maxima and windows.
    static let resetAnalysisMeters: UInt32 = 1 << 6
    /// E33 S9: spectrogram image (Spectrum > Spectrogram); `spectrogramLong` selects the 60 s window over 10 s.
    static let spectrogram: UInt32 = 1 << 7
    static let spectrogramLong: UInt32 = 1 << 8
    /// E33 S9: bit activity of the program input (Levels card).
    static let bitActivity: UInt32 = 1 << 9
    /// One-shot command: clear the bit-activity record.
    static let resetBitActivity: UInt32 = 1 << 10
    static let workerBits: UInt32 = loudness | resetLoudness | analysisMeters | rta | resetAnalysisMeters
        | spectrogram | spectrogramLong | bitActivity | resetBitActivity
    /// Bits that ask for a worker feature (as opposed to one-shot commands or the selection): they replace the bridge's
    /// STEREO bit as the ring enabler.
    static let featureBits: UInt32 = loudness | analysisMeters | rta | spectrogram | bitActivity
}

enum ProductionAnalysisMath {
    static let spectrumFloorDB: Float = -80
    static let spectrumCeilingDB: Float = 0

    static func fftSize(sampleRate: Double) -> Int {
        if sampleRate > 288_000 { return 32_768 }
        if sampleRate > 144_000 { return 16_384 }
        if sampleRate > 72_000 { return 8_192 }
        return 4_096
    }

    static func phaseCorrelation(left: [Float], right: [Float], count: Int) -> Float? {
        let usable = min(count, min(left.count, right.count))
        guard usable > 0 else { return nil }

        var cross = 0.0
        var leftEnergy = 0.0
        var rightEnergy = 0.0
        for index in 0..<usable {
            let l = Double(left[index])
            let r = Double(right[index])
            cross += l * r
            leftEnergy += l * l
            rightEnergy += r * r
        }

        let denominator = sqrt(leftEnergy * rightEnergy)
        guard denominator > 1.0e-12 else { return nil }
        return Float(min(max(cross / denominator, -1), 1))
    }

    static func goniometerPoint(left: Float, right: Float) -> ProductionGoniometerPoint {
        let rotation = Float(0.7071067811865476)
        return ProductionGoniometerPoint(
            x: (left - right) * rotation,
            y: (left + right) * rotation
        )
    }
}

/// Independently authored production RTA. It intentionally analyzes copied
/// bridge samples off the realtime callback. The transform setup and all work
/// buffers are retained across updates so steady-state analysis does not rebuild
/// FFT state or allocate large scratch vectors. Left/right spectra are combined
/// by energy after the transforms so anti-phase stereo content cannot disappear
/// through a time-domain mono sum.
final class ProductionSpectrumAnalyzer {
    private static let bandCount = 288
    private static let peakHoldUpdates = 20       // ~1 s at the worker's 20 Hz cadence.
    private static let peakDecayDBPerUpdate: Float = 0.75

    /// E21 S5: band amplitudes from libn60core (`n60_measure_stereo_band_amplitude`) instead of vDSP.
    var useCoreMaths = FeatureFlags.isEnabledProcessWide(.coreDesigners)

    private var setup: vDSP_DFT_Setup?
    private var configuredSize = 0
    private var window: [Float] = []
    private var windowSum: Float = 1
    private var zeroImaginary: [Float] = []

    private var inputLeftWindowed: [Float] = []
    private var inputRightWindowed: [Float] = []
    private var outputLeftWindowed: [Float] = []
    private var outputRightWindowed: [Float] = []

    private var inputLeftReal: [Float] = []
    private var inputLeftImaginary: [Float] = []
    private var inputRightReal: [Float] = []
    private var inputRightImaginary: [Float] = []
    private var outputLeftReal: [Float] = []
    private var outputLeftImaginary: [Float] = []
    private var outputRightReal: [Float] = []
    private var outputRightImaginary: [Float] = []

    private var inputPeakHold: [Float] = []
    private var outputPeakHold: [Float] = []
    private var inputPeakAge: [Int] = []
    private var outputPeakAge: [Int] = []
    private var resetPeakHoldRequested = true

    deinit {
        if let setup {
            vDSP_DFT_DestroySetup(setup)
        }
    }

    func requestPeakHoldReset() {
        resetPeakHoldRequested = true
    }

    func analyze(
        inputLeft: [Float],
        inputRight: [Float],
        outputLeft: [Float],
        outputRight: [Float],
        count: Int,
        sampleRate: Double
    ) -> [ProductionSpectrumBand] {
        let transformSize = ProductionAnalysisMath.fftSize(sampleRate: sampleRate)
        guard count >= transformSize,
              inputLeft.count >= transformSize,
              inputRight.count >= transformSize,
              outputLeft.count >= transformSize,
              outputRight.count >= transformSize,
              sampleRate.isFinite,
              sampleRate > 0,
              configureIfNeeded(size: transformSize) else {
            return []
        }
        if useCoreMaths, let bands = analyzeWithCore(
            inputLeft: inputLeft, inputRight: inputRight, outputLeft: outputLeft, outputRight: outputRight,
            count: count, transformSize: transformSize, sampleRate: sampleRate) {
            return bands
        }

        let sourceOffset = count - transformSize
        for index in 0..<transformSize {
            let sourceIndex = sourceOffset + index
            let windowValue = window[index]
            inputLeftWindowed[index] = inputLeft[sourceIndex] * windowValue
            inputRightWindowed[index] = inputRight[sourceIndex] * windowValue
            outputLeftWindowed[index] = outputLeft[sourceIndex] * windowValue
            outputRightWindowed[index] = outputRight[sourceIndex] * windowValue
        }

        execute(inputLeftWindowed, outputReal: &inputLeftReal, outputImaginary: &inputLeftImaginary)
        execute(inputRightWindowed, outputReal: &inputRightReal, outputImaginary: &inputRightImaginary)
        execute(outputLeftWindowed, outputReal: &outputLeftReal, outputImaginary: &outputLeftImaginary)
        execute(outputRightWindowed, outputReal: &outputRightReal, outputImaginary: &outputRightImaginary)

        let nyquist = sampleRate * 0.5
        let maximumFrequency = min(20_000.0, nyquist * 0.98)
        guard maximumFrequency > 20 else { return [] }
        let ratio = maximumFrequency / 20.0
        let amplitudeScale = 2.0 / max(Double(windowSum), Double.leastNonzeroMagnitude)

        var currentInput = [Float](repeating: ProductionAnalysisMath.spectrumFloorDB, count: Self.bandCount)
        var currentOutput = currentInput
        var frequencies = [Double](repeating: 20, count: Self.bandCount)

        for band in 0..<Self.bandCount {
            let lowerFraction = Double(band) / Double(Self.bandCount)
            let upperFraction = Double(band + 1) / Double(Self.bandCount)
            let lowerHz = 20.0 * pow(ratio, lowerFraction)
            let upperHz = 20.0 * pow(ratio, upperFraction)
            frequencies[band] = sqrt(lowerHz * upperHz)

            var firstBin = max(1, Int(floor(lowerHz * Double(transformSize) / sampleRate)))
            var lastBin = min(transformSize / 2, Int(ceil(upperHz * Double(transformSize) / sampleRate)))
            if lastBin < firstBin {
                let nearest = min(
                    transformSize / 2,
                    max(1, Int(round(frequencies[band] * Double(transformSize) / sampleRate)))
                )
                firstBin = nearest
                lastBin = nearest
            }

            var inputMagnitude = 0.0
            var outputMagnitude = 0.0
            if firstBin <= lastBin {
                for bin in firstBin...lastBin {
                    let inputLeftMagnitude = hypot(
                        Double(inputLeftReal[bin]),
                        Double(inputLeftImaginary[bin])
                    )
                    let inputRightMagnitude = hypot(
                        Double(inputRightReal[bin]),
                        Double(inputRightImaginary[bin])
                    )
                    let outputLeftMagnitude = hypot(
                        Double(outputLeftReal[bin]),
                        Double(outputLeftImaginary[bin])
                    )
                    let outputRightMagnitude = hypot(
                        Double(outputRightReal[bin]),
                        Double(outputRightImaginary[bin])
                    )

                    let inputStereoMagnitude = sqrt(
                        0.5 * (
                            inputLeftMagnitude * inputLeftMagnitude
                            + inputRightMagnitude * inputRightMagnitude
                        )
                    )
                    let outputStereoMagnitude = sqrt(
                        0.5 * (
                            outputLeftMagnitude * outputLeftMagnitude
                            + outputRightMagnitude * outputRightMagnitude
                        )
                    )
                    inputMagnitude = max(inputMagnitude, inputStereoMagnitude)
                    outputMagnitude = max(outputMagnitude, outputStereoMagnitude)
                }
            }

            currentInput[band] = decibels(amplitude: inputMagnitude * amplitudeScale)
            currentOutput[band] = decibels(amplitude: outputMagnitude * amplitudeScale)
        }

        return finishBands(frequencies: frequencies, currentInput: currentInput, currentOutput: currentOutput)
    }

    private func analyzeWithCore(
        inputLeft: [Float], inputRight: [Float], outputLeft: [Float], outputRight: [Float],
        count: Int, transformSize: Int, sampleRate: Double
    ) -> [ProductionSpectrumBand]? {
        let maximumFrequency = min(20_000.0, sampleRate * 0.5 * 0.98)
        guard maximumFrequency > 20 else { return [] }
        let offset = count - transformSize
        let range = offset..<count
        guard let input = MeasurementCore.stereoBandAmplitudes(
                left: inputLeft[range], right: inputRight[range], sampleRate: sampleRate,
                bandCount: Self.bandCount, minHz: 20, maxHz: maximumFrequency),
              let output = MeasurementCore.stereoBandAmplitudes(
                left: outputLeft[range], right: outputRight[range], sampleRate: sampleRate,
                bandCount: Self.bandCount, minHz: 20, maxHz: maximumFrequency) else {
            return nil
        }
        return finishBands(
            frequencies: input.frequenciesHz,
            currentInput: input.amplitude.map { decibels(amplitude: $0) },
            currentOutput: output.amplitude.map { decibels(amplitude: $0) })
    }

    private func finishBands(
        frequencies: [Double], currentInput: [Float], currentOutput: [Float]
    ) -> [ProductionSpectrumBand] {
        updatePeakHold(current: currentInput, hold: &inputPeakHold, age: &inputPeakAge)
        updatePeakHold(current: currentOutput, hold: &outputPeakHold, age: &outputPeakAge)
        resetPeakHoldRequested = false

        return (0..<Self.bandCount).map { index in
            ProductionSpectrumBand(
                frequencyHz: frequencies[index],
                inputDB: currentInput[index],
                outputDB: currentOutput[index],
                inputPeakHoldDB: inputPeakHold[index],
                outputPeakHoldDB: outputPeakHold[index]
            )
        }
    }

    private func configureIfNeeded(size: Int) -> Bool {
        if configuredSize == size, setup != nil { return true }

        if let setup {
            vDSP_DFT_DestroySetup(setup)
            self.setup = nil
        }
        guard let newSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD) else {
            configuredSize = 0
            return false
        }

        setup = newSetup
        configuredSize = size
        window = [Float](repeating: 0, count: size)
        zeroImaginary = [Float](repeating: 0, count: size)

        inputLeftWindowed = [Float](repeating: 0, count: size)
        inputRightWindowed = [Float](repeating: 0, count: size)
        outputLeftWindowed = [Float](repeating: 0, count: size)
        outputRightWindowed = [Float](repeating: 0, count: size)

        inputLeftReal = [Float](repeating: 0, count: size)
        inputLeftImaginary = [Float](repeating: 0, count: size)
        inputRightReal = [Float](repeating: 0, count: size)
        inputRightImaginary = [Float](repeating: 0, count: size)
        outputLeftReal = [Float](repeating: 0, count: size)
        outputLeftImaginary = [Float](repeating: 0, count: size)
        outputRightReal = [Float](repeating: 0, count: size)
        outputRightImaginary = [Float](repeating: 0, count: size)

        if size == 1 {
            window[0] = 1
        } else {
            let denominator = Float(size - 1)
            for index in 0..<size {
                window[index] = 0.5 - 0.5 * cos(2 * .pi * Float(index) / denominator)
            }
        }
        windowSum = window.reduce(0, +)

        inputPeakHold = [Float](repeating: ProductionAnalysisMath.spectrumFloorDB, count: Self.bandCount)
        outputPeakHold = inputPeakHold
        inputPeakAge = [Int](repeating: 0, count: Self.bandCount)
        outputPeakAge = inputPeakAge
        resetPeakHoldRequested = true
        return true
    }

    private func execute(
        _ source: [Float],
        outputReal: inout [Float],
        outputImaginary: inout [Float]
    ) {
        guard let setup else { return }
        source.withUnsafeBufferPointer { sourceBuffer in
            zeroImaginary.withUnsafeBufferPointer { imaginaryBuffer in
                outputReal.withUnsafeMutableBufferPointer { realBuffer in
                    outputImaginary.withUnsafeMutableBufferPointer { outputImaginaryBuffer in
                        vDSP_DFT_Execute(
                            setup,
                            sourceBuffer.baseAddress!,
                            imaginaryBuffer.baseAddress!,
                            realBuffer.baseAddress!,
                            outputImaginaryBuffer.baseAddress!
                        )
                    }
                }
            }
        }
    }

    private func decibels(amplitude: Double) -> Float {
        guard amplitude.isFinite, amplitude > 0 else {
            return ProductionAnalysisMath.spectrumFloorDB
        }
        let db = Float(20.0 * log10(amplitude))
        return min(
            ProductionAnalysisMath.spectrumCeilingDB,
            max(ProductionAnalysisMath.spectrumFloorDB, db)
        )
    }

    private func updatePeakHold(current: [Float], hold: inout [Float], age: inout [Int]) {
        guard hold.count == current.count, age.count == current.count else {
            hold = current
            age = [Int](repeating: 0, count: current.count)
            return
        }
        if resetPeakHoldRequested {
            hold = current
            age = [Int](repeating: 0, count: current.count)
            return
        }

        for index in current.indices {
            if current[index] >= hold[index] {
                hold[index] = current[index]
                age[index] = 0
            } else if age[index] < Self.peakHoldUpdates {
                age[index] += 1
            } else {
                hold[index] = max(current[index], hold[index] - Self.peakDecayDBPerUpdate)
            }
        }
    }
}

/// Owns analysis state for one transport session. The worker's serial queue is
/// the sole reader of the bridge analysis ring, which preserves the SPSC
/// contract. SwiftUI receives only compact immutable snapshots.
final class ProductionAnalysisWorker: @unchecked Sendable {
    private static let historyCapacity = 65_536
    private static let spectrumCapacity = 32_768
    private static let drainCapacity = 8_192
    private static let correlationCapacity = 65_536
    private static let goniometerHistoryFrames = 4_096
    private static let goniometerPointLimit = 384

    private let bridge: OpaquePointer
    private let queue = DispatchQueue(
        label: "com.dhdook.NotchSixty.production-analysis",
        qos: .userInitiated
    )
    private let snapshotLock = NSLock()

    private var timer: DispatchSourceTimer?
    private var demandMask: UInt32 = 0
    private var sampleRate: Double = 0
    private var stopped = false
    private var analysisView = AnalysisView.standard

    private var drainBuffer = [N60AnalysisFrame](
        repeating: N60AnalysisFrame(inputLeft: 0, inputRight: 0, outputLeft: 0, outputRight: 0),
        count: ProductionAnalysisWorker.drainCapacity
    )
    private var inputLeftHistory = [Float](repeating: 0, count: ProductionAnalysisWorker.historyCapacity)
    private var inputRightHistory = [Float](repeating: 0, count: ProductionAnalysisWorker.historyCapacity)
    private var outputLeftHistory = [Float](repeating: 0, count: ProductionAnalysisWorker.historyCapacity)
    private var outputRightHistory = [Float](repeating: 0, count: ProductionAnalysisWorker.historyCapacity)
    private var historyWriteIndex = 0
    private var historyCount = 0

    private var latestInputLeft = [Float](repeating: 0, count: ProductionAnalysisWorker.spectrumCapacity)
    private var latestInputRight = [Float](repeating: 0, count: ProductionAnalysisWorker.spectrumCapacity)
    private var latestOutputLeft = [Float](repeating: 0, count: ProductionAnalysisWorker.spectrumCapacity)
    private var latestOutputRight = [Float](repeating: 0, count: ProductionAnalysisWorker.spectrumCapacity)
    private var latestLeft = [Float](repeating: 0, count: ProductionAnalysisWorker.correlationCapacity)
    private var latestRight = [Float](repeating: 0, count: ProductionAnalysisWorker.correlationCapacity)

    private let spectrumAnalyzer = ProductionSpectrumAnalyzer()
    private let loudnessFeed = ProductionLoudnessFeed()
    private let meterFeed = ProductionAnalysisMeterFeed()
    private let spectrogramFeed = ProductionSpectrogramFeed()
    private var publishedSnapshot = ProductionAnalysisSnapshot.empty

    init(bridge: OpaquePointer) {
        self.bridge = bridge
    }

    func setDemand(_ requestedMask: UInt32, sampleRate: Double) {
        var sanitized = requestedMask & (UInt32(N60_ANALYSIS_DEMAND_ALL) | ProductionAnalysisDemand.workerBits | ProductionAnalysisSelection.allBits)
        // E33 S17: a stereo bridge has Stereo, Left, Right, Mid and Side; the wide views mean nothing here.
        var requestedView = ProductionAnalysisSelection.decode(sanitized).view
        switch requestedView {
        case .left, .right, .mid, .side: break
        default: requestedView = .standard
        }
        sanitized &= ~ProductionAnalysisSelection.allBits
        let resetLoudness = (sanitized & ProductionAnalysisDemand.resetLoudness) != 0
        sanitized &= ~ProductionAnalysisDemand.resetLoudness
        let resetMeters = (sanitized & ProductionAnalysisDemand.resetAnalysisMeters) != 0
        sanitized &= ~ProductionAnalysisDemand.resetAnalysisMeters
        let resetBits = (sanitized & ProductionAnalysisDemand.resetBitActivity) != 0
        sanitized &= ~ProductionAnalysisDemand.resetBitActivity
        let wantsSpectrogram = (sanitized & ProductionAnalysisDemand.spectrogram) != 0
        let spectrogramWindow: SpectrogramWindow = (sanitized & ProductionAnalysisDemand.spectrogramLong) != 0
            ? .sixtySeconds : .tenSeconds
        let wantsBits = (sanitized & ProductionAnalysisDemand.bitActivity) != 0
        let wantsLoudness = (sanitized & ProductionAnalysisDemand.loudness) != 0
        let wantsMeters = (sanitized & ProductionAnalysisDemand.analysisMeters) != 0
        let wantsRTA = (sanitized & ProductionAnalysisDemand.rta) != 0
        if wantsLoudness || wantsMeters || wantsRTA || wantsSpectrogram || wantsBits { sanitized &= ~UInt32(N60_ANALYSIS_DEMAND_STEREO) }
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let viewChanged = self.analysisView != requestedView
            let changed = self.demandMask != sanitized || self.sampleRate != sampleRate || viewChanged
            self.analysisView = requestedView
            self.demandMask = sanitized
            self.sampleRate = sampleRate
            // Loudness pauses (keeps its measurement) when the demand drops.
            self.loudnessFeed.setActive(wantsLoudness, sampleRate: sampleRate)
            if resetLoudness { self.loudnessFeed.reset() }
            // E33 S8: the meters run only while their card is visible; a hidden card keeps no state.
            self.meterFeed.setActive(meters: wantsMeters, rta: wantsRTA, sampleRate: sampleRate)
            if resetMeters { self.meterFeed.reset() }
            self.spectrogramFeed.setActive(
                spectrogram: wantsSpectrogram, window: spectrogramWindow, bitActivity: wantsBits, sampleRate: sampleRate
            )
            if resetBits { self.spectrogramFeed.resetBitActivity() }
            if viewChanged {
                self.meterFeed.resetRTA()
                self.spectrogramFeed.resetSpectrogram()
            }
            if changed {
                N60RealtimeAudioBridgeDiscardAnalysisFrames(self.bridge)
                self.clearHistory()
                self.spectrumAnalyzer.requestPeakHoldReset()
            }
            self.updateTimer()
            if sanitized == 0 {
                self.publish(.empty)
            }
        }
    }

    func snapshot() -> ProductionAnalysisSnapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return publishedSnapshot
    }

    func resetSpectrumPeakHold() {
        queue.async { [weak self] in
            self?.spectrumAnalyzer.requestPeakHoldReset()
        }
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            demandMask = 0
        }
    }

    private func updateTimer() {
        if demandMask == 0 {
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            return
        }
        guard timer == nil else { return }

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(
            deadline: .now(),
            repeating: .milliseconds(50),
            leeway: .milliseconds(5)
        )
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        source.resume()
    }

    private func tick() {
        guard !stopped, demandMask != 0, sampleRate > 0 else { return }
        drainCapturedFrames()

        let capture = N60RealtimeAudioBridgeGetAnalysisCaptureSnapshot(bridge)
        loudnessFeed.noteDroppedFrames(capture.droppedFrames)
        var next = ProductionAnalysisSnapshot(
            demandMask: demandMask,
            sampleRate: sampleRate,
            availableFrames: capture.availableFrames,
            capturedFrames: capture.capturedFrames,
            droppedFrames: capture.droppedFrames,
            spectrum: [],
            phaseCorrelation: 0,
            phaseCorrelationValid: false,
            goniometer: []
        )

        if (demandMask & UInt32(N60_ANALYSIS_DEMAND_SPECTRUM)) != 0 {
            let transformSize = ProductionAnalysisMath.fftSize(sampleRate: sampleRate)
            if historyCount >= transformSize {
                copyLatestSpectrum(count: transformSize)
                next.spectrum = spectrumAnalyzer.analyze(
                    inputLeft: latestInputLeft,
                    inputRight: latestInputRight,
                    outputLeft: latestOutputLeft,
                    outputRight: latestOutputRight,
                    count: transformSize,
                    sampleRate: sampleRate
                )
            }
        }

        if (demandMask & UInt32(N60_ANALYSIS_DEMAND_STEREO)) != 0 {
            let requestedCorrelationFrames = Int(
                min(max(sampleRate * 0.1, 1_024), Double(Self.correlationCapacity))
            )
            let correlationFrames = min(historyCount, requestedCorrelationFrames)
            if correlationFrames > 0 {
                copyLatestStereo(count: correlationFrames)
                if let correlation = ProductionAnalysisMath.phaseCorrelation(
                    left: latestLeft,
                    right: latestRight,
                    count: correlationFrames
                ) {
                    next.phaseCorrelation = correlation
                    next.phaseCorrelationValid = true
                }
            }
            next.goniometer = makeGoniometerPoints()
        }

        if let readouts = loudnessFeed.readouts() {
            next.loudnessInput = readouts.input
            next.loudnessOutput = readouts.output
        }
        next.analysisMeters = meterFeed.meterReadout(loudness: next.loudnessOutput)
        next.rtaBandsDB = meterFeed.rtaLevels()
        next.spectrogram = spectrogramFeed.spectrogramSnapshot()
        next.bitActivity = spectrogramFeed.bitActivity()

        publish(next)
    }

    private func drainCapturedFrames() {
        for _ in 0..<16 {
            let readCount = drainBuffer.withUnsafeMutableBufferPointer { buffer in
                Int(N60RealtimeAudioBridgeReadAnalysisFrames(
                    bridge,
                    buffer.baseAddress!,
                    UInt32(buffer.count)
                ))
            }
            if readCount == 0 { break }

            drainBuffer.withUnsafeBufferPointer { buffer in
                loudnessFeed.ingest(UnsafeBufferPointer(rebasing: buffer[0..<readCount]))
                meterFeed.ingest(UnsafeBufferPointer(rebasing: buffer[0..<readCount]), rtaView: analysisView)
                spectrogramFeed.ingest(UnsafeBufferPointer(rebasing: buffer[0..<readCount]), view: analysisView)
            }

            for index in 0..<readCount {
                let frame = drainBuffer[index]
                inputLeftHistory[historyWriteIndex] = frame.inputLeft
                inputRightHistory[historyWriteIndex] = frame.inputRight
                outputLeftHistory[historyWriteIndex] = frame.outputLeft
                outputRightHistory[historyWriteIndex] = frame.outputRight
                historyWriteIndex += 1
                if historyWriteIndex == Self.historyCapacity { historyWriteIndex = 0 }
                if historyCount < Self.historyCapacity { historyCount += 1 }
            }

            if readCount < drainBuffer.count { break }
        }
    }

    private func clearHistory() {
        historyWriteIndex = 0
        historyCount = 0
    }

    private func copyLatestSpectrum(count: Int) {
        let usable = min(count, min(historyCount, Self.spectrumCapacity))
        let start = (historyWriteIndex - usable + Self.historyCapacity) % Self.historyCapacity
        for index in 0..<usable {
            let sourceIndex = (start + index) % Self.historyCapacity
            let input = StereoViewTransform.apply(
                analysisView, left: inputLeftHistory[sourceIndex], right: inputRightHistory[sourceIndex])
            let output = StereoViewTransform.apply(
                analysisView, left: outputLeftHistory[sourceIndex], right: outputRightHistory[sourceIndex])
            latestInputLeft[index] = input.0
            latestInputRight[index] = input.1
            latestOutputLeft[index] = output.0
            latestOutputRight[index] = output.1
        }
    }

    private func copyLatestStereo(count: Int) {
        let usable = min(count, min(historyCount, Self.correlationCapacity))
        let start = (historyWriteIndex - usable + Self.historyCapacity) % Self.historyCapacity
        for index in 0..<usable {
            let sourceIndex = (start + index) % Self.historyCapacity
            latestLeft[index] = outputLeftHistory[sourceIndex]
            latestRight[index] = outputRightHistory[sourceIndex]
        }
    }

    private func makeGoniometerPoints() -> [ProductionGoniometerPoint] {
        let usable = min(historyCount, Self.goniometerHistoryFrames)
        guard usable > 0 else { return [] }
        let pointCount = min(usable, Self.goniometerPointLimit)
        let stride = max(usable / pointCount, 1)
        let start = (historyWriteIndex - usable + Self.historyCapacity) % Self.historyCapacity

        var points: [ProductionGoniometerPoint] = []
        points.reserveCapacity(pointCount)
        var offset = 0
        while offset < usable, points.count < pointCount {
            let sourceIndex = (start + offset) % Self.historyCapacity
            points.append(ProductionAnalysisMath.goniometerPoint(
                left: outputLeftHistory[sourceIndex],
                right: outputRightHistory[sourceIndex]
            ))
            offset += stride
        }
        return points
    }

    private func publish(_ snapshot: ProductionAnalysisSnapshot) {
        snapshotLock.lock()
        publishedSnapshot = snapshot
        snapshotLock.unlock()
    }
}

// MARK: - Wide-session analysis (E28 S6b loudness, E33 S17 the rest)

/// Drains the capture ring of an N-channel or binaural bridge every 50 ms and publishes BS.1770-4 readouts and, with
/// E33 S17, the spectrum, RTA, spectrogram, analysis meters, bit activity and stereo views of the chosen View and pair.
/// The owning session stops it before it destroys the bridge, because the worker reads the ring that the bridge owns.
final class ProductionWideLoudnessWorker {
    private static let drainFrames = 8_192
    private static let maxLapsPerTick = 32

    private let capture: UnsafeMutablePointer<N60LoudnessCapture>
    private let sampleRate: Double
    private let feed: WideLoudnessFeed
    private let analysis: WideAnalysisFeed
    private let queue = DispatchQueue(label: "com.dhdook.NotchSixty.wide-loudness", qos: .userInitiated)
    private let snapshotLock = NSLock()
    private var published = ProductionAnalysisSnapshot.empty
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var demand: UInt32 = 0
    private var inputBuffer: [Float]
    private var outputBuffer: [Float]

    /// `outputPositions` is nil when the capture ring carries no output channels. `roles` names the programme channels
    /// for the View groups and pairs; without them every view is the whole programme.
    init?(capture: UnsafeMutablePointer<N60LoudnessCapture>?, sampleRate: Double, inputPositions: [LoudnessChannelPosition],
          outputPositions: [LoudnessChannelPosition]?, roles: [OutputProgramRole] = [], isBinaural: Bool = false) {
        guard let capture, sampleRate > 0,
              Int(capture.pointee.inputChannels) == inputPositions.count,
              Int(capture.pointee.outputChannels) == (outputPositions?.count ?? 0) else { return nil }
        self.capture = capture
        self.sampleRate = sampleRate
        feed = WideLoudnessFeed(sampleRate: sampleRate, inputPositions: inputPositions, outputPositions: outputPositions)
        analysis = WideAnalysisFeed(
            plan: WideAnalysisPlan(
                roles: roles, inputChannels: inputPositions.count, outputChannels: outputPositions?.count ?? 0,
                isBinaural: isBinaural),
            sampleRate: sampleRate)
        inputBuffer = [Float](repeating: 0, count: Self.drainFrames * inputPositions.count)
        outputBuffer = [Float](repeating: 0, count: Self.drainFrames * (outputPositions?.count ?? 0))
    }

    var plan: WideAnalysisPlan { analysis.plan }

    /// The loudness bit, the analysis bits, the one-shot resets and the View and pair selection mean something here; the
    /// bridge-level bits only say which stereo view a page wants (spectrum or stereo).
    func setDemand(_ mask: UInt32) {
        let selection = ProductionAnalysisSelection.decode(mask)
        let wantsLoudness = (mask & ProductionAnalysisDemand.loudness) != 0
        let resetLoudness = (mask & ProductionAnalysisDemand.resetLoudness) != 0
        let wantsMeters = (mask & ProductionAnalysisDemand.analysisMeters) != 0
        let resetMeters = (mask & ProductionAnalysisDemand.resetAnalysisMeters) != 0
        let wantsRTA = (mask & ProductionAnalysisDemand.rta) != 0
        let wantsSpectrogram = (mask & ProductionAnalysisDemand.spectrogram) != 0
        let window: SpectrogramWindow = (mask & ProductionAnalysisDemand.spectrogramLong) != 0 ? .sixtySeconds : .tenSeconds
        let wantsBits = (mask & ProductionAnalysisDemand.bitActivity) != 0
        let resetBits = (mask & ProductionAnalysisDemand.resetBitActivity) != 0
        let hasFeature = (mask & ProductionAnalysisDemand.featureBits) != 0
        let wantsSpectrum = (mask & UInt32(N60_ANALYSIS_DEMAND_SPECTRUM)) != 0
        let wantsStereo = (mask & UInt32(N60_ANALYSIS_DEMAND_STEREO)) != 0 && !hasFeature
        let wanted = mask & (UInt32(N60_ANALYSIS_DEMAND_ALL) | ProductionAnalysisDemand.featureBits)
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let any = wantsLoudness || wantsMeters || wantsRTA || wantsSpectrogram || wantsBits || wantsSpectrum || wantsStereo
            if any, self.demand == 0 {
                N60LoudnessCaptureDiscard(self.capture)
            }
            self.demand = wanted
            self.feed.setActive(wantsLoudness)
            if resetLoudness { self.feed.reset() }
            self.analysis.setDemand(
                spectrum: wantsSpectrum, stereo: wantsStereo, meters: wantsMeters, rta: wantsRTA,
                spectrogram: wantsSpectrogram, spectrogramWindow: window, bits: wantsBits,
                view: selection.view, pair: selection.pair)
            if resetMeters { self.analysis.resetMeters() }
            if resetBits { self.analysis.resetBitActivity() }
            N60LoudnessCaptureSetDemand(self.capture, any)
            if any, !N60LoudnessCaptureDemand(self.capture) {
                // G85: the planes could not be allocated; stay parked and say so rather than start a timer on an empty ring.
                self.demand = 0
                self.cancelTimer()
                var unavailable = ProductionAnalysisSnapshot()
                unavailable.demandMask = wanted
                unavailable.sampleRate = self.sampleRate
                unavailable.captureUnavailable = true
                self.publish(unavailable)
            } else if any {
                self.startTimerIfNeeded()
            } else {
                self.cancelTimer()
                self.publish(.empty)
            }
        }
    }

    func resetSpectrumPeakHold() {
        queue.async { [weak self] in self?.analysis.requestPeakHoldReset() }
    }

    func snapshot() -> ProductionAnalysisSnapshot {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return published
    }

    /// Synchronous. After it returns the ring is no longer touched, so the bridge may be destroyed.
    func stop() {
        queue.sync {
            stopped = true
            cancelTimer()
            N60LoudnessCaptureSetDemand(capture, false)
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5))
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        source.resume()
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard !stopped, feed.isActive || analysis.isActive else { return }
        let hasOutput = feed.outputPositions != nil
        for _ in 0..<Self.maxLapsPerTick {
            let count = inputBuffer.withUnsafeMutableBufferPointer { input in
                outputBuffer.withUnsafeMutableBufferPointer { output in
                    Int(N60LoudnessCaptureRead(
                        capture, input.baseAddress!, hasOutput ? output.baseAddress : nil, UInt32(Self.drainFrames)))
                }
            }
            if count == 0 { break }
            inputBuffer.withUnsafeBufferPointer { input in
                outputBuffer.withUnsafeBufferPointer { output in
                    feed.ingest(input: input.baseAddress!, output: hasOutput ? output.baseAddress : nil, frames: count)
                    analysis.ingest(input: input.baseAddress!, output: hasOutput ? output.baseAddress : nil, frames: count)
                }
            }
            if count < Self.drainFrames { break }
        }
        let counters = N60LoudnessCaptureGetSnapshot(capture)
        feed.noteDroppedFrames(counters.droppedFrames)
        var next = ProductionAnalysisSnapshot()
        next.demandMask = demand
        next.sampleRate = sampleRate
        next.availableFrames = counters.availableFrames
        next.capturedFrames = counters.capturedFrames
        next.droppedFrames = counters.droppedFrames
        if let readouts = feed.readouts() {
            next.loudnessInput = readouts.input
            next.loudnessOutput = readouts.output
        }
        next.analysisMeters = analysis.meterReadout(loudness: next.loudnessOutput)
        next.rtaBandsDB = analysis.rtaLevels()
        next.spectrogram = analysis.spectrogramSnapshot()
        next.bitActivity = analysis.bitActivity()
        next.bitChannelNames = analysis.plan.bitChannelNames(bitCount: next.bitActivity.count)
        next.spectrum = analysis.spectrum()
        let stereo = analysis.stereoReadout()
        if let correlation = stereo.correlation {
            next.phaseCorrelation = correlation
            next.phaseCorrelationValid = true
        }
        next.goniometer = stereo.points
        publish(next)
    }

    private func publish(_ snapshot: ProductionAnalysisSnapshot) {
        snapshotLock.lock()
        published = snapshot
        snapshotLock.unlock()
    }
}
