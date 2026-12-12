import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 I12: the VU faceplate wings. Fader mapping, lamps, the METERS lever, text and layout; plus the page hosted at
/// 1,280 x 800 and 1,920 x 1,000 (AGENTS.md section 13) with every control inside the page width.
@MainActor
final class VUFaceplateTests: XCTestCase {
    private let taper = MasterVolumeFaderMapping(decibelLinear: false, softwareControl: true)
    private let decibel = MasterVolumeFaderMapping(decibelLinear: true, softwareControl: true)

    func testFaderMappingMatchesTheMasterVolumeMappings() {
        for level in stride(from: 0.0, through: 1.0, by: 0.125) {
            XCTAssertEqual(taper.position(forLevel: level), level, accuracy: 1e-12)
            XCTAssertEqual(decibel.position(forLevel: level), MasterVolumeConfiguration.decibelFaderPosition(forLevel: level), accuracy: 1e-12)
            XCTAssertEqual(decibel.level(forPosition: decibel.position(forLevel: level)), level, accuracy: 1e-9)
        }
        XCTAssertEqual(taper.level(forPosition: 2), 1)
        XCTAssertEqual(decibel.level(forPosition: -1), 0)
    }

    func testStepModeSelectsTheMapping() {
        let db = ApplicationVolumeStepResolution.allCases.first { $0.usesDecibels }
        let percent = ApplicationVolumeStepResolution.allCases.first { !$0.usesDecibels }
        XCTAssertTrue(MasterVolumeFaderMapping(controlMode: .softwareDSP, storedStepResolution: db?.rawValue ?? 0).decibelLinear)
        XCTAssertFalse(MasterVolumeFaderMapping(controlMode: .softwareDSP, storedStepResolution: percent?.rawValue ?? 0).decibelLinear)
        XCTAssertFalse(MasterVolumeFaderMapping(controlMode: .device, storedStepResolution: db?.rawValue ?? 0).decibelLinear)
    }

    func testKeyAndScrollStepsMoveOnePositionStepAndClamp() {
        XCTAssertEqual(taper.level(afterSteps: 1, from: 0.5), 0.52, accuracy: 1e-12)
        XCTAssertEqual(taper.level(afterSteps: -1, from: 0.5), 0.48, accuracy: 1e-12)
        XCTAssertEqual(taper.level(afterSteps: 1, from: 1), 1)
        XCTAssertEqual(taper.level(afterSteps: -1, from: 0), 0)
        XCTAssertEqual(taper.level(afterScroll: 2, precise: false, from: 0.5), 0.51, accuracy: 1e-12)
        XCTAssertEqual(taper.level(afterScroll: -10, precise: true, from: 0.5), 0.495, accuracy: 1e-12)
        let up = decibel.level(afterSteps: 1, from: 0.5)
        XCTAssertEqual(decibel.position(forLevel: up), decibel.position(forLevel: 0.5) + MasterVolumeFaderMapping.keyStep, accuracy: 1e-9)
    }

    func testTypedValuesParseAsPercentOrDecibels() {
        XCTAssertEqual(taper.level(fromTyped: "40"), 0.4)
        XCTAssertEqual(taper.level(fromTyped: " 40 % "), 0.4)
        XCTAssertEqual(taper.level(fromTyped: "250"), 1)
        XCTAssertNil(taper.level(fromTyped: "loud"))
        let level = try! XCTUnwrap(decibel.level(fromTyped: "−12.0 dB"))
        XCTAssertEqual(MasterVolumeConfiguration.softwareTaperDB(forLevel: level) ?? 0, -12, accuracy: 1e-9)
        XCTAssertEqual(decibel.level(fromTyped: "+6"), 1)
    }

    func testReadouts() {
        XCTAssertEqual(taper.displayValue(forLevel: 0.5), "50")
        XCTAssertEqual(taper.displayUnit, "%")
        XCTAssertEqual(decibel.displayValue(forLevel: 1), "0.0")
        XCTAssertEqual(decibel.displayValue(forLevel: 0), "−∞")
        XCTAssertTrue(decibel.displayValue(forLevel: 0.5).hasPrefix("−"))
        XCTAssertEqual(decibel.displayUnit, "dB")
        XCTAssertEqual(taper.scaleMarks().count, VolumeFeedbackPresentation.faderTickPercents.count)
    }

    func testOverLampJumpsToFullAndFadesSlowly() {
        var lamp = VUFadingLamp(fadeSeconds: 2.5)
        lamp.update(overRangeCount: 0, truePeakDBTP: nil, elapsed: 0.05)
        XCTAssertEqual(lamp.brightness, 0)
        lamp.update(overRangeCount: 3, truePeakDBTP: nil, elapsed: 0.05)
        XCTAssertEqual(lamp.brightness, 1)
        lamp.update(overRangeCount: 3, truePeakDBTP: nil, elapsed: 1.25)
        XCTAssertEqual(lamp.brightness, 0.5, accuracy: 1e-9)
        lamp.update(overRangeCount: 3, truePeakDBTP: nil, elapsed: 5)
        XCTAssertEqual(lamp.brightness, 0)
        lamp.update(overRangeCount: 4, truePeakDBTP: nil, elapsed: 0.05)
        XCTAssertEqual(lamp.brightness, 1)
    }

    func testClipLampLatchesUntilCleared() {
        var clip = VUClipLamp()
        clip.update(overRangeCounts: [0, 0], truePeakDBTP: -3)
        XCTAssertFalse(clip.isLit)
        clip.update(overRangeCounts: [0, 2], truePeakDBTP: -3)
        XCTAssertTrue(clip.isLit)
        clip.update(overRangeCounts: [0, 2], truePeakDBTP: -3)
        XCTAssertTrue(clip.isLit, "stays lit with no new clips")
        clip.clear()
        XCTAssertFalse(clip.isLit)
        clip.update(overRangeCounts: [0, 2], truePeakDBTP: -3)
        XCTAssertFalse(clip.isLit, "old over-range samples do not re-latch")
        clip.update(overRangeCounts: [nil, nil], truePeakDBTP: 0.4)
        XCTAssertTrue(clip.isLit)
    }

    func testLeverClickToggleAndDragSetsThrowEnd() {
        XCTAssertFalse(VUMetersLeverModel.state(after: 0, from: true))
        XCTAssertTrue(VUMetersLeverModel.state(after: 2, from: false))
        XCTAssertTrue(VUMetersLeverModel.state(after: -20, from: false), "drag up is on")
        XCTAssertTrue(VUMetersLeverModel.state(after: -20, from: true))
        XCTAssertFalse(VUMetersLeverModel.state(after: 20, from: true), "drag down is off")
        XCTAssertFalse(VUMetersLeverModel.state(after: 20, from: false))
        XCTAssertEqual(VUMetersLeverModel.angle(isOn: true), 0)
        XCTAssertEqual(VUMetersLeverModel.angle(isOn: false), 180)
    }

    func testLeverIsBoundToTheMetersPreference() {
        let suite = "e38vu-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PreferenceKeys.vuMetersEnabled)
        var isOn = defaults.bool(forKey: PreferenceKeys.vuMetersEnabled)
        isOn = VUMetersLeverModel.state(after: 0, from: isOn)
        defaults.set(isOn, forKey: PreferenceKeys.vuMetersEnabled)
        XCTAssertFalse(defaults.bool(forKey: PreferenceKeys.vuMetersEnabled))
    }

    func testDisplayText() {
        XCTAssertEqual(VUFaceplateText.lufs(-14.26), "-14.3")
        XCTAssertEqual(VUFaceplateText.lufs(nil), "—")
        XCTAssertEqual(VUFaceplateText.truePeak(linearPeak: 0.5), "-6.0")
        XCTAssertEqual(VUFaceplateText.truePeak(linearPeak: 0), "—")
        XCTAssertEqual(VUFaceplateText.headroom(6.04), "6.0")
    }

    func testLayoutReflowsRightWingThenLeft() {
        XCTAssertEqual(VUFaceplateLayout.forWidth(1_500), .wide)
        XCTAssertEqual(VUFaceplateLayout.forWidth(VUFaceplateLayout.wideWidth), .wide)
        XCTAssertEqual(VUFaceplateLayout.forWidth(1_100), .rightBelow)
        XCTAssertEqual(VUFaceplateLayout.forWidth(VUFaceplateLayout.rightBelowWidth - 1), .bothBelow)
        XCTAssertEqual(VUFaceplateLayout.wideWidth, 764 + 2 * 212, accuracy: 1)
    }

    func testMuteReachesTheEngine() throws {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        try engine.setMasterMuted(true)
        XCTAssertTrue(engine.masterVolumeConfiguration.muted)
        try engine.setMasterMuted(false)
        XCTAssertFalse(engine.masterVolumeConfiguration.muted)
    }

    func testFaceplateFitsThePageAtEverySize() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        // Page content widths: the window less the page padding at the two owner sizes, and two narrow widths.
        let widths: [(window: CGSize, expected: Double?)] = [
            (CGSize(width: 1_280, height: 800), nil), (CGSize(width: 1_920, height: 1_000), VUFaceplateLayout.wideWidth),
            (CGSize(width: 1_100, height: 800), VUFaceplateLayout.rightBelowWidth), (CGSize(width: 760, height: 800), nil),
        ]
        for (window, expected) in widths {
            var housing = CGSize.zero
            let pad = DesignSpacing.xl.pt
            let panel = VUFaceplatePanel(engine: engine, onHousingSize: { housing = $0 })
                .padding(pad).frame(width: window.width, alignment: .leading)
            let page = HostedPage(panel, size: window)
            page.settle()
            XCTAssertGreaterThan(housing.width, 0, "the housing laid out at \(window.width)")
            XCTAssertLessThanOrEqual(housing.width, window.width - 2 * pad + 0.5, "no horizontal overflow at \(window.width)")
            if let expected { XCTAssertEqual(housing.width, expected, accuracy: 1, "layout at \(window.width)") }
            if window.width >= 1_920 {
                XCTAssertLessThan(housing.height, 340, "the wide housing stays compact")
            }
        }
    }

    func testDashboardGridHasNoSecondVolumeSlider() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let page = HostedPage(ProductionDashboardView(engine: engine), size: CGSize(width: 1_920, height: 1_000))
        XCTAssertFalse(page.has("Master volume", kind: .slider))
        for control in page.controls {
            let frame = control.view.convert(control.view.bounds, to: page.hosting)
            XCTAssertLessThanOrEqual(frame.maxX, 1_920.5, control.searchText)
        }
    }

    // MARK: Scope, power switch, brand, removed elements

    private func points(_ n: Int) -> [ProductionGoniometerPoint] {
        (0..<n).map { ProductionGoniometerPoint(x: Float($0) * 0.01, y: Float($0) * 0.02) }
    }

    func testScopeDemandFollowsRunningAndTheMetersSwitch() {
        let both = UInt32(N60_ANALYSIS_DEMAND_STEREO) | ProductionAnalysisDemand.loudness | ProductionAnalysisDemand.stereoViews
        XCTAssertEqual(VUScopeFeed.demand(running: true, metersOn: true), both)
        XCTAssertEqual(VUScopeFeed.demand(running: true, metersOn: false), 0)
        XCTAssertEqual(VUScopeFeed.demand(running: false, metersOn: true), 0)
        // The ledger holds the demand only between acquire and release (the panel's task ends when the page leaves).
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let ledger = ProductionMetersView.analysisDemandLedger(for: engine)
        let token = ledger.acquire(VUScopeFeed.demand(running: true, metersOn: true))
        XCTAssertEqual(ledger.effective & both, both)
        ledger.release(token)
        XCTAssertEqual(ledger.effective & UInt32(N60_ANALYSIS_DEMAND_STEREO), 0)
    }

    func testScopeDrawsTheGivenPointsAndFadesOldFrames() {
        let given = points(5)
        let screen = VUScope.screenPoints(given, radius: 50, center: CGPoint(x: 50, y: 50))
        XCTAssertEqual(screen.count, 5)
        XCTAssertEqual(screen[0], CGPoint(x: 50, y: 50))
        XCTAssertGreaterThan(screen[4].x, 50)   // positive x is right
        XCTAssertLessThan(screen[4].y, 50)      // positive y is up
        XCTAssertTrue(screen.allSatisfy { hypot($0.x - 50, $0.y - 50) <= 50 })
        var trail = VUScopeTrail()
        trail.push(points(4)); trail.push(points(6)); trail.push(points(6))   // an unchanged frame is not repeated
        XCTAssertEqual(trail.frames.count, 2)
        trail.push(points(7)); trail.push(points(8))
        XCTAssertEqual(trail.frames.count, VUScopeFeed.trailFrames)
        XCTAssertEqual(trail.opacity(at: trail.frames.count - 1), 1)
        XCTAssertLessThan(trail.opacity(at: 0), trail.opacity(at: 1))
        for _ in 0...VUScopeTrail.silenceHold { trail.push([]) }   // no signal for a while: blank
        XCTAssertTrue(trail.frames.isEmpty)
    }

    func testPowerSwitchStateAndBothWayBinding() async {
        XCTAssertTrue(VUPowerSwitch.isOn(.running))
        XCTAssertFalse(VUPowerSwitch.isOn(.idle))
        XCTAssertFalse(VUPowerSwitch.isOn(.failed))
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        XCTAssertEqual(engine.lifecycleState, .idle)
        var started = 0
        var errors: [String?] = []
        // On from idle takes the toolbar's start path.
        await VUPowerSwitch.set(true, engine: engine, start: { started += 1 }, onError: { errors.append($0) })
        XCTAssertEqual(started, 1)
        // Off when not running does nothing (it never quits and never starts).
        await VUPowerSwitch.set(false, engine: engine, start: { started += 1 }, onError: { errors.append($0) })
        XCTAssertEqual(started, 1)
        // A refused start reports its error and leaves the state to the engine.
        struct Refused: LocalizedError { var errorDescription: String? { "no output" } }
        await VUPowerSwitch.set(true, engine: engine, start: { throw Refused() }, onError: { errors.append($0) })
        XCTAssertEqual(errors.last ?? nil, "no output")
        // The faceplate switch and the toolbar read the same state, so one flick updates the other.
        XCTAssertEqual(VUPowerSwitch.isOn(engine.lifecycleState), engine.lifecycleState == .running)
    }

    func testBrandFontFallsBackAndTracksWide() {
        XCTAssertEqual(VUFaceplateText.brandFontName, "Futura-Medium")
        XCTAssertEqual(VUFaceplateText.brandTracking(size: 20), 8, accuracy: 0.001)
        _ = VUFaceplateText.brandFont(size: 14, available: true)
        _ = VUFaceplateText.brandFont(size: 14, available: false)   // the system font
        XCTAssertEqual(VUFaceplateText.legend, "0 VU = −18 dBFS")
        XCTAssertEqual(VUFaceplateText.overLampTooltip, "Peak: lit on overs")
    }

    func testRemovedElementsAreAbsent() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let page = HostedPage(VUFaceplatePanel(engine: engine), size: CGSize(width: 1_920, height: 1_000))
        page.settle()
        for text in ["Loudness", "Peak lamps light on overs", "OUTPUT", "Output ·"] {
            XCTAssertFalse(page.has(text), "\(text) is gone")
        }
    }

    func testQuietInputStillGivesAVisibleTraceThroughTheCoreGain() {
        // A -40 dBFS near-mono tone, then -17 dBFS: both reach a visible radius on a 56 pt scope.
        for amplitude in [Float(0.01), Float(0.14)] {
            let l = (0..<256).map { amplitude * sin(0.2 * Float($0 + 1)) }
            let r = l.map { $0 * 0.9 }
            let raw = ProductionAnalysisMath.goniometerPoints(left: l, right: r)
            let gain = ScopeAutoGain()
            let drawn = gain.apply(raw)
            let screen = VUScope.screenPoints(drawn, radius: 56, center: .zero)
            let reach = screen.map { hypot($0.x, $0.y) }.max() ?? 0
            XCTAssertGreaterThan(reach, 12, "amplitude \(amplitude) draws a trace at least 12 pt out")
        }
        var follower: Float = 0
        let silent = [Float](repeating: 0, count: 8)
        let g = MeasurementCore.scopeGain(follower: &follower, x: silent, y: silent, elapsedSeconds: 0.1)
        XCTAssertLessThanOrEqual(g, Float(N60_MEASURE_SCOPE_MAX_GAIN) + 0.001, "silence is capped, so it stays dark")
        XCTAssertTrue(ScopeAutoGain().apply([]).isEmpty)
    }

    func testRightWingLabelsAndReadoutsFitTheirRows() {
        let inner = VUFaceplateLayout.rowWidth - 2 * VUFaceplateLayout.rowPadding
        let valueFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        let captionFont = NSFont.systemFont(ofSize: 8, weight: .semibold)
        var widest: CGFloat = 0
        for caption in ["LUFS-I", "PEAK", "HEADROOM"] {
            widest = max(widest, (caption as NSString).size(withAttributes: [.font: captionFont, .kern: 0.5]).width)
        }
        for text in ["−42.2", "-14.3", "−100.0", "+16.9"] {
            let width = (text as NSString).size(withAttributes: [.font: valueFont]).width
            XCTAssertLessThanOrEqual(widest + 4 + width, inner, "the longest label and \(text) share one row untruncated")
        }
        XCTAssertLessThanOrEqual(VUFaceplateLayout.rowWidth, VUFaceplateLayout.rightWingWidth)
        XCTAssertEqual(VUFaceplateLayout.wingWidth, VUFaceplateLayout.rightWingWidth, "balanced wings")
    }

    func testBatLeversSitUnderTheirMeters() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        for window in [CGSize(width: 1_920, height: 1_000), CGSize(width: 1_280, height: 800), CGSize(width: 760, height: 800)] {
            var centres: [VUBatKind: (x: CGFloat, width: CGFloat)] = [:]
            let panel = VUFaceplatePanel(engine: engine, onBatCentres: { kind, x, width in centres[kind] = (x, width) })
                .padding(DesignSpacing.xl.pt).frame(width: window.width, alignment: .leading)
            HostedPage(panel, size: window).settle()
            let power = try XCTUnwrap(centres[.power], "power lever at \(window.width)")
            let meters = try XCTUnwrap(centres[.meters], "meters lever at \(window.width)")
            XCTAssertEqual(power.x, power.width * VUFaceplateLayout.leftMeterCentre, accuracy: 1, "POWER under the left meter at \(window.width)")
            XCTAssertEqual(meters.x, meters.width * VUFaceplateLayout.rightMeterCentre, accuracy: 1, "METERS under the right meter at \(window.width)")
        }
    }

    func testSilentFramesHoldTheTraceBrieflyThenClearIt() {
        var trail = VUScopeTrail()
        trail.push(points(8))
        let zero = [ProductionGoniometerPoint(x: 0, y: 0)]
        for _ in 0..<VUScopeTrail.silenceHold { trail.push(zero) }
        XCTAssertFalse(trail.frames.isEmpty, "a short blank run does not flash the scope")
        trail.push(zero)
        XCTAssertTrue(trail.frames.isEmpty, "a long silent run clears it")
    }

    func testFocusCueShowsOnlyForKeyboardFocus() {
        XCTAssertTrue(VUFocusCue.shows(focused: true, pointerInitiated: false))
        XCTAssertFalse(VUFocusCue.shows(focused: true, pointerInitiated: true))
        XCTAssertFalse(VUFocusCue.shows(focused: false, pointerInitiated: false))
    }
}
