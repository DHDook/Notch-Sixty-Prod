import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38: messages raised from window-toolbar items show in the page banner, never inside the toolbar item.
@MainActor
final class PageMessageHostTests: XCTestCase {
    private final class Box: ObservableObject { @Published var message: String? }

    private struct Probe: View {
        @ObservedObject var box: Box
        let host: PageMessageHost
        var body: some View {
            Text("Toolbar control")
                .toolbarMessage(
                    "Preset Interchange",
                    message: Binding(get: { box.message }, set: { box.message = $0 }),
                    host: host)
        }
    }

    private func spin(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func withDesignLanguage(_ on: Bool, _ body: () -> Void) {
        let key = FeatureFlags.key(for: .designLanguage)
        let defaults = FeatureFlags.overrideDefaults
        let old = defaults.object(forKey: key)
        defaults.set(on, forKey: key)
        defer { if let old { defaults.set(old, forKey: key) } else { defaults.removeObject(forKey: key) } }
        body()
    }

    func testToolbarMessageIsPostedToTheHostAndClearedFromTheToolbar() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        withDesignLanguage(true) {
            let host = PageMessageHost()
            let box = Box()
            let view = NSHostingView(rootView: Probe(box: box, host: host))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = view
            spin(0.1)
            let before = view.fittingSize.height
            box.message = "Imported x with notes:\n\n• a\n• b\n• c"
            spin()
            XCTAssertEqual(host.current?.title, "Preset Interchange")
            XCTAssertEqual(host.current?.text, "Imported x with notes:\n\n• a\n• b\n• c")
            XCTAssertNil(box.message)
            XCTAssertEqual(view.fittingSize.height, before, accuracy: 0.5)
        }
    }

    func testDismissClearsAndNewMessageReplacesOld() {
        let host = PageMessageHost()
        host.post(title: "A", message: "one")
        host.post(title: "B", level: .attention, message: "two")
        XCTAssertEqual(host.current, PageMessageHost.Message(title: "B", level: .attention, text: "two"))
        host.dismiss()
        XCTAssertNil(host.current)
    }

    func testFlagOffKeepsTheAlertPathAndDoesNotPost() {
        withDesignLanguage(false) {
            let host = PageMessageHost()
            let box = Box()
            let view = NSHostingView(rootView: Probe(box: box, host: host))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = view
            box.message = "Import failed"
            spin()
            XCTAssertNil(host.current)
            XCTAssertEqual(box.message, "Import failed")
        }
    }
}
