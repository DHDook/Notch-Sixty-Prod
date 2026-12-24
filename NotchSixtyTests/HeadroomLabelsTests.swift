import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S43: the three headroom figures carry distinct names and one line each on what they cover, and the Equalizer's and
/// the Meters page's link to the Output headroom card. Driven through the shipped root view.
@MainActor
final class HeadroomLabelsTests: XCTestCase {
    private static let sizes = [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)]

    private struct Window {
        let page: HostedPage
        let navigation: ProductionNavigation
        let engine: AudioIOEngine
    }

    private func window(_ section: ProductionSection, size: CGSize = CGSize(width: 1_920, height: 1_000)) -> Window {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let product = ProductController(audioEngine: engine)
        let navigation = ProductionNavigation()
        navigation.selection = section
        if section == .meters { navigation.requestedMetersPage = .dynamics }
        let page = HostedPage(ProductionRootView(product: product, navigation: navigation), size: size)
        page.settle()
        return Window(page: page, navigation: navigation, engine: engine)
    }

    /// The link-style buttons (AppKit-backed; their titles are not exposed, G107), nearest to the row `line` first.
    private func links(_ page: HostedPage, near line: String) -> [NSButton] {
        guard let text = page.selectableTexts.first(where: { $0.text == line }) else { return [] }
        let anchor = text.view.convert(text.view.bounds, to: page.hosting)
        func distance(_ view: NSView) -> CGFloat {
            let frame = view.convert(view.bounds, to: page.hosting)
            return abs(frame.midY - anchor.midY)
        }
        return page.controls(of: .button).compactMap { $0.view as? NSButton }
            // The width leaves out the small AppKit-backed buttons the Equalizer already has in that corner.
            .filter { String(describing: type(of: $0)).contains("SwiftUIAppKitButton") && $0.frame.width > 60 && distance($0) < 60 }
            .sorted { distance($0) < distance($1) }
    }

    private func texts(_ page: HostedPage) -> [String] { page.selectableTexts.map(\.text) }

    func testTheThreeFiguresHaveDistinctNames() {
        XCTAssertEqual(HeadroomNaming.eq, "EQ headroom")
        XCTAssertEqual(HeadroomNaming.output, "Output headroom")
        XCTAssertEqual(HeadroomNaming.measured, "Measured headroom")
        let badges: [EQHeadroomBadge] = [
            .covered(boostDB: 0, marginDB: 1), .uncovered(boostDB: 6, shortfallDB: 6), .clipped,
        ]
        for badge in badges {
            let title = ProductionEQGainBar.appearance(of: badge).title
            XCTAssertTrue(title.hasPrefix(HeadroomNaming.eq), title)
        }
    }

    /// The Equalizer and Meters pages show their line, and their link lands on the Dynamics page's Limiter editor with the
    /// Output headroom card, its line, and the request taken.
    func testEachLinkLandsOnTheOutputHeadroomCard() throws {
        try requireGraduated(.outputProtection)
        for (section, line) in [(ProductionSection.equalizer, HeadroomNaming.eqLine), (.meters, HeadroomNaming.measuredLine)] {
            let window = window(section)
            XCTAssertTrue(texts(window.page).contains(line), "\(section): \(texts(window.page))")
            let link = try XCTUnwrap(links(window.page, near: line).first, "\(section): \(window.page.outline)")
            link.performClick(nil)
            window.page.settle()
            XCTAssertEqual(window.navigation.selection, .dynamics, "\(section)")
            XCTAssertFalse(window.navigation.requestedOutputHeadroom, "\(section): the page takes the request")
            XCTAssertTrue(texts(window.page).contains(HeadroomNaming.output), "\(section): \(texts(window.page))")
            XCTAssertTrue(texts(window.page).contains(HeadroomNaming.outputLine), "\(section): \(texts(window.page))")
            // The card is scrolled into view, not left below the fold.
            let title = try XCTUnwrap(window.page.selectableTexts.first { $0.text == HeadroomNaming.output })
            let frame = title.view.convert(title.view.bounds, to: window.page.hosting)
            XCTAssertTrue(window.page.hosting.bounds.intersects(frame), "\(section): \(frame)")
            XCTAssertFalse(title.view.visibleRect.isEmpty, "\(section): the card title is on screen")
        }
    }

    /// Output protection off: there is no card, so there is no link either.
    func testNoLinkWithoutTheCard() {
        let flags = FeatureFlags()
        flags.setEnabled(false, for: .outputProtection)
        UnifiedGraphOutputProtection.refresh(flags)
        defer {
            flags.resetOverrides()
            UnifiedGraphOutputProtection.refresh(flags)
        }
        for (section, line) in [(ProductionSection.equalizer, HeadroomNaming.eqLine), (.meters, HeadroomNaming.measuredLine)] {
            let window = window(section)
            XCTAssertTrue(texts(window.page).contains(line), "\(section)")
            XCTAssertTrue(links(window.page, near: line).isEmpty, "\(section)")
        }
    }

    /// AGENTS.md section 13: the added lines and links stay inside the window at both sizes.
    func testLinesAndLinksFitTheWindow() throws {
        try requireGraduated(.outputProtection)
        for size in Self.sizes {
            for section in [ProductionSection.equalizer, .dynamics, .meters] {
                let window = window(section, size: size)
                if section == .dynamics {
                    window.navigation.openOutputHeadroom()
                    window.page.settle()
                }
                let line = section == .equalizer ? HeadroomNaming.eqLine
                    : section == .meters ? HeadroomNaming.measuredLine : HeadroomNaming.outputLine
                let text = try XCTUnwrap(window.page.selectableTexts.first { $0.text == line }, "\(section) at \(size.width)")
                var views = [text.view]
                if section != .dynamics { views += links(window.page, near: line).prefix(1).map { $0 as NSView } }
                XCTAssertEqual(views.count, section == .dynamics ? 1 : 2, "\(section) at \(size.width)")
                for view in views {
                    let frame = view.convert(view.bounds, to: window.page.hosting)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(section) at \(size.width): \(frame)")
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(section) at \(size.width): \(frame)")
                    XCTAssertGreaterThan(frame.width, 40, "\(section) at \(size.width): not squeezed away")
                }
            }
        }
    }
}
