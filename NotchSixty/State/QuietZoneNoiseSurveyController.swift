import Combine
import Foundation

/// Collects the ambient spectrum over time into the per-band level, spread and floor that
/// `QuietZoneNoiseSurvey` needs (E4 S28). Pure value logic; no timers, no audio-thread use.
struct QuietZoneNoiseSurveyAccumulator: Equatable {
    /// Snapshots kept per band (the ambient monitor publishes about once a second).
    static let windowCount = 60
    /// Fewest snapshots before a survey is offered, so spread and floor mean something.
    static let minimumCount = 8

    private var history: [Double: [Double]] = [:]
    private(set) var count = 0

    mutating func ingest(_ spectrum: [AmbientSpectrumBand]) {
        guard !spectrum.isEmpty else { return }
        for band in spectrum where band.levelDBFS.isFinite {
            var values = history[band.centerFrequencyHz, default: []]
            values.append(band.levelDBFS)
            if values.count > Self.windowCount { values.removeFirst(values.count - Self.windowCount) }
            history[band.centerFrequencyHz] = values
        }
        count = min(count + 1, Self.windowCount)
    }

    mutating func reset() {
        history.removeAll()
        count = 0
    }

    var isReady: Bool { count >= Self.minimumCount }

    /// Only an OK status from the core gives usable floors; an allocation failure must not become floor = mean.
    static func floorsUsable(coreStatus: Int32) -> Bool { coreStatus == N60_ANC_DESIGN_OK }

    /// Bands in dB. `offsetDB` converts dBFS to dB SPL (0 when the microphone is not calibrated).
    /// The floor is the median level of the other bands within an octave: a steady tone stands out
    /// from its surroundings, while a broad rumble has no excess over its own neighbours.
    /// nil when the core could not compute the floors: the survey is unusable, which is not the same as "no noise".
    func bands(offsetDB: Double) -> [QuietZoneSurveyBand]? {
        // E21 S15 part 3l: the band statistics and the octave-neighbour floor run in the core.
        var stats: [(f: Double, mean: Double, spread: Double)] = []
        for (centerHz, values) in history where values.count >= Self.minimumCount {
            var mean = 0.0, spread = 0.0
            n60_anc_mean_spread(values, UInt32(values.count), &mean, &spread)
            stats.append((centerHz, mean, spread))
        }
        stats.sort { $0.f < $1.f }
        var floors = [Double](repeating: 0, count: stats.count)
        // A failed scratch allocation leaves the survey unusable (E21 S15 part 3p: reported as such, never as a
        // quiet room with no bands).
        let status = n60_anc_noise_floors(stats.map(\.f), stats.map(\.mean), UInt32(stats.count), &floors)
        if !Self.floorsUsable(coreStatus: status) { return nil }
        return stats.indices.map { i in
            QuietZoneSurveyBand(
                centerHz: stats[i].f, levelDB: stats[i].mean + offsetDB,
                spreadDB: stats[i].spread, floorDB: floors[i] + offsetDB)
        }
    }
}

/// Holds the latest noise survey for the Quiet Zone card and the measurement report.
/// Measurement only: it never plays anything and is never read by the arm path.
@MainActor
final class QuietZoneNoiseSurveyController: ObservableObject {
    @Published private(set) var report: QuietZoneNoiseSurveyReport?
    /// False when the microphone has no dBFS-to-SPL calibration: figures are then relative.
    @Published private(set) var isCalibratedToSPL = false
    @Published private(set) var snapshotCount = 0

    private var accumulator = QuietZoneNoiseSurveyAccumulator()
    private var cancellable: AnyCancellable?
    private var splOffsetDB: Double?
    private var coherenceCancellable: AnyCancellable?
    /// Mean coherence of the design survey over the cancellation band, or nil when none was measured.
    @Published private(set) var broadbandCoherence: Double?

    static let coherenceBandHz: ClosedRange<Double> = 25...150

    /// Mean of the band coherences inside 25-150 Hz; nil when there is no finite band there.
    static func broadbandCoherence(of survey: QuietZoneFeedForwardDesignSurvey?) -> Double? {
        guard let survey else { return nil }
        let values = survey.bands
            .filter { coherenceBandHz.contains($0.frequencyHz) && $0.coherence.isFinite }
            .map { min(max($0.coherence, 0), 1) }
        guard !values.isEmpty else { return nil }
        return n60_measure_mean(values, UInt64(values.count))
    }

    func attach(to feedForward: QuietZoneFeedForwardSurveyController) {
        coherenceCancellable = feedForward.$survey
            .sink { [weak self] survey in self?.setCoherence(Self.broadbandCoherence(of: survey)) }
    }

    func setCoherence(_ value: Double?) {
        broadbandCoherence = value
        refreshReport()
    }

    func attach(to ambient: AmbientCompensationController) {
        cancellable = ambient.$latestAnalysis
            .compactMap { $0 }
            .sink { [weak self] snapshot in self?.ingest(snapshot) }
    }

    func ingest(_ snapshot: AmbientAnalysisSnapshot) {
        // The snapshot carries SPL for the whole ambient level; the offset is SPL minus dBFS.
        if let spl = snapshot.ambientLevelDBSPL, snapshot.ambientLevelDBFS.isFinite {
            splOffsetDB = spl - snapshot.ambientLevelDBFS
        } else {
            splOffsetDB = nil
        }
        accumulator.ingest(snapshot.spectrum)
        snapshotCount = accumulator.count
        isCalibratedToSPL = splOffsetDB != nil
        refreshReport()
    }

    private func refreshReport() {
        report = accumulator.isReady
            ? QuietZoneNoiseSurvey.report(
                bands: accumulator.bands(offsetDB: splOffsetDB ?? 0), coherence: broadbandCoherence)
            : nil
    }

    func reset() {
        accumulator.reset()
        report = nil
        snapshotCount = 0
    }
}
