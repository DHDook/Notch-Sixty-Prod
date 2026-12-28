import AppKit
import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S25: every way of opening the guided setup from the shipped window, clicked on the real `ProductionRootView`.
/// The first "Simple setup" used to open the full one, because the sheet read a stale preset.
@MainActor
final class SystemSetupPresentationTests: XCTestCase {
    private var page: HostedPage!
    private var product: ProductController!
    private var navigation: ProductionNavigation!
    private var engine: AudioIOEngine!

    private final class NoDeviceVolume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            .init(capabilities: .softwareOnly, level: nil, muted: nil)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    private var simpleRows: Int { SystemSetupPreset.simple.steps.count }
    private var fullRows: Int {
        SystemSetupShell.listedSteps(presetSteps: SystemSetupPreset.full.steps, bassIsListed: false).count
    }

    /// The window on a saved system of its own, so what one test remembers or verifies touches no other.
    private func openWindow() throws {
        try requireGraduated(.setupFlow, .dashboardRemote)
        let output = AudioOutputDevice(
            deviceID: 41, uid: "dac", name: "Desk DAC", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        // The event history is shared by the whole test process: another test's event adds a notice that
        // pushes the setup card down.
        ProductionMeterHub.eventHistory.clear()
        engine = AudioIOEngine(
            deviceCatalog: OfflineOutputCatalog(devices: [output]), masterVolumeController: NoDeviceVolume())
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        product = ProductController(audioEngine: engine)
        navigation = ProductionNavigation()
        navigation.selection = .dashboard
        page = HostedPage(
            ProductionRootView(product: product, navigation: navigation), size: CGSize(width: 1_280, height: 800))
        // A sheet only attaches to a window that is on screen.
        page.window.alphaValue = 0.02
        page.window.orderFrontRegardless()
        page.settle(1)
        _ = product.profiles.saveCurrentSystemProfile(named: "Setup presentation \(UUID().uuidString)")
        page.settle()
    }

    override func tearDown() async throws {
        if let page, let sheet = page.window.attachedSheet { page.window.endSheet(sheet) }
        product?.profiles.deleteSelectedSystemProfile()
        page = nil
        product = nil
        engine = nil
        navigation = nil
    }

    // MARK: Driving

    /// The buttons drawn at the top of the Dashboard: the setup card's row, left to right.
    private var cardButtons: [NSView] {
        page.drawnControls.filter { page.frame($0).midY < 140 }.sorted { page.frame($0).minX < page.frame($1).minX }
    }

    /// The card's cross is a borderless button, which AppKit hosts itself.
    private var dismissButton: NSButton? {
        page.controls(of: .button).first { page.frame($0.view).midY < 140 }?.view as? NSButton
    }

    private func wait(_ what: String, _ done: () -> Bool) throws {
        for _ in 0..<40 where !done() { page.settle(0.1) }
        XCTAssertTrue(done(), what)
    }

    private func clickCard(_ index: Int, of count: Int) throws {
        try wait("the card shows \(count) buttons: \(page.drawnControls.map { page.frame($0) }) \(page.outline)") { cardButtons.count == count }
        page.click(try XCTUnwrap(cardButtons.count > index ? cardButtons[index] : nil))
        try wait("a sheet opens") { page.window.attachedSheet != nil }
        page.settle(0.8)
    }

    private func sheetControls() throws -> [(view: NSView, frame: CGRect)] {
        let content = try XCTUnwrap(page.window.attachedSheet?.contentView)
        func walk(_ v: NSView) -> [NSView] {
            (String(describing: type(of: v)).contains("FocusRing") ? [v] : []) + v.subviews.flatMap(walk)
        }
        return walk(content).map { ($0, $0.convert($0.bounds, to: content)) }
    }

    /// The step list down the side of the sheet: one button per step.
    private func stepRows() throws -> Int { try sheetControls().filter { $0.frame.minX < 40 && $0.frame.width > 120 }.count }

    /// Clicks the first (Cancel) or last (Next, Save, Done) button of the sheet's footer.
    private func clickFooter(first: Bool) throws {
        let controls = try sheetControls()
        let height = try XCTUnwrap(page.window.attachedSheet?.contentView).bounds.height
        let footer = controls.filter { $0.frame.midY > height - 70 }.sorted { $0.frame.minX < $1.frame.minX }
        let view = try XCTUnwrap(first ? footer.first?.view : footer.last?.view)
        let sheet = try XCTUnwrap(page.window.attachedSheet)
        let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: sheet.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1))
            sheet.sendEvent(event)
        }
        page.settle(0.6)
    }

    private func closeSheet() throws {
        try clickFooter(first: true)
        try wait("Cancel closes the sheet") { page.window.attachedSheet == nil }
        page.settle()
    }

    // MARK: Tests

    func testSimpleSetupAsTheFirstActionOpensSimpleSetup() throws {
        try openWindow()
        try clickCard(0, of: 2)
        XCTAssertEqual(try stepRows(), simpleRows)
    }

    func testEachButtonOpensItsOwnSetupAfterTheOtherWasClosed() throws {
        try openWindow()
        for (button, rows) in [(1, fullRows), (0, simpleRows), (1, fullRows)] {
            try clickCard(button, of: 2)
            XCTAssertEqual(try stepRows(), rows)
            try closeSheet()
        }
    }

    func testTheMenuCommandAndTheSpeakersPageOpenTheSetupTheyName() throws {
        try openWindow()
        navigation.requestedGuidedSetup = .simple
        try wait("a sheet opens") { page.window.attachedSheet != nil }
        page.settle(0.8)
        XCTAssertEqual(try stepRows(), simpleRows)
        // A second request while a setup shows is refused.
        navigation.requestedGuidedSetup = .full
        page.settle(0.6)
        XCTAssertEqual(try stepRows(), simpleRows)
        try closeSheet()
        navigation.navigate(to: .speakers)
        page.settle(1)
        // The Speakers page's launch row is its first line of buttons: Simple setup, then Full setup.
        let drawn = page.drawnControls.sorted {
            (page.frame($0).minY, page.frame($0).minX) < (page.frame($1).minY, page.frame($1).minX)
        }
        let top = try XCTUnwrap(drawn.first.map { page.frame($0).minY })
        let row = drawn.filter { page.frame($0).minY == top }
        XCTAssertEqual(row.count, 2)
        page.click(try XCTUnwrap(row.first))
        try wait("Simple setup opens from Speakers") { page.window.attachedSheet != nil }
        page.settle(0.8)
        XCTAssertEqual(try stepRows(), simpleRows)
    }

    func testTheShortcutsCarryTheirEntry() throws {
        try openWindow()
        let design = UUID()
        product.profiles.setSelectedSystemRoomCorrectionCalibration(RoomCorrectionCalibrationSummary(
            projectID: UUID(), activeDesignID: design, designDate: Date(), positionCount: 3, correctionLowHz: 20,
            correctionHighHz: 300, targetName: "Flat", smoothingOctaves: 0.2, maximumBoostDB: 3, maximumCutDB: 12,
            recommendedHeadroomDB: 6, algorithmVersion: "t"))
        product.profiles.recordSystemVerification(designID: design)
        let key = try XCTUnwrap(product.profiles.selectedSystemProfileID).uuidString
        let sessions = SystemSetupSessionStore(directory: SystemSetupSessionStore.defaultDirectory())
        // The card draws itself again on the next change of the window.
        navigation.navigate(to: .speakers)
        page.settle()
        navigation.navigate(to: .dashboard)
        page.settle(1)
        for (button, step) in [(2, SystemSetupStep.topology), (0, .microphone)] {
            try clickCard(button, of: 3)
            try wait("\(step)") { sessions.load(key: key)?.flow.step == step }
            XCTAssertEqual(try stepRows(), fullRows)
            try closeSheet()
        }
    }

    func testFinishingSimpleSetupInTheWindowRemovesTheBanner() throws {
        try openWindow()
        try clickCard(0, of: 2)
        let before = product.profiles.selectedSystemProfileID
        // Output, Speakers, Levels, then Save.
        for _ in 0..<4 { try clickFooter(first: false) }
        try wait("saved") { product.profiles.selectedSystemProfileID != before }
        defer {  // the system the test made before the run; tearDown deletes the one the run saved
            product.profiles.deleteSelectedSystemProfile()
        }
        try clickFooter(first: true)  // Done
        try wait("the sheet closes") { page.window.attachedSheet == nil }
        page.settle(0.8)
        XCTAssertEqual(cardButtons.count, 0, "no banner after a finished setup")
    }

    func testDismissingTheBannerRemovesIt() throws {
        try openWindow()
        try wait("the card") { cardButtons.count == 2 && dismissButton != nil }
        try XCTUnwrap(dismissButton).performClick(nil)
        try wait("dismissed") { cardButtons.isEmpty && dismissButton == nil }
    }
}
