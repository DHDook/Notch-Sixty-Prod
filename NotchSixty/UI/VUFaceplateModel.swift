import AppKit
import SwiftUI
import Foundation

// E38 I12 (owner, 12 Dec 2026): the pure state behind the VU faceplate wings. UI mapping and presentation only: no audio
// or design maths here. The fader reuses the master volume mappings in `MasterVolumeConfiguration`; the lamps reuse
// `MeterClipLatch`. The views are in `VUFaceplateViews.swift`.

/// How the master volume fader maps a position to a level, and how the level reads out. One place for the Dashboard's
/// fader mapping: loudness taper (position is the level) or dB-linear in the dB step modes.
struct MasterVolumeFaderMapping: Equatable {
    var decibelLinear: Bool
    /// True when the app's own software volume applies (a device-controlled output reads out a percentage only).
    var softwareControl: Bool

    init(decibelLinear: Bool, softwareControl: Bool) {
        self.decibelLinear = decibelLinear
        self.softwareControl = softwareControl
    }

    init(controlMode: MasterVolumeControlMode, storedStepResolution: Int) {
        let software = controlMode == .softwareDSP
        self.init(
            decibelLinear: software && ApplicationVolumeStepResolution(storedValue: storedStepResolution)?.usesDecibels == true,
            softwareControl: software)
    }

    func position(forLevel level: Double) -> Double {
        decibelLinear ? MasterVolumeConfiguration.decibelFaderPosition(forLevel: level) : level
    }

    func level(forPosition position: Double) -> Double {
        let clamped = min(max(position.isFinite ? position : 0, 0), 1)
        return decibelLinear ? MasterVolumeConfiguration.level(forDecibelFaderPosition: clamped) : clamped
    }

    func readout(forLevel level: Double) -> String {
        DashboardModel.volumeReadout(level: level, softwareControl: softwareControl, usesDecibels: decibelLinear)
    }

    /// The short amber readout: dB on the dB fader, percent otherwise (the unit is engraved beside it).
    func displayValue(forLevel level: Double) -> String {
        if decibelLinear {
            guard let db = MasterVolumeConfiguration.softwareTaperDB(forLevel: level) else { return "−∞" }
            let rounded = (db * 10).rounded() / 10
            return rounded == 0 ? "0.0" : String(format: "−%.1f", abs(rounded))
        }
        return String(format: "%.0f", (level * 100).rounded())
    }

    var displayUnit: String { decibelLinear ? "dB" : "%" }

    /// A typed value: dB (zero or below) on the dB fader, percent otherwise. Nil when it is not a number.
    func level(fromTyped text: String) -> Double? {
        var cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-")
        for suffix in ["db", "%"] where cleaned.lowercased().hasSuffix(suffix) {
            cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        }
        guard let value = Double(cleaned), value.isFinite else { return nil }
        if decibelLinear {
            return MasterVolumeConfiguration.level(forSoftwareTaperDB: min(value, 0))
        }
        return min(max(value / 100, 0), 1)
    }

    static let keyStep = 0.02
    static let scrollStepPerLine = 0.005
    static let scrollStepPerPoint = 0.0005

    /// The level after an arrow-key step (`direction` is +1 or −1) or a fine scroll.
    func level(afterSteps direction: Int, from level: Double) -> Double {
        self.level(forPosition: position(forLevel: level) + Double(direction) * Self.keyStep)
    }

    func level(afterScroll delta: Double, precise: Bool, from level: Double) -> Double {
        let step = precise ? Self.scrollStepPerPoint : Self.scrollStepPerLine
        return self.level(forPosition: position(forLevel: level) + delta * step)
    }

    /// Scale marks on the fader, label and position (0 bottom, 1 top).
    func scaleMarks() -> [(label: String, position: Double)] {
        guard decibelLinear else {
            return VolumeFeedbackPresentation.faderTickPercents.map { ("\($0)", Double($0) / 100) }
        }
        return [(VolumeFeedbackPresentation.faderTickLabel(nil), 0)]
            + VolumeFeedbackPresentation.decibelFaderTickDecibels.reversed().map {
                (
                    VolumeFeedbackPresentation.faderTickLabel($0),
                    MasterVolumeConfiguration.decibelFaderPosition(
                        forLevel: MasterVolumeConfiguration.level(forSoftwareTaperDB: $0))
                )
            }
    }
}

/// A lamp that jumps to full on an event and fades slowly: the per-channel over lamp (slow) and the Limit lamp (quick).
struct VUFadingLamp: Equatable {
    private(set) var brightness = 0.0
    private var latch = MeterClipLatch()
    let fadeSeconds: Double

    init(fadeSeconds: Double) { self.fadeSeconds = fadeSeconds }

    /// One poll: `overRangeCount` and `truePeakDBTP` as the clip latch takes them; `elapsed` seconds since the last poll.
    mutating func update(overRangeCount: UInt64?, truePeakDBTP: Double?, elapsed: Double) {
        latch.update(overRangeCount: overRangeCount, truePeakDBTP: truePeakDBTP)
        if latch.isLatched {
            brightness = 1
            latch.reset()
        } else {
            fade(elapsed)
        }
    }

    mutating func light() { brightness = 1 }

    mutating func fade(_ elapsed: Double) {
        brightness = max(0, brightness - elapsed / fadeSeconds)
    }

    mutating func clear() {
        brightness = 0
        latch.reset()
    }
}

/// The right wing's Clip lamp: latched on any over-range sample (per channel) or true peak above 0 dBTP, until it is clicked.
struct VUClipLamp: Equatable {
    private var channels: [MeterClipLatch] = []
    private var truePeak = MeterClipLatch()
    var isLit: Bool { truePeak.isLatched || channels.contains { $0.isLatched } }

    mutating func update(overRangeCounts: [UInt64?], truePeakDBTP: Double?) {
        while channels.count < overRangeCounts.count { channels.append(MeterClipLatch()) }
        for (index, count) in overRangeCounts.enumerated() { channels[index].update(overRangeCount: count, truePeakDBTP: nil) }
        truePeak.update(overRangeCount: nil, truePeakDBTP: truePeakDBTP)
    }

    mutating func clear() {
        for index in channels.indices { channels[index].reset() }
        truePeak.reset()
    }
}

/// Text for the legends, the brand mark and the amber displays.
enum VUFaceplateText {
    /// The brand mark's font: Futura Medium (a system font on macOS), the system font when it is missing.
    static let brandFontName = "Futura-Medium"
    static func brandFont(size: CGFloat, available: Bool? = nil) -> Font {
        let has = available ?? (NSFont(name: brandFontName, size: size) != nil)
        return has ? .custom(brandFontName, size: size) : .system(size: size, weight: .medium)
    }
    /// Wide tracking: about 0.4 em.
    static func brandTracking(size: CGFloat) -> CGFloat { size * 0.4 }

    static let legend = "0 VU = −18 dBFS"
    static let overLampTooltip = "Peak: lit on overs"

    /// Display values without units (the unit is engraved under the display).
    static func lufs(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "—" }

    static func truePeak(linearPeak: Float) -> String {
        linearPeak > 0 ? String(format: "%.1f", 20 * log10(Double(linearPeak))) : "—"
    }

    static func headroom(_ decibels: Double?) -> String { decibels.map { String(format: "%.1f", $0) } ?? "—" }
}

/// How the faceplate lays out at a given width (AGENTS.md section 13): full width with both wings beside the meters;
/// below that the right wing moves under the meters; below that the left wing joins it. Housing height beside the
/// meters is unchanged; the strips add height only when the page is narrow.
enum VUFaceplateLayout: Equatable {
    case wide, rightBelow, bothBelow

    /// Both wings are the same width so the three columns balance around the centred VU pair.
    static let wingWidth = 212.0
    static let rightWingWidth = wingWidth
    /// The right wing's readout rows (the approved mockup's 132 x 22 cells scaled to the wing): label left, value right.
    static let displayHorizontalPadding = 6.0
    /// The two VU dials' centres as fractions of the meter width (the same numbers the meter draws with); the STYLE and
    /// METERS levers sit on these axes.
    static let leftMeterCentre = 0.263
    static let rightMeterCentre = 0.737
    /// The switch row under the meters: it overlaps the meter's empty bottom band, so the lever block (ON, lever, name) keeps a
    /// 16 pt margin to the housing edge and clears the legend and brand baseline above it.
    static let switchRowHeight = 84.0
    static let switchBlockHeight = 82.0
    static let switchBottomMargin = 16.0
    static let leverSpace = "vuLeverSpace"
    /// Both wings' content (the right stack: scope, rows, lamps; the left fader track) is this tall and sits centred in the
    /// housing, so the top and bottom margins are equal.
    static let scopeDiameter = 128.0
    static let scopeBlockHeight = scopeDiameter + 13      // the scope and its STEREO caption
    static let lampRowHeight = 12.0
    static let stackGap = 12.0
    static var stackHeight: Double { scopeBlockHeight + 3 * rowHeight + 2 * rowGap + lampRowHeight + 2 * stackGap }
    static let housingSpace = "vuHousingSpace"
    /// The volume readout box: fixed, so "100%" and "−60.0 dB" fit without it changing size.
    static let readoutWidth = 76.0
    static let rowWidth = 176.0
    /// Master volume column geometry (wing space). The fader column ends at `faderRight`; the left VU window starts at
    /// `leftWindowMinX`; the readout and caption are centred between them and their top lines up with the window tops.
    static let wingPadding = 16.0
    static let faderWidth = 66.0
    static let faderGap = 8.0
    static var faderRight: Double { wingPadding + faderWidth }
    private static var meterHeight: Double { meterWidth / 3.64 }
    /// The meter's unit (window size), as `StereoSignatureVUMeter` derives it.
    private static var meterUnit: Double { min(meterHeight / 1.10, meterWidth * 0.25) }
    static var leftWindowMinX: Double { wingWidth + meterWidth * leftMeterCentre - meterUnit * 1.64 / 2 }
    static var readoutCentreX: Double { (faderRight + leftWindowMinX) / 2 }
    static var readoutColumnStart: Double { faderRight + faderGap }
    static var readoutColumnWidth: Double { 2 * (readoutCentreX - readoutColumnStart) }
    /// Offset of the window top below the wings' top (the wings are centred against the taller meter column).
    static var readoutTopInset: Double { meterUnit * 0.15 - (meterHeight + switchRowHeight - stackHeight) / 2 }
    static let rowHeight = 24.0
    static let rowGap = 4.0
    static let rowPadding = 8.0
    static let meterWidth = 764.0
    static let wideWidth = meterWidth + wingWidth + rightWingWidth
    static let rightBelowWidth = meterWidth + wingWidth

    static func forWidth(_ width: Double) -> VUFaceplateLayout {
        if width >= wideWidth { return .wide }
        if width >= rightBelowWidth { return .rightBelow }
        return .bothBelow
    }
}

/// The faceplate's light or dark style (owner, 12 Dec 2026). By default it follows the app's appearance; the left bat flips it
/// to the opposite of the app, and flipping it back to match the app clears the override. UI setting only; never audio.
enum VUFaceplateStyle {
    /// The stored override: "" follows the app, "dark" or "light" forces that style.
    static func isDark(appDark: Bool, stored: String) -> Bool {
        switch stored {
        case "dark": return true
        case "light": return false
        default: return appDark
        }
    }

    /// The style lever is up when the faceplate is light and down when it is dark.
    static func leverUp(appDark: Bool, stored: String) -> Bool { !isDark(appDark: appDark, stored: stored) }

    /// The stored value after the lever is set to `dark`: matching the app clears the override.
    static func stored(settingDark dark: Bool, appDark: Bool) -> String {
        dark == appDark ? "" : (dark ? "dark" : "light")
    }
}

/// The stereo scope's feed: the analysis demand the dashboard holds, and the drawn trail. Drawing only; the points come from
/// the core's goniometer through `ProductionAnalysisWorker` (the Stereo page's feed).
enum VUScopeFeed {
    /// The analysis demand wanted: the stereo capture (goniometer) and loudness, only while processing runs and the METERS
    /// switch is on; zero otherwise (the panel's task also ends when the dashboard leaves the screen).
    static func demand(running: Bool, metersOn: Bool) -> UInt32 {
        running && metersOn
            ? UInt32(N60_ANALYSIS_DEMAND_STEREO) | ProductionAnalysisDemand.loudness | ProductionAnalysisDemand.stereoViews : 0
    }

    static let trailFrames = 4
}

/// A short phosphor persistence: the last few point sets, older ones dimmer. Drawing only.
struct VUScopeTrail: Equatable {
    private(set) var frames: [[ProductionGoniometerPoint]] = []

    private var emptyRun = 0
    /// Polls (at about 10 Hz) of dead-silent frames before the trace is cleared; one blank frame must not flash the scope.
    static let silenceHold = 3

    mutating func push(_ points: [ProductionGoniometerPoint]) {
        let silent = points.isEmpty || !points.contains { abs($0.x) > 1.0e-4 || abs($0.y) > 1.0e-4 }
        if silent {
            // Capped, so a long silence leaves the trail equal to itself and redraws nothing.
            emptyRun = min(emptyRun + 1, Self.silenceHold + 1)
            if emptyRun > Self.silenceHold { frames.removeAll() }
            return
        }
        emptyRun = 0
        if frames.last == points { return }
        frames.append(points)
        if frames.count > VUScopeFeed.trailFrames { frames.removeFirst(frames.count - VUScopeFeed.trailFrames) }
    }

    mutating func clear() { frames.removeAll(); emptyRun = 0 }

    /// Opacity of frame `index` (the newest is last): 1 for the newest, fading for older ones.
    func opacity(at index: Int) -> Double {
        let age = frames.count - 1 - index
        return max(0.12, 1 - 0.38 * Double(age))
    }
}

/// The fader's keyboard focus cue: a soft glow on the cap only when focus came from the keyboard, never after a click
/// (the system focus ring is off).
enum VUFocusCue {
    static func shows(focused: Bool, pointerInitiated: Bool) -> Bool { focused && !pointerInitiated }
}

/// The scope's display auto-gain state: the core's peak follower (`n60_measure_scope_gain`) plus the time of the last call.
/// A reference type so a drawing closure can advance it without publishing view state. Swift only multiplies the points.
final class ScopeAutoGain {
    private var follower: Float = 0
    private var last: Date?

    func reset() { follower = 0; last = nil }

    func apply(_ points: [ProductionGoniometerPoint], now: Date = Date()) -> [ProductionGoniometerPoint] {
        guard !points.isEmpty else { reset(); return points }
        let elapsed = last.map { min(max(now.timeIntervalSince($0), 0), 5) } ?? 0
        last = now
        let gain = MeasurementCore.scopeGain(
            follower: &follower, x: points.map(\.x), y: points.map(\.y), elapsedSeconds: elapsed)
        return points.map { ProductionGoniometerPoint(x: $0.x * gain, y: $0.y * gain) }
    }
}
