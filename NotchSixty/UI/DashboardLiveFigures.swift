import Combine
import Foundation
import Observation

/// E23 (G127): the Dashboard's and the faceplate's readings that move with the audio. Each is stored as it is shown and
/// assigned only when the shown value differs; a view that reads one redraws only for that one.
@MainActor
@Observable
final class DashboardLiveFigures {
    /// What the events banner needs from the event list.
    struct Events: Equatable {
        var count = 0
        var newest: Double?
    }

    private(set) var clipping = DashboardLiveFigures.unread("clipping")
    private(set) var limiter = DashboardLiveFigures.unread("limiter")
    private(set) var headroom = DashboardLiveFigures.unread("headroom")
    private(set) var load = DashboardLiveFigures.unread("load")
    private(set) var dropouts = DashboardLiveFigures.unread("dropouts")
    private(set) var latency = DashboardLiveFigures.unread("latency")
    /// The loudness line under the meters (shown with the faceplate off).
    private(set) var loudnessLine = ""
    private(set) var events = Events()
    /// The faceplate's three readouts.
    private(set) var faceplateLUFS = VUFaceplateText.lufs(nil)
    private(set) var faceplatePeak = VUFaceplateText.truePeak(linearPeak: 0)
    private(set) var faceplateHeadroom = VUFaceplateText.headroom(nil)
    /// Not observable on the engine: the page reads these so that a change redraws its attention lines.
    private(set) var clockDriftAlarm: String?
    private(set) var softwareVolumeWarning: String?

    @ObservationIgnored private var telemetry = DashboardTelemetry()
    @ObservationIgnored private var integratedLUFS: Double?
    @ObservationIgnored private weak var history: SessionEventHistory?
    @ObservationIgnored private var subscription: AnyCancellable?

    private static func unread(_ id: String) -> DashboardHealthItem {
        DashboardModel.health(DashboardInputs()).first { $0.id == id }!
    }

    /// Follows the session totals. Safe to repeat.
    func follow(_ history: SessionEventHistory) {
        if self.history !== history {
            self.history = history
            subscription = history.changed.sink { [weak self] in self?.refresh() }
        }
        refresh()
    }

    func apply(_ telemetry: DashboardTelemetry, clockDriftAlarm: String? = nil, softwareVolumeWarning: String? = nil) {
        self.telemetry = telemetry
        set(\.clockDriftAlarm, clockDriftAlarm)
        set(\.softwareVolumeWarning, softwareVolumeWarning)
        refresh()
    }

    /// The faceplate's own loudness reading (its meter loop, METERS on).
    func setFaceplateLUFS(_ value: Double?) {
        integratedLUFS = value
        set(\.faceplateLUFS, VUFaceplateText.lufs(value))
    }

    func refresh(now: Date = Date()) {
        var inputs = DashboardInputs()
        inputs.meanLoad = telemetry.meanLoad
        inputs.peakLoad = telemetry.peakLoad
        inputs.latencyMilliseconds = telemetry.latencyMilliseconds
        inputs.deviceLatencyMilliseconds = telemetry.deviceLatencyMilliseconds
        inputs.bufferMilliseconds = telemetry.bufferMilliseconds
        inputs.lipSync = telemetry.lipSync
        let health = history?.health ?? SessionHealthTotals()
        inputs.clippedSamples = health.clippedSamples
        inputs.peakLimiterReductionDB = health.peakLimiterReductionDB
        inputs.remainingHeadroomDB = health.remainingHeadroomDB
        inputs.dropoutEvents = history?.dropouts.events ?? 0
        for item in DashboardModel.health(inputs) {
            switch item.id {
            case "clipping": set(\.clipping, item)
            case "limiter": set(\.limiter, item)
            case "headroom": set(\.headroom, item)
            case "load": set(\.load, item)
            case "dropouts": set(\.dropouts, item)
            case "latency": set(\.latency, item)
            default: break
            }
        }
        let peak = health.peakOutputLinear
        let peakDB: Double? = peak > 0 ? 20 * log10(Double(peak)) : nil
        set(\.loudnessLine,
            "Integrated \(DashboardModel.lufsText(telemetry.integratedLUFS)) · Peak \(DashboardModel.truePeakText(peakDB)) since start")
        set(\.faceplatePeak, VUFaceplateText.truePeak(linearPeak: peak))
        set(\.faceplateHeadroom, VUFaceplateText.headroom(health.remainingHeadroomDB))
        let recent = history?.eventsSince(now.addingTimeInterval(-86_400)) ?? []
        set(\.events, Events(count: recent.count, newest: recent.map { $0.lastTime.timeIntervalSince1970 }.max()))
    }

    private func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<DashboardLiveFigures, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}

/// E23 (G127): counts view body evaluations for the tests; nothing in release builds.
enum ViewBodyProbe {
    #if DEBUG
    @MainActor static var counts: [String: Int]?
    @MainActor static func tick(_ name: String) { counts?[name, default: 0] += 1 }
    #else
    @MainActor static func tick(_ name: String) {}
    #endif
}
