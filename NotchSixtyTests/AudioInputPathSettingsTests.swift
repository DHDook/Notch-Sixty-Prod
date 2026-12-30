import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

@MainActor
final class AudioInputPathSettingsTests: XCTestCase {
    private func model(_ status: DriverStatus,
                       switched: @escaping (AudioInputPath) -> Void = { _ in }) -> AudioInputPathModel {
        AudioInputPathModel(probe: { status }, onSwitch: switched)
    }

    func testEachStatusHasText() {
        let cases: [(DriverStatus, String, Bool)] = [
            (.notInstalled, "not installed", false),
            (.installed(version: 1), "installed", true),
            (.needsUpdate(version: 0), "needs an update", false),
            (.unknownVersion(99), "Unknown driver version", false),
            (.inUse(version: 1), "in use", true),
            (.leaseRefused(-1), "refused", false),
        ]
        for (status, text, canSwitch) in cases {
            let p = AudioInputPathPresentation(status: status)
            XCTAssertTrue(p.headline.localizedCaseInsensitiveContains(text), "\(status)")
            XCTAssertFalse(p.detail.isEmpty)
            XCTAssertEqual(p.canSwitchToDriver, canSwitch, "\(status)")
        }
    }

    /// E36 S7: a driver that still works but is older than the app's current protocol shows a notice.
    func testUpdateNoticeForAnOlderButUsableDriver() {
        let current: UInt32 = 3
        for status in [DriverStatus.installed(version: 2), .inUse(version: 1)] {
            let p = AudioInputPathPresentation(status: status, currentVersion: current)
            XCTAssertNotNil(p.updateNotice, "\(status)")
            XCTAssertTrue(p.canSwitchToDriver, "the notice never blocks a working driver")
            XCTAssertTrue(p.updateNotice?.contains("never updates it") == true)
        }
        for status in [DriverStatus.installed(version: 3), .inUse(version: 3), .notInstalled, .needsUpdate(version: 1),
                       .unknownVersion(9), .leaseRefused(-1)] {
            XCTAssertNil(AudioInputPathPresentation(status: status, currentVersion: current).updateNotice, "\(status)")
        }
        // Today the app speaks one version, so the shipped build shows no notice for its own driver.
        XCTAssertNil(AudioInputPathPresentation(status: .installed(version: VirtualDeviceProtocol.currentVersion)).updateNotice)
    }

    /// Owner, 30 Dec 2026: the app mentions the driver as optional and gives no link; E18 decides how users get it.
    func testNoStatusTextGivesALinkAndAMissingDriverIsCalledOptional() {
        XCTAssertTrue(AudioInputPathPresentation(status: .notInstalled).detail.contains("optional"))
        for status in [DriverStatus.notInstalled, .installed(version: 1), .needsUpdate(version: 0), .unknownVersion(99),
                       .inUse(version: 1), .leaseRefused(-1)] {
            let p = AudioInputPathPresentation(status: status, currentVersion: 3)
            let text = [p.headline, p.detail, p.updateNotice ?? ""].joined(separator: " ").lowercased()
            XCTAssertFalse(text.contains("http") || text.contains("download"), "\(status)")
        }
    }

    func testProductionModelKeepsTheTap() {
        let m = AudioInputPathModel.production(latencySource: { nil })
        XCTAssertEqual(m.selectedPath, .processTap, "graduated means available, never switched on")
    }

    func testSwitchRefusedWhenDriverUnusable() {
        var switched: [AudioInputPath] = []
        let m = model(.notInstalled, switched: { switched.append($0) })
        m.select(.virtualDriver)
        XCTAssertEqual(m.selectedPath, .processTap)
        XCTAssertTrue(switched.isEmpty)
    }

    func testSwitchBothWaysWhenUsable() {
        var switched: [AudioInputPath] = []
        let m = model(.installed(version: 1), switched: { switched.append($0) })
        m.select(.virtualDriver)
        m.select(.processTap)
        XCTAssertEqual(switched, [.virtualDriver, .processTap])
    }

    func testDriverDisappearingReturnsSelectionToTapDisplay() {
        var status = DriverStatus.installed(version: 1)
        let m = AudioInputPathModel(probe: { status })
        m.select(.virtualDriver)
        status = .notInstalled
        m.refresh()
        XCTAssertEqual(m.status, .notInstalled)
        XCTAssertEqual(m.selectedPath, .processTap)
    }

    func testCrashWarningMentionsActiveSpeakers() {
        XCTAssertTrue(AudioInputPathPresentation.crashWarning.contains("active speakers"))
    }

    private func assertFits(_ status: DriverStatus, width: CGFloat, height: CGFloat,
                            file: StaticString = #filePath, line: UInt = #line) {
        let page = HostedPage(
            ScrollView { AudioInputPathSettingsSection(model: model(status)).padding(18) }
                .productionCompactToggleStyle(),
            size: CGSize(width: width, height: height))
        let controls = page.controls.filter { [.toggle, .button].contains($0.kind) }
        XCTAssertFalse(controls.isEmpty, "no controls at \(width): \(page.outline)", file: file, line: line)
        for control in controls {
            let frame = control.view.convert(control.view.bounds, to: page.hosting)
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.title) left of page", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(control.title) past page width \(width)", file: file, line: line)
        }
    }

    func testSectionFitsAtBothSizesForEveryStatus() {
        let statuses: [DriverStatus] = [.notInstalled, .installed(version: 1), .needsUpdate(version: 0),
                                        .unknownVersion(9), .inUse(version: 1), .leaseRefused(-1)]
        for status in statuses {
            assertFits(status, width: 1_280, height: 800)
            assertFits(status, width: 1_920, height: 1_000)
            assertFits(status, width: 520, height: 800)
        }
    }
}
