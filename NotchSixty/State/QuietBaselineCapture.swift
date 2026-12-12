import Foundation

/// E30 S1 (`e30.everyday`): the stored quiet baseline for Playback Adaptation. Captured by the guided check (playback
/// paused or the app stopped, a steady room for 3 s, judged by the core's `n60_measure_baseline_steadiness`), saved with
/// the Playback System and tied to the microphone and input channel that heard it. A different microphone asks for a new
/// baseline instead of reusing this one.
struct QuietBaselineRecord: Codable, Equatable, Sendable {
    struct Band: Codable, Equatable, Sendable {
        var lowerFrequencyHz: Double
        var centerFrequencyHz: Double
        var upperFrequencyHz: Double
        var levelDBFS: Double
    }

    var microphoneUID: String
    var inputChannelIndex: Int
    var capturedAt: Date
    /// Power mean of the broadband ambient level over the capture.
    var levelDBFS: Double
    /// Power mean of each analysis band over the capture.
    var bands: [Band]

    var spectrum: [AmbientSpectrumBand] {
        bands.map {
            AmbientSpectrumBand(
                lowerFrequencyHz: $0.lowerFrequencyHz, centerFrequencyHz: $0.centerFrequencyHz,
                upperFrequencyHz: $0.upperFrequencyHz, levelDBFS: $0.levelDBFS)
        }
    }

    var isFinite: Bool {
        levelDBFS.isFinite && bands.allSatisfy {
            $0.levelDBFS.isFinite && $0.centerFrequencyHz.isFinite && $0.lowerFrequencyHz.isFinite
                && $0.upperFrequencyHz.isFinite
        }
    }

    func matches(microphoneUID uid: String?, inputChannelIndex channel: Int) -> Bool {
        microphoneUID == uid && inputChannelIndex == channel
    }
}

/// Why the guided check refused a baseline. The wording is what the page shows.
enum QuietBaselineRefusal: Equatable, Sendable {
    case playing
    /// The app is running but no playback reference reached the check (for example on the N-channel path), so a pause
    /// could not be confirmed.
    case playbackUnconfirmed
    case levelUnsteady
    case spectrumUnsteady
    case microphoneRequired
    case microphonePermissionRequired
    case interrupted

    var message: String {
        switch self {
        case .playing:
            return "Sound was playing. Pause playback, or stop Notch Sixty, and try again."
        case .playbackUnconfirmed:
            return "Notch Sixty could not confirm that playback was paused. Stop Notch Sixty and try again."
        case .levelUnsteady:
            return "The room got louder or quieter during the check. Wait for a steady moment and try again."
        case .spectrumUnsteady:
            return "The room sound kept changing during the check. Wait for a steady moment and try again."
        case .microphoneRequired:
            return "Choose a microphone first."
        case .microphonePermissionRequired:
            return "Notch Sixty needs microphone access to measure the room."
        case .interrupted:
            return "The check stopped before it finished. Try again."
        }
    }
}

/// Where the guided check is. `collecting` counts 0 to 1 over the 3 s window.
enum QuietBaselineCaptureState: Equatable, Sendable {
    case idle
    case collecting(progress: Double)
    case refused(QuietBaselineRefusal)
    case captured(Date)
}

/// Gathers one analysis window per poll and asks the core whether the run is a steady, quiet room. Swift only collects;
/// every statistic and rule is `n60_measure_baseline_steadiness`.
struct QuietBaselineCollector {
    enum Outcome: Equatable {
        case collecting(progress: Double)
        case refused(QuietBaselineRefusal)
        case steady(levelDBFS: Double, bands: [QuietBaselineRecord.Band])
    }

    let windowSeconds: Double
    private(set) var levels: [Double] = []
    private(set) var playbackPeaks: [Double] = []
    private var bandLevels: [Double] = []
    private var bandEdges: [AmbientSpectrumBand] = []

    init(windowSeconds: Double) {
        self.windowSeconds = windowSeconds
    }

    /// Adds one window. `playbackPeakDBFS` is -inf when the app is stopped, NaN when playback cannot be confirmed
    /// paused. A change in band layout (a new rate) restarts the run.
    mutating func add(levelDBFS: Double, spectrum: [AmbientSpectrumBand], playbackPeakDBFS: Double) -> Outcome {
        if spectrum.count != bandEdges.count
            || zip(spectrum, bandEdges).contains(where: { $0.centerFrequencyHz != $1.centerFrequencyHz }) {
            levels.removeAll()
            playbackPeaks.removeAll()
            bandLevels.removeAll()
            bandEdges = spectrum
        }
        levels.append(levelDBFS.isNaN ? -.infinity : levelDBFS)
        playbackPeaks.append(playbackPeakDBFS)
        bandLevels += spectrum.map { $0.levelDBFS.isNaN ? -.infinity : $0.levelDBFS }
        return evaluate()
    }

    private func evaluate() -> Outcome {
        let bandCount = bandEdges.count
        var level = 0.0
        var bandMeans = [Double](repeating: 0, count: bandCount)
        let verdict = levels.withUnsafeBufferPointer { l in
            playbackPeaks.withUnsafeBufferPointer { p in
                bandLevels.withUnsafeBufferPointer { b in
                    bandMeans.withUnsafeMutableBufferPointer { out in
                        n60_measure_baseline_steadiness(
                            l.baseAddress, p.baseAddress, UInt64(l.count), windowSeconds,
                            bandCount > 0 ? b.baseAddress : nil, UInt64(bandCount),
                            &level, bandCount > 0 ? out.baseAddress : nil, nil)
                    }
                }
            }
        }
        switch verdict {
        case N60_MEASURE_BASELINE_STEADY:
            let bands = zip(bandEdges, bandMeans).map {
                QuietBaselineRecord.Band(
                    lowerFrequencyHz: $0.lowerFrequencyHz, centerFrequencyHz: $0.centerFrequencyHz,
                    upperFrequencyHz: $0.upperFrequencyHz, levelDBFS: $1)
            }
            return .steady(levelDBFS: level, bands: bands)
        case N60_MEASURE_BASELINE_PLAYING:
            return .refused(.playing)
        case N60_MEASURE_BASELINE_TOO_SHORT:
            let needed = N60_MEASURE_BASELINE_REQUIRED_SECONDS / windowSeconds
            return .collecting(progress: min(Double(levels.count) / needed, 1))
        case N60_MEASURE_BASELINE_LEVEL_UNSTEADY:
            return .refused(.levelUnsteady)
        case N60_MEASURE_BASELINE_SPECTRUM_UNSTEADY:
            return .refused(.spectrumUnsteady)
        default:
            return .refused(.interrupted)
        }
    }
}
