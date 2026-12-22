import XCTest
@testable import NotchSixty

/// E31 S7 part 3: the Signal path page end to end. The engine runs a routed speaker pair across two simulated DACs on the
/// production session, satellite path and graph (the E37 fixture, a fake Core Audio driver in place of the HAL). The page's
/// own source and hosted view read it, a snapshot is taken with the page's card, the running graph is changed and restored, and the
/// snapshot is compared on the Blind Listening page's model with its production player. Every flag is at its default.
@MainActor
final class SignalPathEndToEndTests: XCTestCase {
    private let flags = FeatureFlags()
    private final class Visible: MeterVisibilityProviding { var metersAreVisible = true }

    override func setUp() async throws {
        // S7 part 4: the graduated defaults are what is tested; nothing here sets a flag.
        try requireGraduated(.signalPath, .clockSync, .blindListening)
        XCTAssertTrue(flags.isEnabled(.signalPath))
        ProductionMeterHub.resetForTesting(visibility: visible)
    }

    override func tearDown() async throws {
        flags.resetOverrides()
        ProductionMeterHub.resetForTesting()
    }

    private let visible = Visible()

    private func drainMainQueue() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
    }

    private func play(_ host: UnifiedGraphHost, rate: Double) throws {
        let silence = [[Float]](repeating: [Float](repeating: 0, count: 1_024), count: Int(host.spec.inputChannels))
        for _ in 0..<Int((rate * 0.3 / 1_024).rounded(.up)) { _ = try host.processOffline(input: silence, frames: 1_024) }
    }

    func testThePageShowsTheRunningGraphAndASnapshotIsTakenRestoredAndComparedAtEveryRate() async throws {
        for rate in SignalPathFixtures.rates {
            ProductionMeterHub.resetForTesting(visibility: visible)
            let run = try ClockSyncEndToEndTests.start(rate: rate)
            let engine = run.engine
            defer { engine.removeTestingNChannelSession() }
            await drainMainQueue()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("E31E2E-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
            try profiles.applySelectedLayersNow()
            let store = ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json"))
            let snapshots = ConfigurationSnapshotService(engine: engine, profiles: profiles, store: store)
            let host = try XCTUnwrap(run.session.unifiedGraphReadback)
            XCTAssertTrue(host.waitForDeferredBuilds())

            // The render side takes the graph the satellite report asked for, and its fade ends.
            try play(host, rate: rate)

            // The satellite locks on its clock while the page reads.
            let rig = try XCTUnwrap(SatelliteRig(
                session: run.session, output: run.output, rate: rate, masterBuffer: 512, satelliteBuffer: 480,
                satelliteOffsetFrames: 1_000, satellitePpm: 0, masterAirFrames: 0, satelliteAirFrames: 0))
            XCTAssertNotNil(rig.run(until: 6) { $0.followerState == N60_CLOCK_STATE_LOCKED }, "\(rate)")

            // 1. The page's model describes the graph that is running, with the E37 satellite row and lock line.
            let page = SignalPathPageModel(source: EngineSignalPathSource(engine: engine))
            await page.pollOnce()
            let model = try XCTUnwrap(page.model, page.message ?? "\(rate)")
            XCTAssertEqual(model.rows.compactMap(\.stageId), host.appliedSpec.stages.map(\.stageId), "\(rate)")
            XCTAssertEqual(model.graphLatencyFrames, Int(host.latencyFrames), "\(rate)")
            XCTAssertEqual(page.laneLabels.count, Int(host.outputChannels))
            XCTAssertEqual(page.satellites.map(\.uid), ["sat"], "\(rate)")
            let row = try XCTUnwrap(page.satellites.first)
            let entries = engine.deviceLatencyEntries(session: run.session)
            XCTAssertEqual(row.pathLatencySeconds, try XCTUnwrap(entries["sat"]).seconds, accuracy: 1e-9, "\(rate)")
            XCTAssertGreaterThan(row.offsetFromMasterSeconds, 0, "the satellite is the later device at \(rate)")
            XCTAssertFalse(row.lockLine.isEmpty)
            XCTAssertTrue(row.resampling, "locked, following the clock: \(row.lockLine)")
            XCTAssertEqual(page.verdict?.isBitExact, false, "a resampled output is not bit-exact")
            let totals = try XCTUnwrap(page.totals)
            XCTAssertEqual(totals.graphSeconds, Double(host.latencyFrames) / rate, accuracy: 1e-12)

            // 2. The hosted page shows it, and a snapshot is saved with the page's own card.
            let view = HostedPage(ProductionSignalPathView(engine: engine, snapshots: snapshots), size: CGSize(width: 1_280, height: 1_600))
            for _ in 0..<40 where view.selectableTexts.isEmpty {
                try await Task.sleep(for: .milliseconds(50))  // the page's own loop fills it
                view.hosting.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(view.selectableTexts.contains { $0.text == totals.addedText },
                          "the hosted page shows the total at \(rate): \(view.selectableTexts.map(\.text))")
            XCTAssertNotNil(view.field("Snapshot name"), "the card is on the page")
            // SwiftUI draws the card's buttons itself, so their actions are called on the card's model.
            let card = SignalPathSnapshotsModel(service: snapshots)
            card.newName = "Evening"
            card.save()
            let saved = try XCTUnwrap(store.snapshots.first { $0.name == "Evening" })
            let before = host.currentSpec

            // 3. The sound changes, and the snapshot will put the same graph back.
            var gain = engine.gainConfiguration
            gain.inputPreampDB -= 7
            try engine.replaceGainConfiguration(gain)
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertNotEqual(host.currentSpec, before, "\(rate)")

            // 4. Compared before the restore: the snapshot plays against the current sound, and stopping puts that back.
            let history = BlindTestHistoryStore(url: root.appendingPathComponent("history.json"))
            let blind = BlindLiveModel(profiles: profiles, history: history, snapshots: store)
            blind.switchHold = 0
            let side = try XCTUnwrap(blind.candidates.first { $0.kind == .snapshot(saved.id) }, "\(rate)")
            XCTAssertNil(side.unavailableReason, "\(rate)")
            let current = try XCTUnwrap(blind.candidates.first { $0.kind == .current }, "\(rate)")
            blind.sideAID = current.id
            blind.sideBID = side.id
            let edited = host.currentSpec
            blind.start()
            await blind.awaitPreparation()
            let service = try XCTUnwrap(blind.service, blind.error ?? "no comparison at \(rate)")
            service.select(.b)
            XCTAssertTrue(host.waitForDeferredBuilds())
            service.select(.a)
            blind.stop()
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(host.currentSpec, edited, "the comparison is session only at \(rate)")

            await card.restoreOffMain(saved.id)
            XCTAssertTrue(card.message?.hasPrefix("Restored Evening.") == true, card.message ?? "")
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(host.currentSpec, before, "\(rate)")
            XCTAssertEqual(store.snapshots.filter(\.automatic).count, 1, "the edited setup was saved first")
            await page.pollOnce()
            XCTAssertEqual(page.model?.rows.compactMap(\.stageId), host.appliedSpec.stages.map(\.stageId))
        }
    }

    /// The meter stages of a session wider than stereo: every lane, not only the front pair (G11).
    func testEveryLaneOfARoutedGraphIsMeasured() async throws {
        for rate in SignalPathFixtures.rates {
            ProductionMeterHub.resetForTesting(visibility: visible)
            let run = try ClockSyncEndToEndTests.start(rate: rate)
            defer { run.engine.removeTestingNChannelSession() }
            await drainMainQueue()
            let host = try XCTUnwrap(run.session.unifiedGraphReadback)
            XCTAssertTrue(host.waitForDeferredBuilds())
            let source = EngineSignalPathSource(engine: run.engine)
            source.beginLive()
            defer { source.endLive() }
            let page = SignalPathPageModel(source: source)
            // Only the right speaker plays, high enough for its tweeter: lanes past the first two carry the loudest peak.
            let tone = (0..<1_024).map { Float(0.25 * sin(2 * Double.pi * Double($0) / 8)) }
            let silence = [Float](repeating: 0, count: tone.count)
            let input = [silence, tone] + [[Float]](repeating: silence, count: max(Int(host.spec.inputChannels) - 2, 0))
            for _ in 0..<8 {
                for _ in 0..<Int((rate * 0.15 / 1_024).rounded(.up)) { _ = try host.processOffline(input: input, frames: tone.count) }
                ProductionMeterHub.shared(for: run.engine).pollOnce()
                await page.pollOnce()
            }
            let values = Dictionary(uniqueKeysWithValues: page.margins.map { ($0.point, $0.value) })
            guard case .margin(_, let lane)? = values[.output] else {
                XCTFail("no output peak at \(rate): \(values)")
                continue
            }
            // "main" has four outputs, so the second output of "sat" is lane 5.
            XCTAssertEqual(lane, 5, "the right tweeter is the loudest output at \(rate): \(values)")
            XCTAssertEqual(page.live.peakDBFS[N60_STAGE_FINAL_METER.rawValue]?.count, Int(host.outputChannels), "\(rate)")
            XCTAssertEqual(values[.afterEQ], .notMeasured, "the analyser taps are in stereo graphs only")
        }
    }

    /// G33 on a routed session: its program meters go with the transport snapshot and its outputs with the diagnostics, and
    /// a burst either reader took between two polls still reaches the page.
    func testABurstAnotherReaderTookFromARoutedGraphStillReachesThePage() async throws {
        for rate in SignalPathFixtures.rates {
            ProductionMeterHub.resetForTesting(visibility: visible)
            let run = try ClockSyncEndToEndTests.start(rate: rate)
            defer { run.engine.removeTestingNChannelSession() }
            await drainMainQueue()
            let host = try XCTUnwrap(run.session.unifiedGraphReadback)
            XCTAssertTrue(host.waitForDeferredBuilds())
            // Another window's Meters page turns these on; without them the transport snapshot leaves the program meters alone.
            try run.engine.setDetailedMeteringDemand(true)
            defer { try? run.engine.setDetailedMeteringDemand(false) }
            let source = EngineSignalPathSource(engine: run.engine)
            source.beginLive()
            defer { source.endLive() }
            let page = SignalPathPageModel(source: source)
            func playTone(_ level: Double) throws {
                let tone = (0..<1_024).map { Float(level * sin(2 * Double.pi * Double($0) / 8)) }
                // Only the program's own lanes play: the transport snapshot reads those, and leaves the graph's others alone.
                let program = run.session.routePlan.programLayout.roles.count
                let input = (0..<Int(host.spec.inputChannels)).map { $0 < program ? tone : [Float](repeating: 0, count: tone.count) }
                for _ in 0..<Int((rate * 0.15 / 1_024).rounded(.up)) { _ = try host.processOffline(input: input, frames: tone.count) }
            }
            func margin(_ point: SignalPathMeterPoint) throws -> Double {
                guard case .margin(let db, _)? = page.margins.first(where: { $0.point == point })?.value else {
                    XCTFail("no \(point) peak at \(rate): \(page.margins)")
                    return .nan
                }
                return db
            }
            for _ in 0..<6 {
                try playTone(0.02)
                ProductionMeterHub.shared(for: run.engine).pollOnce()
                await page.pollOnce()
            }
            let quiet = try (program: margin(.program), output: margin(.output))
            try playTone(0.2)
            try playTone(0.02)  // the graph has latency: the whole burst is out before the other reader reads
            _ = run.engine.diagnosticsSnapshot()
            _ = run.engine.productionTransportMeterSnapshot()
            try playTone(0.02)
            ProductionMeterHub.shared(for: run.engine).pollOnce()
            await page.pollOnce()
            XCTAssertEqual(try margin(.program), quiet.program - 20, accuracy: 0.5, "\(rate)")
            // The jump in level overshoots a little in the crossover, so the output rises by up to 1 dB more.
            XCTAssertEqual(try margin(.output), quiet.output - 20.5, accuracy: 0.75, "\(rate)")
        }
    }
}
