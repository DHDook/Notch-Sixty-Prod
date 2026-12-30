import SwiftUI
import XCTest
@testable import NotchSixty

/// E36 G74: the pause-and-play note for a delay that moved under something playing.
@MainActor
final class DriverDelayNoteTests: XCTestCase {
    private typealias U = DriverUnlocksTests

    // MARK: The decision

    private func watch(_ steps: [(delay: Double?, playing: Bool, at: TimeInterval)], inUse: Bool = true) -> DriverDelayWatch {
        var watch = DriverDelayWatch()
        for step in steps { watch.update(delaySeconds: step.delay, driverInUse: inUse, playing: step.playing, now: step.at) }
        return watch
    }

    func testGrowthAndDropBothShowTheAmount() throws {
        let grown = watch([(0.010, true, 0), (0.180, true, 2)])
        XCTAssertEqual(try XCTUnwrap(grown.changeSeconds), 0.170, accuracy: 1e-9)
        let dropped = watch([(0.1827, true, 0), (0.010, true, 2)])
        XCTAssertEqual(try XCTUnwrap(dropped.changeSeconds), 0.1727, accuracy: 1e-9)
        XCTAssertEqual(
            DriverDelayNoteText(changeSeconds: 0.1727).title, "Sound delay changed by about 170 ms")
    }

    func testSmallChangeSaysNothingAndTheThresholdDoes() {
        XCTAssertNil(watch([(0.010, true, 0), (0.049, true, 2)]).changeSeconds)
        XCTAssertNotNil(watch([(0.010, true, 0), (0.051, true, 2)]).changeSeconds)
    }

    func testNothingPlayingSaysNothing() {
        XCTAssertNil(watch([(0.010, false, 0), (0.200, false, 2)]).changeSeconds)
        // A change made while idle is the delay the next playback starts with.
        XCTAssertNil(watch([(0.010, false, 0), (0.200, false, 2), (0.200, true, 4)]).changeSeconds)
    }

    func testTapPathSaysNothingAndForgets() {
        XCTAssertNil(watch([(0.010, true, 0), (0.200, true, 2)], inUse: false).changeSeconds)
        var left = watch([(0.010, true, 0), (0.200, true, 2)])
        left.update(delaySeconds: 0.200, driverInUse: false, playing: true, now: 4)
        XCTAssertNil(left.changeSeconds)
        left.update(delaySeconds: 0.200, driverInUse: true, playing: true, now: 6)
        XCTAssertNil(left.changeSeconds)
    }

    func testBriefStopKeepsTheNoteAndALongStopClearsIt() {
        let steps: [(Double?, Bool, TimeInterval)] = [(0.010, true, 0), (0.200, true, 2), (0.200, false, 4), (0.200, false, 9)]
        XCTAssertNotNil(watch(steps).changeSeconds)
        XCTAssertNotNil(watch(steps + [(0.200, true, 9.2)]).changeSeconds, "the same stream: still the old baseline")
        XCTAssertNil(watch(steps + [(0.200, false, 10)]).changeSeconds)
        XCTAssertNil(watch(steps + [(0.200, false, 10), (0.200, true, 12)]).changeSeconds, "a new stream reads the new delay")
    }

    /// The advice must clear its own note: a 10 s pause whose stop the 2 s poll sees almost 2 s late.
    func testTheTenSecondPauseItAsksForClearsIt() {
        let pausedAt = 2.1
        var steps: [(Double?, Bool, TimeInterval)] = [(0.010, true, 0), (0.200, true, 2)]
        for poll in stride(from: 4.0, through: 12.0, by: 2) { steps.append((0.200, poll >= pausedAt + 10, poll)) }
        XCTAssertNil(watch(steps + [(0.200, true, 14)]).changeSeconds)
    }

    func testReturnToTheBaselineClears() {
        XCTAssertNil(watch([(0.010, true, 0), (0.200, true, 2), (0.030, true, 4)]).changeSeconds)
    }

    func testDismissedStaysAwayUntilTheDelayChangesAgain() throws {
        var watch = watch([(0.010, true, 0), (0.200, true, 2)])
        watch.dismiss()
        XCTAssertNil(watch.changeSeconds)
        watch.update(delaySeconds: 0.220, driverInUse: true, playing: true, now: 4)
        XCTAssertNil(watch.changeSeconds)
        watch.update(delaySeconds: 0.300, driverInUse: true, playing: true, now: 6)
        XCTAssertEqual(try XCTUnwrap(watch.changeSeconds), 0.290, accuracy: 1e-9)
        // Back to the start and away again is a new change.
        watch.dismiss()
        watch.update(delaySeconds: 0.010, driverInUse: true, playing: true, now: 8)
        watch.update(delaySeconds: 0.300, driverInUse: true, playing: true, now: 10)
        XCTAssertNotNil(watch.changeSeconds)
    }

    // MARK: Through the model and the window

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var playing: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private struct Rig {
        let model: AudioInputPathModel
        let plug: U.LatencyPlug
        let playing: Flag
        let set: (_ rate: Double, _ delaySeconds: Double) -> Void
    }

    /// The production latency source and coordinator, with a fake plug-in, output and playback.
    private func rig() -> Rig {
        final class Box { var totals = SignalPathTotals(sampleRate: 96_000, graphFrames: 960, bufferSeconds: nil, deviceSeconds: nil) }
        let box = Box(), plug = U.LatencyPlug(), playing = Flag()
        let lease = DriverLeaseWriter(access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
        let driver = DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease)
        let coordinator = DriverInputCoordinator(
            driver: driver, output: U.FakeOutput(), store: U.FakeStore(), latency: DriverLatencyReporter(access: plug),
            latencySource: LipSyncLatencySource.make(enabled: { true }, totals: { box.totals }))
        let model = AudioInputPathModel(
            probe: { driver.refresh() }, downloadURL: nil, openURL: { _ in }, coordinator: coordinator,
            playbackProbe: { playing.playing })
        return Rig(model: model, plug: plug, playing: playing) { rate, seconds in
            box.totals = SignalPathTotals(
                sampleRate: rate, graphFrames: Int((seconds * rate).rounded()), bufferSeconds: nil, deviceSeconds: nil)
        }
    }

    private func poll(_ model: AudioInputPathModel) async {
        model.refresh()
        await model.playbackRead?.value
    }

    func testModelShowsTheNoteOnlyOnTheDriverPathAndDropsItOnLeaving() async {
        let rig = rig()
        rig.playing.playing = true
        await poll(rig.model)
        rig.set(96_000, 0.180)
        await poll(rig.model)
        XCTAssertNil(rig.model.delayChangeSeconds, "tap path")

        rig.model.select(.virtualDriver)
        await poll(rig.model)
        rig.set(96_000, 0.010)
        await poll(rig.model)
        XCTAssertEqual(rig.model.delayChangeSeconds ?? 0, 0.170, accuracy: 0.001)

        rig.model.select(.processTap)
        XCTAssertNil(rig.model.delayChangeSeconds)
    }

    func testARateChangeWithTheSameDelaySaysNothingAtEveryRate() async {
        for rate in SignalPathFixtures.rates {
            let rig = rig()
            rig.playing.playing = true
            rig.set(48_000, 0.175)
            rig.model.select(.virtualDriver)
            await poll(rig.model)
            rig.set(rate, 0.175)
            await poll(rig.model)
            XCTAssertNil(rig.model.delayChangeSeconds, "\(rate)")
            rig.set(rate, 0.005)
            await poll(rig.model)
            XCTAssertEqual(rig.model.delayChangeSeconds ?? 0, 0.170, accuracy: 0.001, "\(rate)")
        }
    }

    /// A latency change to the note in the shipped root view, then Dismiss; checked at the screen-fit sizes too.
    func testLatencyChangeShowsTheNoteInTheMainWindowAndFits() async throws {
        let message = DriverDelayNoteText(changeSeconds: 0.17).message
        for size in [CGSize(width: 980, height: 680), CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let rig = rig()
            let product = ProductController(
                audioEngine: AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [])), audioInputPath: rig.model)
            let navigation = ProductionNavigation()
            navigation.selection = .equalizer
            let page = HostedPage(ProductionRootView(product: product, navigation: navigation), size: size)
            page.settle()
            rig.playing.playing = true
            rig.set(96_000, 0.180)
            rig.model.select(.virtualDriver)
            await poll(rig.model)
            page.settle()
            XCTAssertFalse(page.selectableTexts.contains { $0.text == message })

            rig.set(96_000, 0.010)
            await poll(rig.model)
            page.settle()
            let note = try XCTUnwrap(page.selectableTexts.first { $0.text == message }, "the note at \(size.width)")
            let frame = note.view.convert(note.view.bounds, to: page.hosting)
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(size.width)")
            XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(size.width)")

            rig.model.dismissDelayNote()
            page.settle()
            XCTAssertFalse(page.selectableTexts.contains { $0.text == message })
            rig.model.stopMonitoring()
        }
    }
}
