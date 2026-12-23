import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E30 G37: `selectableText(_:)` makes a new view when the text changes, so nothing old is read out. The tests look at the
/// views, not at the accessibility value, which macOS 27.0 keeps stale without the modifier.
@MainActor
final class SelectableTextTests: XCTestCase {
    @Observable final class Line { var text = "first"; var other = 0 }

    private struct Shown: View {
        let line: Line
        var body: some View {
            VStack {
                Text("\(line.other)")
                Text(line.text).selectableText(line.text).accessibilityIdentifier("line")
            }
        }
    }

    private func views(_ page: HostedPage) -> [NSView] { page.selectableTexts.map(\.view) }

    func testAChangedTextIsANewView() throws {
        let line = Line(), page = HostedPage(Shown(line: line), size: CGSize(width: 400, height: 100))
        let first = try XCTUnwrap(views(page).first)
        line.text = "second, longer"
        page.settle()
        XCTAssertEqual(views(page).count, 1, "the old one is gone")
        XCTAssertFalse(views(page).first === first)
        XCTAssertEqual(page.selectableTexts.first?.text, "second, longer")
    }

    /// An update beside it must not take the user's selection away.
    func testAnUnchangedTextKeepsItsView() throws {
        let line = Line(), page = HostedPage(Shown(line: line), size: CGSize(width: 400, height: 100))
        let first = try XCTUnwrap(views(page).first)
        line.other = 1
        page.settle()
        XCTAssertTrue(views(page).first === first)
    }
}
