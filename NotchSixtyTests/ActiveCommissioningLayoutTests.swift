import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E8 S16 part 4 (G12, G20): the routing page with the active-commissioning flag on (role rows, Mute/Solo/Identify rows, the
/// first-start card, protection rows with the power-limit readout) fits 1,280 x 800 and 1,920 x 1,000: no control extends
/// past the page width. Also the Dynamics routed-way limiter card rows (G14).
@MainActor
final class ActiveCommissioningLayoutTests: XCTestCase {
    private let flags = FeatureFlags()

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: i) }

    private func device() -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 1, uid: "dev", name: "DAC", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)])
    }

    private func threeWayConfiguration() throws -> SpeakerRoutingConfiguration {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000))
        m.context.enforceDriverRoles = true
        XCTAssertTrue(m.applyTemplate(
            .threeWay,
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1), ep(2)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(3), ep(4), ep(5)])],
            crossoverHz: [400, 3_000]))
        m.inferMissingRoles()
        m.applyProtectionDefaults()
        return m.configuration
    }

    /// Frames of every AppKit control the page hosts, in the hosting view's space.
    private func controlFrames(_ page: HostedPage) -> [CGRect] { page.controls.map { page.hosting.convert($0.view.bounds, from: $0.view) } }

    func testRoleCommissioningAndProtectionRowsFitBothScreenSizes() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces e8.active-commissioning off, and off wins over a test override; testFlagOffNeverHolds covers the off path")
        flags.setEnabled(true, for: .activeCommissioning)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device()]))
        _ = try engine.refreshOutputDevices()
        try engine.replaceSpeakerRoutingConfiguration(try threeWayConfiguration())
        XCTAssertEqual(engine.speakerRoutingConfiguration?.wayCount, 6)
        // Content width: the page width less the sidebar and the shared 1,500 pt container padding (a conservative 280 pt).
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let width = size.width - 280
            let page = HostedPage(
                ProductionRoutingEditorView(engine: engine).frame(width: width), size: CGSize(width: width, height: 4_000))
            page.settle(0.6)
            let controls = page.controls
            XCTAssertFalse(controls.isEmpty, "the routing page shows controls at \(size.width)")
            // The role and protection rows are on screen: one "Lowest safe Hz" and one "Ceiling dB" field per way (six ways).
            XCTAssertEqual(controls.filter { $0.label == "Lowest safe Hz" }.count, 6, "role rows at \(size.width)")
            XCTAssertEqual(controls.filter { $0.label == "Ceiling dB" }.count, 6, "protection rows at \(size.width)")
            for frame in controlFrames(page) {
                XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "a control extends past the page at \(size.width): \(frame)")
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "a control starts left of the page at \(size.width)")
            }
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5, "the page is wider than its content area at \(size.width)")
        }
    }

    func testRoutedWayLimiterRowsShowTheWayRowValues() throws {
        let routing = try threeWayConfiguration()
        let first = routing.speakers[0].ways[2]
        var edited = routing
        edited.speakers[0].ways[2].powerLimit = RoutingPowerLimit(levelDB: -9, timeConstantMilliseconds: 1_500)
        let rows = RoutedWayLimiterRow.rows(
            for: edited, limiterReductions: [first.endpoint: 2.5], powerReductions: [first.endpoint: 1.0])
        XCTAssertEqual(rows.count, 6)
        let row = try XCTUnwrap(rows.first { $0.id == first.id })
        XCTAssertTrue(row.limiterText.contains("GR 2.5 dB"), row.limiterText)
        XCTAssertEqual(row.powerText, "Power limit -9 dBFS, 1500 ms, GR 1.0 dB")
        // A way with no limiter reading shows a placeholder, and one without a power limit has no power line.
        XCTAssertTrue(rows[0].limiterText.contains("GR --") || rows[0].limiterText == "Limiter off")
        XCTAssertNil(rows[0].powerText)
    }
}
