import XCTest
@testable import NotchSixty

/// E12 S13: the remote-control panel's host and control set. Pure, so every combination is driven directly.
final class MenuBarRemoteTests: XCTestCase {
    func testExactlyOneHostForEverySetting() {
        for flagOn in [false, true] {
            for tray in [false, true] {
                XCTAssertEqual(RemoteHost.visibleHosts(flagOn: flagOn, trayInserted: tray).count, 1)
            }
        }
        XCTAssertEqual(RemoteHost.resolve(flagOn: true, trayInserted: true), .menuBar)
        XCTAssertEqual(RemoteHost.resolve(flagOn: true, trayInserted: false), .toolbarPopover)
    }

    func testFlagOffKeepsTodaysPanelAndNoToolbarButton() {
        XCTAssertEqual(RemoteHost.resolve(flagOn: false, trayInserted: true), .legacyMenuBar)
        XCTAssertEqual(RemoteHost.resolve(flagOn: false, trayInserted: false), .legacyMenuBar)
        XCTAssertFalse(MenuBarRemoteModel.showsToolbarButton(flagOn: false, trayInserted: false))
        XCTAssertEqual(
            MenuBarRemoteModel.controls(for: .legacyMenuBar), [.processing, .preset, .openApp])
    }

    func testToolbarButtonOnlyWhenMenuBarItemIsOff() {
        XCTAssertFalse(MenuBarRemoteModel.showsToolbarButton(flagOn: true, trayInserted: true))
        XCTAssertTrue(MenuBarRemoteModel.showsToolbarButton(flagOn: true, trayInserted: false))
    }

    func testEverySurfaceRuleControlIsReachableWithMenuBarOnAndOff() {
        for tray in [true, false] {
            let host = RemoteHost.resolve(flagOn: true, trayInserted: tray)
            let controls = Set(MenuBarRemoteModel.controls(for: host))
            XCTAssertEqual(controls, Set(RemoteControl.allCases), "tray=\(tray)")
            for needed in [RemoteControl.volume, .mute, .output, .preset, .processing, .quit] {
                XCTAssertTrue(controls.contains(needed))
            }
        }
        XCTAssertEqual(
            MenuBarRemoteModel.controls(for: .menuBar), MenuBarRemoteModel.controls(for: .toolbarPopover))
    }

    func testOutputPickerWorksWhileRunning() {
        XCTAssertTrue(MenuBarRemoteModel.outputPickerEnabled(lifecycle: .idle, switching: false))
        XCTAssertTrue(MenuBarRemoteModel.outputPickerEnabled(lifecycle: .running, switching: false))
        XCTAssertTrue(MenuBarRemoteModel.outputPickerEnabled(lifecycle: .recoveringOutput, switching: false))
        XCTAssertFalse(MenuBarRemoteModel.outputPickerEnabled(lifecycle: .starting, switching: false))
        XCTAssertFalse(MenuBarRemoteModel.outputPickerEnabled(lifecycle: .running, switching: true))
    }
}
