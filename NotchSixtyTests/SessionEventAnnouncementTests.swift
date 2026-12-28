import AppKit
import Combine
import XCTest
@testable import NotchSixty

/// E23 (G127): an idle Dashboard costs close to nothing. A meter poll announces a change only when something a view shows has changed, so the Dashboard is not
/// rebuilt on every poll in silence.
@MainActor
final class SessionEventAnnouncementTests: XCTestCase {
    private var announcements = 0
    private var subscription: AnyCancellable?

    private func watched() -> SessionEventHistory {
        let history = SessionEventHistory(store: nil)
        announcements = 0
        subscription = history.objectWillChange.sink { [unowned self] in announcements += 1 }
        return history
    }

    /// A running, silent engine as the hub samples it: the counters stand still and every peak is zero.
    private func silent(_ second: Double) -> SessionEventSample {
        var sample = SessionEventSample(now: Date(timeIntervalSince1970: 1_000 + second))
        sample.clipSamples = ["Output L": 0, "Output R": 0]
        sample.underrunFrames = 64
        sample.sampleRate = 48_000
        return sample
    }

    private func announced(_ body: () -> Void) -> Int {
        let before = announcements
        body()
        return announcements - before
    }

    func testRepeatedSilentPollsAnnounceNothing() {
        let history = watched()
        for poll in 0..<40 { history.observe(silent(Double(poll) * 0.25)) }
        for _ in 0..<40 { history.observeInputOvers(counts: [0, 0], now: Date()) }
        history.resetDropouts()
        history.noteStopped()
        history.noteStopped()
        XCTAssertEqual(announcements, 0)
        XCTAssertTrue(history.log.events.isEmpty)
    }

    func testEveryShownChangeAnnouncesOnce() {
        let history = watched()
        history.observe(silent(0))

        var dropout = silent(10)
        dropout.underrunFrames = 164
        XCTAssertEqual(announced { history.observe(dropout) }, 1, "dropout")
        XCTAssertEqual(history.dropouts.frames, 100)

        var clip = silent(20)
        clip.underrunFrames = 164
        clip.clipSamples = ["Output L": 3]
        XCTAssertEqual(announced { history.observe(clip) }, 1, "clip")
        XCTAssertEqual(history.health.clippedSamples, 3)

        var limiter = silent(30)
        limiter.underrunFrames = 164
        limiter.limiterReductionDB = 4
        XCTAssertEqual(announced { history.observe(limiter) }, 1, "limiter")
        XCTAssertEqual(history.health.peakLimiterReductionDB, 4)

        var peak = silent(40)
        peak.underrunFrames = 164
        _ = announced { history.observe(peak) }   // closes the limiter episode
        peak.outputPeakLinear = 0.5
        XCTAssertEqual(announced { history.observe(peak) }, 1, "headroom")
        XCTAssertEqual(announced { history.observe(peak) }, 0, "the same peak again")

        XCTAssertEqual(announced { history.noteStopped() }, 1, "the totals are cleared")
    }

    func testBookkeepingStaysCurrentWithoutAnnouncing() {
        let history = watched()
        var limiting = silent(0)
        limiting.limiterReductionDB = 1
        history.observe(limiting)
        limiting.now = Date(timeIntervalSince1970: 1_000.25)
        let polls = history.health.polls
        history.observe(limiting)
        XCTAssertEqual(history.health.polls, polls + 1)
        XCTAssertEqual(history.health.limiterActivePolls, 2)
    }

    /// What a pause with no reads leaves behind: the counters are cumulative and the clip count is held until read.
    func testTheFirstPollAfterAPauseCountsWhatHappenedDuringIt() {
        let history = watched()
        history.observe(silent(0))
        var resumed = silent(3_600)
        resumed.underrunFrames = 564
        resumed.clipSamples = ["Output L": 12]
        history.observe(resumed)
        XCTAssertEqual(history.dropouts.events, 1)
        XCTAssertEqual(history.dropouts.frames, 500)
        XCTAssertEqual(history.health.clippedSamples, 12)
        XCTAssertEqual(history.log.events.map(\.kind).sorted { $0.rawValue < $1.rawValue }, [.clip, .dropout])
    }

    func testTheInputPathPollAnnouncesOnlyAChange() {
        var status = DriverStatus.installed(version: 1)
        let model = AudioInputPathModel(probe: { status }, downloadURL: nil, openURL: { _ in })
        subscription = model.objectWillChange.sink { [unowned self] in announcements += 1 }
        announcements = 0
        model.refresh()
        model.refresh()
        XCTAssertEqual(announcements, 0)
        status = .notInstalled
        XCTAssertEqual(announced { model.refresh() }, 1)
    }

    // MARK: - No window on screen

    private final class StubWindow: NSWindow {
        var shown = true
        var minimised = false
        override var isVisible: Bool { shown }
        override var isMiniaturized: Bool { minimised }
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    func testTheMenuBarIconsWindowDoesNotCountAsAMeterWindow() throws {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        item.button?.title = "N"
        let icon = try XCTUnwrap(item.button?.window)
        XCTAssertFalse(ProductionMeterWindowVisibility.canShowMeters(icon))

        let main = StubWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true)
        XCTAssertTrue(ProductionMeterWindowVisibility.anyShowsMeters([icon, main]))
        main.shown = false   // app hidden
        XCTAssertFalse(ProductionMeterWindowVisibility.anyShowsMeters([icon, main]))
        main.shown = true
        main.minimised = true
        XCTAssertFalse(ProductionMeterWindowVisibility.anyShowsMeters([icon, main]))
    }

    func testAPanelAboveTheMenuBarStillCounts() {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        panel.level = .popUpMenu
        XCTAssertTrue(ProductionMeterWindowVisibility.canShowMeters(panel))
    }

    private final class Visibility: MeterVisibilityProviding {
        var metersAreVisible = true
    }

    func testAHiddenHubReadsSlowlyAndKeepsClipsForTheNextTake() {
        let visibility = Visibility()
        var clock: TimeInterval = 100
        var counts: [UInt64] = [7, 0]
        let hub = MeterReadbackHub<Int>(visibility: visibility, isProcessing: { true }, now: { clock }, source: {
            MeterFrame(channels: ["out": MeterChannelReading(
                peakLinear: 0, rmsLinear: 0, overRangeSamples: counts.removeFirst(), truePeakLinear: nil)], context: 0)
        })
        hub.hiddenPollInterval = 1.5
        let token = hub.subscribe(hertz: 4)
        visibility.metersAreVisible = false
        XCTAssertFalse(hub.pollOnce())
        XCTAssertTrue(hub.pollWhileHiddenIfDue())
        clock += 1
        XCTAssertFalse(hub.pollWhileHiddenIfDue(), "not due")
        clock += 1
        XCTAssertTrue(hub.pollWhileHiddenIfDue())
        XCTAssertEqual(hub.take(token)["out"]?.overRangeSamples, 7)
        visibility.metersAreVisible = true
        XCTAssertFalse(hub.pollWhileHiddenIfDue(), "on screen: the ordinary poll reads")
        hub.unsubscribe(token)
    }

    // MARK: - Redraws in silence

    func testTheScopeTrailSettlesInSilence() {
        var trail = VUScopeTrail()
        for _ in 0...VUScopeTrail.silenceHold { trail.push([]) }
        let settled = trail
        trail.push([])
        XCTAssertEqual(trail, settled)
    }
}
