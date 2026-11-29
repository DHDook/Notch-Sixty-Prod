import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E34 S7: `e34.design-language` graduated (AGENTS.md sections 11 and 12). End to end through production wiring with no
/// flag override: the shipped flag set resolves it on, the shell's sidebar uses the Playback / Setup / Tools groups, the
/// active style is the redesigned one, and every sidebar page, built the way the shell builds it, sits inside the shared
/// page container (content starts at the shared leading padding) at the minimum and the large window sizes.
/// Graduated means available: nothing here arms anything.
@MainActor
final class DesignLanguageGraduationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FeatureFlags().resetOverrides()
    }

    override func tearDown() {
        FeatureFlags().resetOverrides()
        super.tearDown()
    }

    private func skipWhenGraduatedFlagsAreForcedOff() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the nightly flags-off matrix forces graduated flags off; testFlagsOffPath covers that path")
    }

    func testFlagIsGraduatedInReleaseAndALaunchArgumentTurnsItOff() {
        XCTAssertTrue(FeatureFlag.all.contains(.designLanguage))
        XCTAssertTrue(FeatureFlag.designLanguage.graduated)
        let release = FeatureFlags(policy: .launchArgumentOnly, arguments: ["App"], environment: [:])
        XCTAssertTrue(release.isEnabled(.designLanguage))
        let off = FeatureFlags(policy: .launchArgumentOnly, arguments: ["App", "-NotchSixtyFeatures", "-e34.design-language"], environment: [:])
        XCTAssertFalse(off.isEnabled(.designLanguage))
    }

    /// The page each sidebar section shows, by the names `DesignSizesTests.allPages()` gives them.
    private static let pageForSection: [ProductionSection: String] = [
        .dashboard: "Dashboard", .dynamics: "Dynamics", .meters: "Meters", .system: "System overview",
        .speakers: "Speakers", .headphones: "Headphones", .speakerCalibration: "Speaker calibration",
        .measurementLab: "Measurement lab", .roomCorrection: "Room correction",
        .activeAcoustics: "Active Acoustics Quiet Zone", .roomAdvisor: "Room advisor",
        .blindListening: "Blind listening", .acousticResearch: "Acoustic research",
        .hardwareAcceptance: "Hardware acceptance", .plugins: "Plug-ins",
    ]

    func testEverySidebarPageBuildsFromTheSharedPartsWithNoFlagOverride() throws {
        try skipWhenGraduatedFlagsAreForcedOff()
        XCTAssertTrue(FeatureFlags().isEnabled(.designLanguage), "default on")
        XCTAssertEqual(DesignStyle.active, .redesigned)

        let groups = ProductionSection.sidebarGroups(designLanguage: FeatureFlags().isEnabled(.designLanguage))
        XCTAssertEqual(groups.map(\.title), ["Playback", "Setup", "Tools"])
        let shown = Set(groups.flatMap(\.sections) + [.dashboard])
        for section in shown where section != .equalizer {
            XCTAssertNotNil(Self.pageForSection[section], "\(section.title) has a page in the test")
        }

        let pages = Dictionary(uniqueKeysWithValues: DesignSizesTests.allPages().map { ($0.0, $0.1) })
        let padding = DesignSpacing.xl.pt
        for size in [CGSize(width: DesignSizesTests.minimumPageWidth, height: 800), CGSize(width: 1_280, height: 800),
                     CGSize(width: 1_920, height: 1_000)] {
            for section in shown where section != .equalizer {
                let name = try XCTUnwrap(Self.pageForSection[section])
                let view = try XCTUnwrap(pages[name], name)
                let page = HostedPage(view, size: size)
                let frames = page.controls.map { $0.view.convert($0.view.bounds, to: page.hosting) }
                guard !frames.isEmpty else { continue }
                XCTAssertGreaterThanOrEqual(frames.map(\.minX).min() ?? 0, padding - 0.5,
                                            "\(section.title) starts inside the shared page padding at \(size.width)")
                XCTAssertLessThanOrEqual(frames.map(\.maxX).max() ?? 0, size.width + 0.5, "\(section.title) fits \(size.width)")
            }
        }
    }

    func testTheEqualizerPageFitsAtTheMinimumEqualizerWindow() {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        // Equalizer minimum window 980 less the sidebar; channel-linked is the default mode.
        let page = HostedPage(ProductionEqualizerView(engine: engine, autoPreamp: EQAutoPreampController(engine: engine)),
                              size: CGSize(width: DesignSizesTests.minimumPageWidth, height: 800))
        for control in page.controls {
            let frame = control.view.convert(control.view.bounds, to: page.hosting)
            XCTAssertLessThanOrEqual(frame.maxX, DesignSizesTests.minimumPageWidth + 0.5, control.searchText)
        }
    }

    /// Flags-off path: the escape hatch still builds the old groups.
    func testFlagsOffPathKeepsTheOldSidebar() {
        let groups = ProductionSection.sidebarGroups(designLanguage: false)
        XCTAssertFalse(groups.isEmpty)
        XCTAssertNotEqual(groups.map(\.title), ["Playback", "Setup", "Tools"])
    }
}
