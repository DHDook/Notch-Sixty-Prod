import Foundation

// E28 S3: display-side options for the Meters > Spectrum page. Everything here
// runs on the main actor from the worker's published snapshot; nothing touches
// the audio callback or the analysis worker's FFT. E21 S15 part 3b (G96): the
// averaging, smoothing and tilt maths run in the core (n60_measure_display_*);
// the axis and hover lookup here are display hit-testing.

enum SpectrumSmoothing: String, CaseIterable, Identifiable, Sendable {
    case off
    case octave24
    case octave12
    case octave6
    case octave3

    var id: String { rawValue }

    /// Total smoothing window in octaves, nil for Off.
    var octaves: Double? {
        switch self {
        case .off: return nil
        case .octave24: return 1.0 / 24.0
        case .octave12: return 1.0 / 12.0
        case .octave6: return 1.0 / 6.0
        case .octave3: return 1.0 / 3.0
        }
    }

    var title: String {
        switch self {
        case .off: return "Off"
        case .octave24: return "1/24 octave"
        case .octave12: return "1/12 octave"
        case .octave6: return "1/6 octave"
        case .octave3: return "1/3 octave"
        }
    }
}

enum SpectrumAveraging: String, CaseIterable, Identifiable, Sendable {
    case off
    case ms125
    case s1
    case infinite

    var id: String { rawValue }

    /// Time constant in seconds; nil for Off, infinity for the running mean.
    var timeConstant: Double? {
        switch self {
        case .off: return nil
        case .ms125: return 0.125
        case .s1: return 1
        case .infinite: return .infinity
        }
    }

    var title: String {
        switch self {
        case .off: return "Off"
        case .ms125: return "125 ms"
        case .s1: return "1 s"
        case .infinite: return "Infinite"
        }
    }
}

enum SpectrumTilt: String, CaseIterable, Identifiable, Sendable {
    case flat
    case db3
    case db45

    var id: String { rawValue }

    /// dB per octave about 1 kHz (positive lifts the highs).
    var dbPerOctave: Float {
        switch self {
        case .flat: return 0
        case .db3: return 3
        case .db45: return 4.5
        }
    }

    var title: String {
        switch self {
        case .flat: return "0 dB/oct"
        case .db3: return "3 dB/oct"
        case .db45: return "4.5 dB/oct"
        }
    }
}

/// Persisted spectrum options. The reference trace and freeze are session
/// state and are not stored.
struct SpectrumDisplayOptions: Equatable, Sendable {
    static let smoothingKey = "meters.spectrum.smoothing"
    static let averagingKey = "meters.spectrum.averaging"
    static let tiltKey = "meters.spectrum.tilt"
    static let showInputKey = "meters.spectrum.showInput"
    static let showOutputKey = "meters.spectrum.showOutput"
    static let showPeakHoldKey = "meters.spectrum.showPeakHold"

    var smoothing: SpectrumSmoothing = .off
    var averaging: SpectrumAveraging = .off
    var tilt: SpectrumTilt = .flat
    var showInput = true
    var showOutput = true
    var showPeakHold = true

    static func load(from defaults: UserDefaults) -> SpectrumDisplayOptions {
        var options = SpectrumDisplayOptions()
        options.smoothing = defaults.string(forKey: smoothingKey).flatMap(SpectrumSmoothing.init(rawValue:)) ?? .off
        options.averaging = defaults.string(forKey: averagingKey).flatMap(SpectrumAveraging.init(rawValue:)) ?? .off
        options.tilt = defaults.string(forKey: tiltKey).flatMap(SpectrumTilt.init(rawValue:)) ?? .flat
        options.showInput = defaults.object(forKey: showInputKey) as? Bool ?? true
        options.showOutput = defaults.object(forKey: showOutputKey) as? Bool ?? true
        options.showPeakHold = defaults.object(forKey: showPeakHoldKey) as? Bool ?? true
        return options
    }

    func store(to defaults: UserDefaults) {
        defaults.set(smoothing.rawValue, forKey: Self.smoothingKey)
        defaults.set(averaging.rawValue, forKey: Self.averagingKey)
        defaults.set(tilt.rawValue, forKey: Self.tiltKey)
        defaults.set(showInput, forKey: Self.showInputKey)
        defaults.set(showOutput, forKey: Self.showOutputKey)
        defaults.set(showPeakHold, forKey: Self.showPeakHoldKey)
    }
}

/// Frequency axis shared by the plot, the grid labels and the hover read-out so
/// x to frequency and back always agree.
struct SpectrumAxis: Equatable, Sendable {
    static let minimumFrequency = 20.0
    var maximumFrequency: Double

    init(maximumFrequency: Double) {
        self.maximumFrequency = max(maximumFrequency, Self.minimumFrequency + 1)
    }

    func fraction(frequency: Double) -> Double {
        let clamped = min(max(frequency, Self.minimumFrequency), maximumFrequency)
        return log10(clamped / Self.minimumFrequency) / log10(maximumFrequency / Self.minimumFrequency)
    }

    func frequency(fraction: Double) -> Double {
        let clamped = min(max(fraction, 0), 1)
        return Self.minimumFrequency * pow(maximumFrequency / Self.minimumFrequency, clamped)
    }
}

struct SpectrumReference: Equatable, Sendable {
    let frequencies: [Double]
    let levelsDB: [Float]
}

struct SpectrumHoverReadout: Equatable, Sendable {
    let frequencyHz: Double
    let inputDB: Float
    let outputDB: Float
    let referenceDB: Float?
}

/// Smoothing, averaging and tilt over the analyzer's logarithmic bands.
///
/// Averaging runs on power per band (before smoothing and tilt), so changing
/// smoothing or tilt redraws from the same averaged state. Peak-hold traces
/// pass through smoothing and tilt but are never averaged.
struct SpectrumDisplayProcessor: Sendable {
    private var frequencies: [Double] = []
    private var inputPower: [Double] = []
    private var outputPower: [Double] = []
    private var inputPeak: [Float] = []
    private var outputPeak: [Float] = []
    private var averagedFrames = 0
    private var averagingMode: SpectrumAveraging = .off

    var isEmpty: Bool { frequencies.isEmpty }

    mutating func reset() {
        frequencies = []
        inputPower = []
        outputPower = []
        inputPeak = []
        outputPeak = []
        averagedFrames = 0
    }

    /// Adds one analyzer frame. `deltaSeconds` is the time since the previous
    /// frame; the first frame, a change of averaging mode or a change of band
    /// layout starts the average afresh.
    mutating func ingest(
        _ bands: [ProductionSpectrumBand],
        averaging: SpectrumAveraging,
        deltaSeconds: Double
    ) {
        guard !bands.isEmpty else {
            reset()
            return
        }
        let layout = bands.map(\.frequencyHz)
        let restart = layout != frequencies || averaging != averagingMode || averagedFrames == 0
        averagingMode = averaging
        inputPeak = bands.map(\.inputPeakHoldDB)
        outputPeak = bands.map(\.outputPeakHoldDB)
        let inputDB = bands.map(\.inputDB)
        let outputDB = bands.map(\.outputDB)
        let count = UInt32(bands.count)

        if restart || averaging == .off {
            frequencies = layout
            inputPower = [Double](repeating: 0, count: bands.count)
            outputPower = [Double](repeating: 0, count: bands.count)
            _ = n60_measure_display_average(inputDB, &inputPower, count, 1, 1)
            _ = n60_measure_display_average(outputDB, &outputPower, count, 1, 1)
            averagedFrames = 1
            return
        }
        averagedFrames += 1
        let weight = n60_measure_display_average_weight(
            deltaSeconds, averaging.timeConstant ?? .infinity, UInt64(averagedFrames)
        )
        _ = n60_measure_display_average(inputDB, &inputPower, count, weight, 0)
        _ = n60_measure_display_average(outputDB, &outputPower, count, weight, 0)
    }

    /// The bands to draw for the given options.
    func display(options: SpectrumDisplayOptions) -> [ProductionSpectrumBand] {
        guard !frequencies.isEmpty else { return [] }
        let floor = ProductionAnalysisMath.spectrumFloorDB
        var inputLevels = [Float](repeating: floor, count: frequencies.count)
        var outputLevels = [Float](repeating: floor, count: frequencies.count)
        _ = n60_measure_display_decibels(inputPower, UInt32(inputPower.count), floor, &inputLevels)
        _ = n60_measure_display_decibels(outputPower, UInt32(outputPower.count), floor, &outputLevels)
        let inputDB = shape(inputLevels, options: options)
        let outputDB = shape(outputLevels, options: options)
        let inputHold = shape(inputPeak, options: options)
        let outputHold = shape(outputPeak, options: options)
        return frequencies.indices.map { index in
            ProductionSpectrumBand(
                frequencyHz: frequencies[index],
                inputDB: inputDB[index],
                outputDB: outputDB[index],
                inputPeakHoldDB: inputHold[index],
                outputPeakHoldDB: outputHold[index]
            )
        }
    }

    // MARK: Pure helpers

    /// dB offset a tilt adds at `frequency`: tilt x log2(f / 1 kHz).
    static func tiltOffsetDB(frequency: Double, dbPerOctave: Float) -> Float {
        n60_measure_display_tilt_db(frequency, Double(dbPerOctave))
    }

    /// Hover read-out for a plot fraction (0...1 across the log axis), nearest band.
    static func hoverReadout(
        fraction: Double,
        bands: [ProductionSpectrumBand],
        axis: SpectrumAxis,
        reference: SpectrumReference?
    ) -> SpectrumHoverReadout? {
        guard !bands.isEmpty else { return nil }
        let target = axis.frequency(fraction: fraction)
        guard let index = nearestIndex(of: target, in: bands.map(\.frequencyHz)) else { return nil }
        var referenceDB: Float?
        if let reference, let referenceIndex = nearestIndex(of: target, in: reference.frequencies),
           referenceIndex < reference.levelsDB.count {
            referenceDB = reference.levelsDB[referenceIndex]
        }
        return SpectrumHoverReadout(
            frequencyHz: bands[index].frequencyHz,
            inputDB: bands[index].inputDB,
            outputDB: bands[index].outputDB,
            referenceDB: referenceDB
        )
    }

    static func nearestIndex(of frequency: Double, in frequencies: [Double]) -> Int? {
        guard !frequencies.isEmpty, frequency > 0 else { return nil }
        let target = log(frequency)
        var best = 0
        var bestDistance = Double.infinity
        for (index, candidate) in frequencies.enumerated() where candidate > 0 {
            let distance = abs(log(candidate) - target)
            if distance < bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return best
    }

    /// Smoothing (a power average over the window, row-normalised, a band at the edge fading across one band
    /// spacing) then tilt, in the core (`n60_measure_display_shape`).
    private func shape(_ levels: [Float], options: SpectrumDisplayOptions) -> [Float] {
        guard levels.count == frequencies.count else { return levels }
        var result = [Float](repeating: 0, count: levels.count)
        let status = n60_measure_display_shape(
            frequencies, levels, UInt32(levels.count), options.smoothing.octaves ?? 0,
            Double(options.tilt.dbPerOctave), ProductionAnalysisMath.spectrumFloorDB, &result
        )
        return status == N60_MEASURE_OK ? result : levels
    }
}

/// Main-actor state behind the spectrum plot: options, freeze, the one
/// session reference trace and the hover position.
@MainActor
@Observable
final class SpectrumDisplayModel {
    var options: SpectrumDisplayOptions {
        didSet {
            if options != oldValue { options.store(to: defaults) }
            if options.averaging != oldValue.averaging { processor.reset(); replayLast() }
            redraw()
        }
    }
    private(set) var isFrozen = false
    private(set) var reference: SpectrumReference?
    private(set) var bands: [ProductionSpectrumBand] = []
    var hoverFraction: Double?

    @ObservationIgnored private var processor = SpectrumDisplayProcessor()
    @ObservationIgnored private var lastRaw: [ProductionSpectrumBand] = []
    @ObservationIgnored private var lastIngestTime: Double?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = ProductProcessEnvironment.preferences) {
        self.defaults = defaults
        self.options = SpectrumDisplayOptions.load(from: defaults)
    }

    var axis: SpectrumAxis {
        SpectrumAxis(maximumFrequency: max(bands.last?.frequencyHz ?? 20_000, 21))
    }

    var hoverReadout: SpectrumHoverReadout? {
        guard let hoverFraction else { return nil }
        return SpectrumDisplayProcessor.hoverReadout(
            fraction: hoverFraction, bands: bands, axis: axis, reference: reference
        )
    }

    /// Feed the latest analyzer bands. Ignored while frozen.
    func ingest(_ raw: [ProductionSpectrumBand], now: Double) {
        guard !isFrozen else { return }
        let delta = lastIngestTime.map { max(now - $0, 0) } ?? 0
        lastIngestTime = raw.isEmpty ? nil : now
        lastRaw = raw
        processor.ingest(raw, averaging: options.averaging, deltaSeconds: delta)
        redraw()
    }

    func setFrozen(_ frozen: Bool) {
        isFrozen = frozen
        if !frozen { lastIngestTime = nil }
    }

    /// Stores what is on screen (output trace, with smoothing and tilt) as the
    /// reference. It is a copy and never changes until replaced or cleared.
    func captureReference() {
        guard !bands.isEmpty else { return }
        reference = SpectrumReference(frequencies: bands.map(\.frequencyHz), levelsDB: bands.map(\.outputDB))
    }

    func clearReference() {
        reference = nil
    }

    private func replayLast() {
        guard !lastRaw.isEmpty else { return }
        processor.ingest(lastRaw, averaging: options.averaging, deltaSeconds: 0)
    }

    private func redraw() {
        bands = processor.display(options: options)
    }
}
