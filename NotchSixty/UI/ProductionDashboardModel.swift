import Foundation

// E12 S12 (behind `e12.dashboard-remote`): the Dashboard as a status page. `DashboardInputs` is a plain-value copy
// of the engine and profile state the page reads; `DashboardModel.make` turns it into every card, health item,
// attention item and now-playing line. Pure: no engine, no SwiftUI, so tests drive it with synthetic inputs.

/// Where a card or an attention button goes.
struct DashboardDestination: Equatable {
    var section: ProductionSection
    /// Meters page to open when `section` is `.meters` (nil keeps the page as it is).
    var metersPage: ProductionMetersPage?

    init(_ section: ProductionSection, metersPage: ProductionMetersPage? = nil) {
        self.section = section
        self.metersPage = metersPage
    }
}

/// What the program path looks like to the listener.
enum DashboardPath: Equatable {
    case stereoSpeakers
    case headphones
    case virtualHeadphones(layout: String)
    case multichannel(system: String)
}

struct DashboardRouting: Equatable {
    var speakers: Int
    var ways: Int
}

enum DashboardAcoustics: Equatable {
    case faulted
    case active(sources: Int)
    case transitioning(percent: Int)
    case ready
    case notSetUp
}

struct DashboardInputs: Equatable {
    var lifecycle: AudioLifecycleState = .idle
    var outputName: String?
    var sampleRate: Double?
    var volumeReadout = ""
    var muted = false
    var presetName = "Custom"
    var presetDirty = false
    /// E15 fills this in for an automatic switch (for example "Switched because AirPods connected").
    var switchReason: String?

    /// E12 S24: why processing was not resumed at launch; nil when nothing needs saying.
    var resumeNote: String?

    /// E23 S7c (E12 G69): what the overload step-down paused and why (`OverloadStepDownStatus.notice`); nil when nothing is.
    var overloadNotice: String?

    /// E38 I6: "Processing off: output silenced" or "Processing off: audio plays unprocessed"; nil while processing
    /// runs or with `e38.silence-when-off` off.
    var processingOff: String?

    /// E37 G28: a satellite DAC resamples by 200 ppm or more (`AudioIOEngine.clockDriftAlarm`); nil otherwise.
    var clockDriftAlarm: String?

    var path: DashboardPath = .stereoSpeakers
    /// Speaker count and way count when speaker routing is on; nil otherwise.
    var routing: DashboardRouting?
    var systemName = "Stereo"
    var bassManagementEnabled = false
    var crossoverHz = 80
    var crossoverName = ""

    /// E12 S15 (G20): why the calibration is out of date, in plain words; nil when it is current or none exists.
    var calibrationOutOfDate: String?
    /// E30 S3 (`e30.everyday`): the room correction's freshness note (reminder on and stale); nil otherwise.
    var correctionFreshnessNote: String?

    var eqBandCount = 0
    var eqPhaseName = ""
    var dynamicsNames: [String] = []
    var correctionEnabled = false
    var correctionFilterName: String?
    /// E10 S11: the seat preset the installed correction was made for; read-only here.
    var correctionSeatPresetName: String?
    var acoustics: DashboardAcoustics = .notSetUp
    /// E12 S22: one read-only line per Active Acoustics feature. Empty means the card shows the Room Treatment line only.
    var acousticsStatus: [AcousticsStatusLine] = []

    /// E8 S14: ways whose output or role is new since the user last confirmed the right driver sounded (programme audio is
    /// held while any remain), and ways silenced by mute or solo. Zero with `e8.active-commissioning` off.
    var unconfirmedWays = 0
    var mutedOrSoloedWays = 0

    var lastError: String?
    var failsafeMessage: String?
    /// E30: the software volume's full-level warning; nil when it does not apply or was dismissed.
    var softwareVolumeWarning: String?
    var eventsInLastDay = 0
    /// E38 S26: when the newest event in the last day last happened, and the newest event the user dismissed from the
    /// events banner (seconds since 1970). The banner stays hidden until an event newer than the dismissed one arrives.
    var newestEventTime: Double?
    var eventsDismissedThrough: Double?

    // Health: nil means the engine does not report it right now.
    var clippedSamples: UInt64 = 0
    var peakLimiterReductionDB: Float = 0
    var remainingHeadroomDB: Double?
    var meanLoad: Float?
    var peakLoad: Float?
    var dropoutEvents = 0
    var latencyMilliseconds: Double?
    /// Output device latency and I/O buffer in milliseconds (G71); nil when Core Audio does not report them.
    var deviceLatencyMilliseconds: Double?
    var bufferMilliseconds: Double?
    var integratedLUFS: Double?
    var truePeakDBTP: Double?
    /// E31 S3 (behind `e31.signal-path`): the lip-sync total; when set, the latency tile shows it instead of the G71 sum.
    var lipSync: SignalPathTotals?
}

struct DashboardCard: Identifiable, Equatable {
    var id: String
    var title: String
    var systemImage: String
    var isOn: Bool
    var line: String
    var destination: DashboardDestination
}

enum DashboardHealthState: Equatable { case good, warning, unreported }

struct DashboardHealthItem: Identifiable, Equatable {
    var id: String
    var title: String
    var value: String
    var state: DashboardHealthState
    /// The longer explanation, in the item's tooltip (E31 S3: the lip-sync hint of the added delay; E38 S56).
    var detail: String? = nil
    /// A few words shown small beside the value (the peak load).
    var note: String? = nil
}

enum DashboardAttentionKind: String, Equatable {
    case engineError, waitingForDevice, activeSpeakerFailsafe, calibrationOutOfDate, sessionEvents, resumeSkipped
    /// E30 S3: the room correction is old or the system changed since it was measured (reminder on).
    case correctionFreshness
    /// E8 S14 (E12 G70): the routing has ways nobody has identified yet, or ways are muted or soloed.
    case routingUnconfirmed, waysMutedOrSoloed
    /// E23 S7c (E12 G69): the engine missed its deadline and optional stages were paused (or a treatment was stopped).
    case processingOverload
    /// E30: macOS also plays to the output, and only the app turns it down. Informs; locks nothing.
    case softwareVolume
    /// E37 G28: a satellite DAC's clock differs from the master by an implausible amount (wrong nominal rate).
    case implausibleClockDrift
}

struct DashboardAttentionItem: Identifiable, Equatable {
    var kind: DashboardAttentionKind
    var id: String { kind.rawValue }
    var text: String
    var buttonTitle: String
    var destination: DashboardDestination
    var isWarning: Bool
    /// E38 S26: the events summary can be dismissed, and (E30) the full-level warning; every other item needs action.
    var isDismissible: Bool { kind == .sessionEvents || kind == .softwareVolume }
}

struct DashboardNowPlaying: Equatable {
    var title: String
    var unsavedMark: Bool
    var reason: String?
    var output: String
    var sampleRate: String
    var volume: String
    /// E38 I6: the processing-off status line; nil when there is none.
    var processingOff: String? = nil
}

struct DashboardState: Equatable {
    var nowPlaying: DashboardNowPlaying
    var attention: [DashboardAttentionItem]
    var health: [DashboardHealthItem]
    var cards: [DashboardCard]
    var needsOutput: Bool
}

enum DashboardModel {
    static let maxDynamicsNames = 3
    static let warnLoad: Float = 0.7
    static let warnHeadroomDB = 1.0

    static func make(_ i: DashboardInputs) -> DashboardState {
        DashboardState(
            nowPlaying: nowPlaying(i), attention: attention(i), health: health(i), cards: cards(i),
            needsOutput: i.outputName == nil)
    }

    // MARK: Now playing

    static func nowPlaying(_ i: DashboardInputs) -> DashboardNowPlaying {
        DashboardNowPlaying(
            title: i.presetName, unsavedMark: i.presetDirty, reason: i.switchReason,
            output: i.outputName ?? "No output chosen", sampleRate: sampleRateText(i.sampleRate),
            volume: i.muted ? "Muted" : i.volumeReadout, processingOff: i.processingOff)
    }

    static func sampleRateText(_ rate: Double?) -> String {
        guard let rate, rate > 0 else { return "—" }
        let khz = rate / 1_000
        return khz.rounded() == khz ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz)
    }

    // MARK: Attention (one fixed place, most urgent first)

    static func attention(_ i: DashboardInputs) -> [DashboardAttentionItem] {
        var items: [DashboardAttentionItem] = []
        if let message = i.failsafeMessage {
            items.append(.init(
                kind: .activeSpeakerFailsafe, text: message, buttonTitle: "Open Speakers",
                destination: .init(.speakers), isWarning: true))
        }
        if let warning = i.softwareVolumeWarning {
            items.append(.init(
                kind: .softwareVolume, text: warning, buttonTitle: "", destination: .init(.speakers), isWarning: true))
        }
        if i.lifecycle == .recoveringOutput {
            let name = i.outputName ?? "the output device"
            items.append(.init(
                kind: .waitingForDevice, text: "Waiting for \(name) to come back.",
                buttonTitle: "Open Speakers", destination: .init(.speakers), isWarning: true))
        }
        if let note = i.resumeNote, i.lifecycle != .running {
            items.append(.init(
                kind: .resumeSkipped, text: note, buttonTitle: "Open Speakers",
                destination: .init(.speakers), isWarning: false))
        }
        // E30: never a second banner with the words of one already shown.
        if let error = i.lastError, !error.isEmpty, !items.contains(where: { $0.text == error }) {
            items.append(.init(
                kind: .engineError, text: error, buttonTitle: "See Transport",
                destination: .init(.meters, metersPage: .transport), isWarning: true))
        }
        if let notice = i.overloadNotice, !notice.isEmpty {
            items.append(.init(
                kind: .processingOverload, text: notice, buttonTitle: "See Transport",
                destination: .init(.meters, metersPage: .transport), isWarning: true))
        }
        if let alarm = i.clockDriftAlarm, !alarm.isEmpty {
            items.append(.init(
                kind: .implausibleClockDrift, text: alarm, buttonTitle: "See Transport",
                destination: .init(.meters, metersPage: .transport), isWarning: true))
        }
        if i.unconfirmedWays > 0 {
            let n = i.unconfirmedWays
            items.append(.init(
                kind: .routingUnconfirmed,
                text: "Program audio is held: \(n) \(n == 1 ? "driver has" : "drivers have") not been identified since the routing changed.",
                buttonTitle: "Open Speakers", destination: .init(.speakers), isWarning: true))
        }
        if i.mutedOrSoloedWays > 0 {
            let n = i.mutedOrSoloedWays
            items.append(.init(
                kind: .waysMutedOrSoloed, text: "\(n) \(n == 1 ? "driver is" : "drivers are") silenced by mute or solo.",
                buttonTitle: "Open Speakers", destination: .init(.speakers), isWarning: false))
        }
        if let reason = i.calibrationOutOfDate {
            items.append(.init(
                kind: .calibrationOutOfDate, text: "The calibration may be out of date: \(reason).",
                buttonTitle: "Open System", destination: .init(.system), isWarning: false))
        }
        if let note = i.correctionFreshnessNote {
            items.append(.init(
                kind: .correctionFreshness, text: note, buttonTitle: "Open Room Correction",
                destination: .init(.roomCorrection), isWarning: false))
        }
        if i.eventsInLastDay > 0, !eventsBannerDismissed(i) {
            let n = i.eventsInLastDay
            items.append(.init(
                kind: .sessionEvents, text: "\(n) \(n == 1 ? "event" : "events") in the last day.",
                buttonTitle: "See History", destination: .init(.meters, metersPage: .transport), isWarning: false))
        }
        return items
    }

    /// E38 S26: true when the user dismissed the events banner and no newer event has arrived since.
    static func eventsBannerDismissed(_ i: DashboardInputs) -> Bool {
        guard let dismissed = i.eventsDismissedThrough else { return false }
        guard let newest = i.newestEventTime else { return true }
        return newest <= dismissed
    }

    // MARK: Health strip

    static func health(_ i: DashboardInputs) -> [DashboardHealthItem] {
        var items: [DashboardHealthItem] = []
        items.append(.init(
            id: "clipping", title: "Clipping",
            value: i.clippedSamples == 0 ? "None" : "\(i.clippedSamples) samples",
            state: i.clippedSamples == 0 ? .good : .warning))
        items.append(.init(
            id: "limiter", title: "Limiter",
            value: i.peakLimiterReductionDB > 0.05 ? String(format: "Up to %.1f dB", Double(i.peakLimiterReductionDB)) : "Not needed",
            state: i.peakLimiterReductionDB > 3 ? .warning : .good))
        if let headroom = i.remainingHeadroomDB {
            items.append(.init(
                id: "headroom", title: "Headroom", value: String(format: "%.1f dB", headroom),
                state: headroom < warnHeadroomDB ? .warning : .good))
        } else {
            items.append(.init(id: "headroom", title: "Headroom", value: "—", state: .unreported))
        }
        if let mean = i.meanLoad, let peak = i.peakLoad {
            items.append(.init(
                id: "load", title: "Processing load",
                value: String(format: "%.0f%%", Double(mean) * 100),
                state: peak > warnLoad ? .warning : .good, note: String(format: "peak %.0f%%", Double(peak) * 100)))
        } else {
            items.append(.init(id: "load", title: "Processing load", value: "Not reported", state: .unreported))
        }
        items.append(.init(
            id: "dropouts", title: "Dropouts", value: i.dropoutEvents == 0 ? "None" : "\(i.dropoutEvents)",
            state: i.dropoutEvents == 0 ? .good : .warning))
        if let lipSync = i.lipSync {
            // E31 S3: "added by Notch Sixty" (Q6), with "to the speaker" and the hint on the line below.
            let speaker = lipSync.toSpeakerSeconds.map { "To the speaker \(SignalPathTotals.milliseconds($0)). " } ?? ""
            items.append(.init(
                id: "latency", title: "Added delay", value: lipSync.addedText, state: .good, detail: speaker + lipSync.shortHint))
        } else if let ms = i.latencyMilliseconds {
            if let device = i.deviceLatencyMilliseconds, let buffer = i.bufferMilliseconds {
                // G71: processing plus the output device's own latency and its I/O buffer.
                items.append(.init(
                    id: "latency", title: "Total latency", value: String(format: "%.1f ms", ms + device + buffer), state: .good))
            } else {
                items.append(.init(id: "latency", title: "Processing latency", value: String(format: "%.1f ms", ms), state: .good))
            }
        } else {
            items.append(.init(id: "latency", title: "Total latency", value: "—", state: .unreported))
        }
        return items
    }

    // MARK: Cards

    static func cards(_ i: DashboardInputs) -> [DashboardCard] {
        let running = i.lifecycle == .running
        return [
            DashboardCard(
                id: "path", title: "Playback Path", systemImage: "point.3.connected.trianglepath.dotted",
                isOn: running, line: pathLine(i.path), destination: .init(.system)),
            DashboardCard(
                id: "eq", title: "Equalizer", systemImage: "slider.horizontal.3", isOn: i.eqBandCount > 0,
                line: i.eqBandCount == 0 ? "No bands in use" : "\(i.eqBandCount) \(i.eqBandCount == 1 ? "band" : "bands") · \(i.eqPhaseName)",
                destination: .init(.equalizer)),
            DashboardCard(
                id: "dynamics", title: "Dynamics", systemImage: "waveform.path.ecg",
                isOn: !i.dynamicsNames.isEmpty, line: dynamicsLine(i.dynamicsNames), destination: .init(.dynamics)),
            DashboardCard(
                id: "speakers", title: "Speakers", systemImage: "hifispeaker.2.fill",
                isOn: i.routing != nil || i.bassManagementEnabled, line: speakersLine(i),
                destination: .init(.speakers)),
            DashboardCard(
                id: "correction", title: "Room Correction", systemImage: "waveform.badge.magnifyingglass",
                isOn: i.correctionEnabled, line: correctionLine(i), destination: .init(.roomCorrection)),
            DashboardCard(
                id: "acoustics", title: "Active Acoustics", systemImage: "waveform.and.mic",
                isOn: i.acousticsStatus.isEmpty
                    ? { if case .active = i.acoustics { return true } else { return false } }()
                    : i.acousticsStatus.contains { $0.isOn },
                line: i.acousticsStatus.isEmpty
                    ? acousticsLine(i.acoustics)
                    : i.acousticsStatus.map { "\($0.title): \($0.text)" }.joined(separator: "\n"),
                destination: .init(.activeAcoustics)),
        ]
    }

    static func pathLine(_ path: DashboardPath) -> String {
        switch path {
        case .stereoSpeakers: return "Stereo speakers"
        case .headphones: return "Headphones · Stereo"
        case .virtualHeadphones(let layout): return "Virtual \(layout) → Headphones"
        case .multichannel(let system): return system
        }
    }

    /// At most three names, then "and N more".
    static func dynamicsLine(_ names: [String]) -> String {
        guard !names.isEmpty else { return "Nothing switched on" }
        let shown = names.prefix(maxDynamicsNames).joined(separator: " · ")
        let more = names.count - maxDynamicsNames
        return more > 0 ? "\(shown) and \(more) more" : shown
    }

    static func speakersLine(_ i: DashboardInputs) -> String {
        if let routing = i.routing {
            let s = routing.speakers, w = routing.ways
            return "\(s) \(s == 1 ? "speaker" : "speakers") · \(w) \(w == 1 ? "way" : "ways")"
        }
        guard i.bassManagementEnabled else { return "\(i.systemName) · Bass management off" }
        return "\(i.systemName) · \(i.crossoverHz) Hz \(i.crossoverName)"
    }

    static func correctionLine(_ i: DashboardInputs) -> String {
        if i.correctionEnabled, let preset = i.correctionSeatPresetName { return "Seat preset: \(preset)" }
        if i.correctionEnabled { return i.correctionFilterName ?? "On" }
        if let name = i.correctionFilterName { return "\(name) is loaded but off" }
        return "No correction measured yet"
    }

    static func acousticsLine(_ a: DashboardAcoustics) -> String {
        switch a {
        case .faulted: return "Stopped safely after a problem"
        case .active(let sources): return "On · \(sources) \(sources == 1 ? "source" : "sources")"
        case .transitioning(let percent): return "Changing · \(percent)%"
        case .ready: return "Ready, not reducing noise yet"
        case .notSetUp: return "Not set up"
        }
    }

    // MARK: Volume text (the Dashboard shows the level as a number; the menu bar owns the control)

    static func volumeReadout(level: Double, softwareControl: Bool, usesDecibels: Bool) -> String {
        if softwareControl, usesDecibels {
            return VolumeFeedbackPresentation.decibelReadout(
                MasterVolumeConfiguration.softwareTaperDB(forLevel: level), alwaysTenths: true)
        }
        let percent = String(format: "%.1f%%", level * 100)
        guard softwareControl else { return percent }
        guard let db = MasterVolumeConfiguration.softwareTaperDB(forLevel: level) else { return percent + " · −∞ dB" }
        return percent + String(format: " · %.1f dB", db)
    }

    /// Short readouts for the VU meter's loudness line.
    static func lufsText(_ value: Double?) -> String { value.map { String(format: "%.1f LUFS", $0) } ?? "—" }
    static func truePeakText(_ value: Double?) -> String { value.map { String(format: "%.1f dBTP", $0) } ?? "—" }
}
