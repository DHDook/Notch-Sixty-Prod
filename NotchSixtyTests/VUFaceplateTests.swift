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

    func testPassiveLineAndDisplayText() {
        XCTAssertEqual(VUFaceplateText.passiveLine(device: "DAC", sampleRate: 96_000, preset: "Music"), "DAC · 96 kHz · Music")
        XCTAssertEqual(VUFaceplateText.passiveLine(device: "DAC", sampleRate: 44_100, preset: nil), "DAC · 44.1 kHz")
        XCTAssertEqual(VUFaceplateText.passiveLine(device: nil, sampleRate: nil, preset: ""), "")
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
        XCTAssertEqual(VUFaceplateLayout.wideWidth, 1_150, accuracy: 1)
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
            let panel = VUFaceplatePanel(engine: engine, presetName: "Music", onHousingSize: { housing = $0 })
                .padding(pad).frame(width: window.width, alignment: .leading)
            let page = HostedPage(panel, size: window)
            page.settle()
            XCTAssertGreaterThan(housing.width, 0, "the housing laid out at \(window.width)")
            XCTAssertLessThanOrEqual(housing.width, window.width - 2 * pad + 0.5, "no horizontal overflow at \(window.width)")
            if let expected { XCTAssertEqual(housing.width, expected, accuracy: 1, "layout at \(window.width)") }
            if window.width >= 1_920 {
                XCTAssertLessThan(housing.height, 300, "the wide housing stays compact")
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
}
