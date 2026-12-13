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
        let up = VUMetersLeverModel.tip(isOn: true, length: 18)
        let down = VUMetersLeverModel.tip(isOn: false, length: 18)
        XCTAssertLessThan(up.y, 0, "on: the tip is above the pivot")
        XCTAssertGreaterThan(down.y, 0, "off: the tip is below the pivot")
        XCTAssertEqual(up.x, down.x, accuracy: 0.5, "same x in both states")
        for step in 0...10 {
            let mid = VUMetersLeverModel.tip(isOn: false, length: 18, progress: Double(step) / 10, flipping: true)
            XCTAssertEqual(mid.x, up.x, accuracy: 0.5, "no sideways drift at \(step)/10 of the flip")
        }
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

    // MARK: Scope, style switch, brand, removed elements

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

    func testFaceplateStyleFollowsOverridesAndClears() {
        // Default: follows the app.
        XCTAssertFalse(VUFaceplateStyle.isDark(appDark: false, stored: ""))
        XCTAssertTrue(VUFaceplateStyle.isDark(appDark: true, stored: ""))
        // Flipping the lever to the opposite of the app stores an override; the faceplate then shows it.
        XCTAssertEqual(VUFaceplateStyle.stored(settingDark: true, appDark: false), "dark")
        XCTAssertEqual(VUFaceplateStyle.stored(settingDark: false, appDark: true), "light")
        XCTAssertTrue(VUFaceplateStyle.isDark(appDark: false, stored: "dark"))
        XCTAssertFalse(VUFaceplateStyle.isDark(appDark: true, stored: "light"))
        // Flipping back to match the app clears it, so the faceplate follows the app again.
        XCTAssertEqual(VUFaceplateStyle.stored(settingDark: false, appDark: false), "")
        XCTAssertEqual(VUFaceplateStyle.stored(settingDark: true, appDark: true), "")
        XCTAssertTrue(VUFaceplateStyle.isDark(appDark: true, stored: VUFaceplateStyle.stored(settingDark: true, appDark: true)))
        // Lever up is light, down is dark, in both app appearances; flipping it stores or clears the override.
        for appDark in [false, true] {
            XCTAssertEqual(VUFaceplateStyle.leverUp(appDark: appDark, stored: ""), !appDark)
            let flipped = VUFaceplateStyle.stored(settingDark: !appDark, appDark: appDark)
            XCTAssertEqual(VUFaceplateStyle.leverUp(appDark: appDark, stored: flipped), appDark, "flipped lever shows the opposite")
            XCTAssertEqual(VUFaceplateStyle.stored(settingDark: appDark, appDark: appDark), "", "flipping back clears")
        }
        // An unknown stored value follows the app.
        XCTAssertTrue(VUFaceplateStyle.isDark(appDark: true, stored: "bogus"))
    }

    func testLogoUsesTheOppositeModesBodyColour() {
        let light = StereoSignatureVUPalette(darkAppearance: false), dark = StereoSignatureVUPalette(darkAppearance: true)
        func rgb(_ c: Color) -> [Double] {
            let n = NSColor(c).usingColorSpace(.sRGB)!
            return [Double(n.redComponent), Double(n.greenComponent), Double(n.blueComponent)]
        }
        XCTAssertEqual(rgb(light.logo), rgb(dark.housing[1]), "the champagne plate's logo is the espresso body colour")
        XCTAssertEqual(rgb(dark.logo), rgb(light.housing[1]), "the espresso plate's logo is the champagne body colour")
    }

    func testPlateColoursAreUnmatchedLikeTheDockIcon() {
        // The Dock icons are untagged PNGs drawn without colour matching; the plate must be too, or it reads lighter.
        for dark in [false, true] {
            let palette = StereoSignatureVUPalette(darkAppearance: dark)
            for colour in palette.housing + [palette.logo] {
                XCTAssertEqual(NSColor(colour).colorSpace, .deviceRGB, "dark \(dark)")
            }
        }
    }

    func testMeterFollowsTheFaceplateSwitchNotTheAppAppearance() {
        // A light plate in a dark app draws the light palette (espresso logo), and the reverse.
        XCTAssertFalse(StereoSignatureVUMeter.drawsDark(faceplateDark: false, appDark: true))
        XCTAssertTrue(StereoSignatureVUMeter.drawsDark(faceplateDark: true, appDark: false))
        XCTAssertTrue(StereoSignatureVUMeter.drawsDark(faceplateDark: nil, appDark: true))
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
            let style = try XCTUnwrap(centres[.style], "style lever at \(window.width)")
            let meters = try XCTUnwrap(centres[.meters], "meters lever at \(window.width)")
            XCTAssertEqual(style.x, style.width * VUFaceplateLayout.leftMeterCentre, accuracy: 1, "STYLE under the left meter at \(window.width)")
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

    func testFaderTrackLinesUpWithTheRightStackAndMarginsAreEqual() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        for window in [CGSize(width: 1_920, height: 1_000), CGSize(width: 1_280, height: 800)] {
            var fader = CGRect.zero, stack = CGRect.zero, readout = CGRect.zero, housing = CGSize.zero
            let panel = VUFaceplatePanel(engine: engine, onHousingSize: { housing = $0 },
                                         onWingFrames: { fader = $0; stack = $1 }, onReadoutFrame: { readout = $0 })
                .padding(DesignSpacing.xl.pt).frame(width: window.width, alignment: .leading)
            HostedPage(panel, size: window).settle()
            XCTAssertGreaterThan(stack.height, 0, "stack measured at \(window.width)")
            XCTAssertEqual(fader.minY, stack.minY, accuracy: 1, "tops line up at \(window.width)")
            XCTAssertEqual(fader.maxY, stack.maxY, accuracy: 1, "bottoms line up at \(window.width)")
            XCTAssertEqual(stack.height, VUFaceplateLayout.stackHeight, accuracy: 1)
            XCTAssertEqual(readout.minY, fader.minY + VUFaceplateLayout.readoutTopInset, accuracy: 1, "the readout's top is the VU window top at \(window.width)")
            XCTAssertEqual(readout.midX, VUFaceplateLayout.readoutCentreX, accuracy: 1, "readout centred between the fader and the left VU at \(window.width)")
            XCTAssertEqual(readout.midX - fader.maxX, VUFaceplateLayout.leftWindowMinX - readout.midX, accuracy: 1, "equal space each side at \(window.width)")
            XCTAssertEqual(readout.width, VUFaceplateLayout.readoutWidth, accuracy: 1, "fixed readout width")
            let top = stack.minY, bottom = housing.height - stack.maxY
            print("VU margins at \(window.width): top \(top), bottom \(bottom), housing \(housing.height)")
            XCTAssertEqual(top, bottom, accuracy: 1, "equal top and bottom margins at \(window.width)")
            XCTAssertGreaterThan(top, 8)
        }
    }

    func testReadoutNumberHasNoUnitAndFitsFixedBox() {
        // The unit is drawn inside the box by the display; the value text carries none, so nothing sits outside the box.
        for mode in [ApplicationVolumeStepResolution.standard] {
            let mapping = MasterVolumeFaderMapping(controlMode: .softwareDSP, storedStepResolution: mode.rawValue)
            for level in [0.0, 0.24, 1.0] {
                let text = mapping.displayValue(forLevel: level)
                XCTAssertFalse(text.contains("%") || text.lowercased().contains("db"), "\(text) carries no unit")
                let width = (text as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 15, weight: .medium)]).width
                    + (mapping.displayUnit as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 9, weight: .medium)]).width + 2
                XCTAssertLessThanOrEqual(width, VUFaceplateLayout.readoutWidth - 2 * VUFaceplateLayout.displayHorizontalPadding, "\(text)\(mapping.displayUnit) fits")
            }
        }
    }

    func testFocusCueShowsOnlyForKeyboardFocus() {
        XCTAssertTrue(VUFocusCue.shows(focused: true, pointerInitiated: false))
        XCTAssertFalse(VUFocusCue.shows(focused: true, pointerInitiated: true))
        XCTAssertFalse(VUFocusCue.shows(focused: false, pointerInitiated: false))
    }
}
