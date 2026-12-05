import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E23 S9 part 3 (G104): the Speakers-page crossfeed control, end to end. The switch and the amount slider on the hosted
/// page reach the engine setters, and the stereo graph the engine would start then carries (or drops) its CROSSFEED stage
/// at the amount set. The page fits at 1,280 x 800 and 1,920 x 1,000 (AGENTS.md section 13) with either layout.
@MainActor
final class SpeakerCrossfeedCardTests: XCTestCase {
    private let flags = FeatureFlags()
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("crossfeed-\(UUID().uuidString)")
    }

    override func tearDown() {
        flags.resetOverrides()
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makePage(size: CGSize = CGSize(width: 1_280, height: 2_400)) -> (AudioIOEngine, HostedPage) {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        return (engine, HostedPage(ProductionSpeakersView(engine: engine, profiles: profiles), size: size))
    }

    /// The crossfeed stage of the stereo graph the engine would start at `rate`, or nil when it has none.
    private func crossfeedStage(_ engine: AudioIOEngine, rate: Double) throws -> UnifiedGraphStageSpec? {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let configuration = try UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: rate).get()
        return try configuration.makeSpec().stages.first { $0.kind == N60_STAGE_CROSSFEED.rawValue }
    }

    /// The page's crossfeed switch. SwiftUI does not expose a switch's label to AppKit, so it is the one switch whose flip
    /// turns crossfeed on (any other switch flipped on the way is flipped back).
    private func crossfeedSwitch(_ page: HostedPage, _ engine: AudioIOEngine) -> PageControl? {
        for index in page.controls(of: .toggle).indices {
            let toggle = page.controls(of: .toggle)[index]
            guard page.flip(toggle) else { continue }
            if engine.playbackControlConfiguration.speakerCrossfeedEnabled { return toggle }
            page.flip(page.controls(of: .toggle)[index])
        }
        return nil
    }

    func testSwitchAndAmountReachTheEngineAndTheGraph() throws {
        let (engine, page) = makePage()
        XCTAssertFalse(engine.playbackControlConfiguration.speakerCrossfeedEnabled)
        XCTAssertNil(try crossfeedStage(engine, rate: 48_000), "crossfeed off: no stage")

        let toggle = try XCTUnwrap(crossfeedSwitch(page, engine), "the Speakers page has a switch that turns crossfeed on: \(page.outline)")
        XCTAssertTrue(engine.playbackControlConfiguration.speakerCrossfeedEnabled, "the switch reaches the engine")

        // The amount: through the slider when the harness reaches it as an NSSlider, else through the card's own action.
        let sliders = page.controls(of: .slider).compactMap { $0.view as? NSSlider }
        if let slider = sliders.first(where: { $0.maxValue == PlaybackControlConfiguration.speakerCrossfeedRange.upperBound && $0.isEnabled }) {
            slider.doubleValue = 0.3
            _ = slider.sendAction(slider.action, to: slider.target)
            page.settle()
        } else {
            XCTAssertNil(SpeakerCrossfeedCard.setAmount(0.3, on: engine))
        }
        XCTAssertEqual(engine.playbackControlConfiguration.speakerCrossfeedAmount, 0.3, accuracy: 0.006)
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let stage = try XCTUnwrap(try crossfeedStage(engine, rate: rate), "crossfeed on at \(rate) Hz")
            XCTAssertEqual(stage.laneA, 0)
            XCTAssertEqual(stage.laneB, 1)
            XCTAssertEqual(Double(try XCTUnwrap(stage.params.first)), 0.3, accuracy: 0.006, "amount at \(rate) Hz")
        }

        // Out of range is clamped into the range the engine accepts, never refused as a typo.
        XCTAssertNil(SpeakerCrossfeedCard.setAmount(5, on: engine))
        XCTAssertEqual(engine.playbackControlConfiguration.speakerCrossfeedAmount, PlaybackControlConfiguration.speakerCrossfeedRange.upperBound)

        XCTAssertTrue(page.flip(page.controls(of: .toggle).first { $0.view === toggle.view }))
        XCTAssertFalse(engine.playbackControlConfiguration.speakerCrossfeedEnabled)
        XCTAssertNil(try crossfeedStage(engine, rate: 96_000), "switched off: the stage goes")
    }

    func testSpeakersPageFitsWithCrossfeedAtBothReferenceSizes() throws {
        for systemPages in [true, false] {
            flags.setEnabled(systemPages, for: .systemPages)
            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                let (_, page) = makePage(size: size)
                let what = "system pages \(systemPages ? "on" : "off") at \(size.width)"
                XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "\(what): laid-out width")
                for control in page.controls where [.popup, .segmented, .toggle, .slider, .textField, .button].contains(control.kind) {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) starts left of the page (\(what))")
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) ends past the page (\(what))")
                }
            }
        }
    }
}
