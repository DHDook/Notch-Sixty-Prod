import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E23 S7c: what the user sees of the overload step-down (design note 7) and the S7b follow-ups G80, G81 and G83. The
/// coordinator runs against a fake graph target (late blocks injected); the real-host cases are in
/// `OverloadStepDownWiringTests`.
@MainActor
final class OverloadStepDownUITests: XCTestCase {
    // MARK: Fakes

    private final class FakeTarget: OverloadShedTarget {
        let instanceID = GraphHostInstanceID.next()
        var lateBlocks: UInt64 = 0
        var kinds: Set<UInt32> = OverloadStepDownPolicy.shedKinds(level: 3)
        var shed: Set<UInt32> = []
        /// `setShedKinds` throws this many times before it succeeds (a refused post: the mailbox was full).
        var refusals = 0
        var attempts = 0
        func renderLoad() -> UnifiedGraphRenderLoad? {
            UnifiedGraphRenderLoad(windowBlocks: 1, meanLoad: 0.5, peakLoad: 0.9, lateBlocks: lateBlocks, lateBlocksInRebuild: 0)
        }
        func setShedKinds(_ wanted: Set<UInt32>) throws {
            attempts += 1
            if refusals > 0 { refusals -= 1; throw UnifiedGraphError.coreStatus(N60_STATUS_QUEUE_FULL.rawValue) }
            shed = wanted
        }
        func repairShed(confirming previous: Set<UInt32>) -> Set<UInt32> { [] }
        var currentShedKinds: Set<UInt32> { shed }
        var stageKinds: Set<UInt32> { kinds }
    }

    private final class FakeEnvironment: OverloadStepDownEnvironment {
        var overloadTarget: OverloadShedTarget?
        var overloadContext: OverloadContextKey? = OverloadContextKey(outputDeviceUID: "o", sampleRate: 48_000, layout: "stereo")
        var measurementActive = false
        var overloadOutputDevice: AudioObjectID?
    }

    private func make(enabled: Bool = true) -> (OverloadStepDownCoordinator, FakeTarget, FakeEnvironment) {
        let target = FakeTarget()
        let environment = FakeEnvironment()
        environment.overloadTarget = target
        return (OverloadStepDownCoordinator(enabled: enabled, environment: environment, treatments: nil), target, environment)
    }

    /// Late blocks in 2 of 3 polls take the first step; each further step needs the settle polls first.
    private func overload(_ coordinator: OverloadStepDownCoordinator, _ target: FakeTarget, polls: Int) {
        for _ in 0..<polls {
            target.lateBlocks += 2
            coordinator.poll()
        }
    }

    // MARK: Dashboard attention item (E12 G69)

    func testAttentionItemTextDestinationAndOrder() {
        var i = DashboardInputs()
        XCTAssertFalse(DashboardModel.attention(i).contains { $0.kind == .processingOverload }, "nothing paused: no item")
        i.overloadNotice = "Paused to stop dropouts: Denoiser, Multiband."
        i.lastError = "Output failed"
        i.unconfirmedWays = 2
        i.eventsInLastDay = 3
        let items = DashboardModel.attention(i)
        XCTAssertEqual(items.map(\.kind), [.engineError, .processingOverload, .routingUnconfirmed, .sessionEvents])
        let item = items[1]
        XCTAssertEqual(item.text, "Paused to stop dropouts: Denoiser, Multiband.")
        XCTAssertEqual(item.buttonTitle, "See Transport")
        XCTAssertEqual(item.destination, .init(.meters, metersPage: .transport))
        XCTAssertTrue(item.isWarning)
    }

    func testTheNoticeFlowsFromTheCoordinatorToTheAttentionItemAndClearsOnRestore() {
        let (coordinator, target, _) = make()
        coordinator.poll()
        overload(coordinator, target, polls: 2)
        var i = DashboardInputs()
        i.overloadNotice = coordinator.status.notice
        XCTAssertEqual(DashboardModel.attention(i).map(\.kind), [.processingOverload])
        XCTAssertTrue(coordinator.status.notice?.contains("Paused to stop dropouts") == true)
        coordinator.restoreAll()
        i.overloadNotice = coordinator.status.notice
        XCTAssertEqual(DashboardModel.attention(i).map(\.kind), [])
    }

    // MARK: Events (E33 G55)

    func testOneEventPerStepAndOnePerRestore() {
        let (coordinator, target, _) = make()
        var events: [String] = []
        coordinator.onEvent = { events.append($0) }
        coordinator.poll()
        overload(coordinator, target, polls: 2)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].contains(OverloadStep.analysis.title), events[0])
        coordinator.poll()  // a poll that takes no step logs nothing
        XCTAssertEqual(events.count, 1)
        overload(coordinator, target, polls: 3)
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events[1].contains(OverloadStep.heavyEnhancements.title), events[1])
        coordinator.restoreAll()
        XCTAssertEqual(events.count, 3)
        coordinator.restoreAll()  // nothing paused: no second restore event
        XCTAssertEqual(events.count, 3)
    }

    func testStepDownEventsReachTheHistoryLogAsOwnEvents() {
        var log = SessionEventLog()
        let now = Date()
        log.noteStepDown("Paused to stop dropouts: Analysis and meters.", at: now)
        log.noteStepDown("Paused to stop dropouts: Denoiser and multiband.", at: now.addingTimeInterval(0.5))
        XCTAssertEqual(log.events.map(\.kind), [.stepDown, .stepDown], "never merged")
        XCTAssertEqual(log.events[0].summary(timeText: "10:00"), "10:00 · Paused to stop dropouts: Analysis and meters.")
        XCTAssertEqual(SessionEventKind.stepDown.title, "Overload step-down")
        XCTAssertTrue(SessionEventKind.allCases.contains(.stepDown))
        let data = try? JSONEncoder().encode(log.events)
        XCTAssertNotNil(data.flatMap { try? JSONDecoder().decode([SessionEvent].self, from: $0) })
    }

    // MARK: Analysis consumers (design note 3, step 1)

    func testTheAnalysisDemandPausesWithTheStepDownAndComesBack() {
        var applied: [UInt32] = []
        let ledger = AnalysisDemandLedger { applied.append($0) }
        let token = ledger.acquire(0b1011)
        XCTAssertEqual(applied.last, 0b1011)
        let (coordinator, target, _) = make()
        coordinator.onAnalysisPause = { ledger.paused = $0 }
        coordinator.poll()
        overload(coordinator, target, polls: 2)
        XCTAssertEqual(applied.last, 0, "paused: the worker gets no demand")
        let late = ledger.acquire(0b100)
        XCTAssertEqual(applied.last, 0, "a page opened while paused stays paused")
        coordinator.restoreAll()
        XCTAssertEqual(applied.last, 0b1111, "Restore all returns every held demand")
        ledger.release(token)
        ledger.release(late)
        XCTAssertEqual(applied.last, 0)
    }

    func testAContextChangeLiftsThePause() {
        let (coordinator, target, environment) = make()
        var paused: [Bool] = []
        coordinator.onAnalysisPause = { paused.append($0) }
        coordinator.poll()
        overload(coordinator, target, polls: 2)
        environment.overloadContext = OverloadContextKey(outputDeviceUID: "other", sampleRate: 48_000, layout: "stereo")
        coordinator.poll()
        XCTAssertEqual(paused, [true, false])
    }

    // MARK: Transport card

    func testCardTextSaysWhatIsPausedAndRestoreAllCallsTheController() {
        let (coordinator, target, _) = make()
        coordinator.poll()
        XCTAssertTrue(OverloadCardText.summary(coordinator.status).hasPrefix("Nothing is paused."))
        overload(coordinator, target, polls: 2)
        XCTAssertTrue(coordinator.status.isSteppedDown)
        XCTAssertEqual(OverloadCardText.summary(coordinator.status), coordinator.status.notice)
        XCTAssertEqual(OverloadCardText.load(coordinator.status), "50% (peak 90%)")
        XCTAssertFalse(target.shed.isEmpty)
        // The Restore all button is a SwiftUI-drawn button the hosted harness cannot see (G107); its action is the controller call.
        coordinator.restoreAll()
        XCTAssertFalse(coordinator.status.isSteppedDown)
        XCTAssertEqual(target.shed, [])
        XCTAssertTrue(OverloadCardText.summary(coordinator.status).hasPrefix("Nothing is paused."))
    }

    func testTheCardHostsAtBothSizesWithoutOverflow() {
        let (coordinator, target, _) = make()
        coordinator.poll()
        overload(coordinator, target, polls: 2)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(ProductionPageContainer { ProductionOverloadCard(coordinator: coordinator) }, size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "the card needs no more than the page width at \(size.width)")
        }
    }

    /// AGENTS.md section 13: the Transport page with the card, at 1,280 x 800 and about 1,920 x 1,000, nothing past the width.
    func testTransportPageWithTheCardFitsAtBothSizes() {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let product = ProductController(audioEngine: engine)
        let (coordinator, target, _) = make()
        coordinator.poll()
        overload(coordinator, target, polls: 2)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ProductionMetersView(
                    engine: engine, assistant: product.headroomAssistant, startPlayback: { try await product.startProcessing() },
                    requestedPage: .transport, overload: coordinator),
                size: size)
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) ends past the page at \(size.width)")
            }
        }
    }

    func testTheCardIsAbsentWhileTheFlagIsOff() {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let product = ProductController(audioEngine: engine)
        let (coordinator, _, _) = make(enabled: false)
        let page = HostedPage(
            ProductionMetersView(engine: engine, assistant: product.headroomAssistant, startPlayback: { try await product.startProcessing() }, requestedPage: .transport, overload: coordinator),
            size: CGSize(width: 1_280, height: 800))
        XCTAssertNil(page.controls.first { $0.searchText.contains("Restore all") })
    }

    // MARK: G83: refused post, rebuild, listener

    func testARefusedShedPostIsRetriedAtTheNextPoll() {
        let (coordinator, target, _) = make()
        coordinator.poll()
        target.refusals = 1
        overload(coordinator, target, polls: 2)
        XCTAssertEqual(target.shed, [], "the mailbox refused the record")
        let attempts = target.attempts
        coordinator.poll()
        XCTAssertGreaterThan(target.attempts, attempts, "the next poll retried")
        XCTAssertEqual(target.shed, OverloadStepDownPolicy.shedKinds(level: coordinator.controller.level))
    }

    func testListenerAddsAndRemovesBalanced() {
        var added: [AudioObjectID] = []
        var removed: [AudioObjectID] = []
        let listener = ProcessorOverloadListener(registration: .init(
            add: { device, _, _ in added.append(device); return true },
            remove: { device, _, _ in removed.append(device) }))
        listener.attach(11)
        listener.attach(11)
        XCTAssertEqual(added, [11], "the same device is not added twice")
        listener.attach(12)
        XCTAssertEqual(added, [11, 12])
        XCTAssertEqual(removed, [11], "moving to another device removes the old listener first")
        listener.attach(nil)
        XCTAssertEqual(removed, [11, 12])
        listener.stop()
        XCTAssertEqual(removed, [11, 12], "stopping twice removes nothing more")
        listener.attach(13)
        listener.attach(AudioObjectID(kAudioObjectUnknown))
        XCTAssertEqual(removed, [11, 12, 13])
        XCTAssertEqual(added, [11, 12, 13])
    }

    func testListenerCountsNoticesAndKeepsTheCountAcrossDevices() {
        let listener = ProcessorOverloadListener(registration: .init(add: { _, _, _ in true }, remove: { _, _, _ in }))
        listener.attach(1)
        listener.noteOverloadForTesting()
        listener.attach(2)
        listener.noteOverloadForTesting()
        XCTAssertEqual(listener.count, 2)
    }

    func testAFailedRegistrationLeavesTheListenerDetached() {
        var removed = 0
        let listener = ProcessorOverloadListener(registration: .init(add: { _, _, _ in false }, remove: { _, _, _ in removed += 1 }))
        listener.attach(5)
        XCTAssertNil(listener.deviceID)
        listener.stop()
        XCTAssertEqual(removed, 0)
    }

    /// G80: the coordinator hands the engine's IOProc device (the aggregate on an aggregate-output route) to the listener.
    func testThePollAttachesTheListenerToTheEnvironmentsDevice() {
        var added: [AudioObjectID] = []
        let listener = ProcessorOverloadListener(registration: .init(add: { d, _, _ in added.append(d); return true }, remove: { _, _, _ in }))
        let target = FakeTarget()
        let environment = FakeEnvironment()
        environment.overloadTarget = target
        environment.overloadOutputDevice = 77
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: nil, listener: listener)
        coordinator.poll()
        XCTAssertEqual(added, [77])
        environment.overloadOutputDevice = 78
        coordinator.poll()
        XCTAssertEqual(added, [77, 78])
    }

    // MARK: E23 S9 part 2 (G94, G95)

    @MainActor
    private final class FakeTreatments: OverloadTreatmentDisarming {
        var armed = true
        var anyTreatmentArmed: Bool { armed }
        func disarmAllForOverload() -> [String] {
            guard armed else { return [] }
            armed = false
            return ["Quiet Zone"]
        }
    }

    /// G94: a restarted session on the same device re-registers; a session teardown (no target) detaches.
    func testTheListenerFollowsTheSessionNotOnlyTheDevice() {
        var added: [AudioObjectID] = []
        var removed: [AudioObjectID] = []
        let listener = ProcessorOverloadListener(registration: .init(
            add: { d, _, _ in added.append(d); return true }, remove: { d, _, _ in removed.append(d) }))
        let environment = FakeEnvironment()
        environment.overloadTarget = FakeTarget()
        environment.overloadOutputDevice = 77
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: nil, listener: listener)
        coordinator.poll()
        coordinator.poll()
        XCTAssertEqual(added, [77], "the same session is registered once")
        environment.overloadTarget = nil
        coordinator.poll()
        XCTAssertEqual(removed, [77], "no running session: the listener is removed")
        XCTAssertNil(listener.deviceID)
        environment.overloadTarget = FakeTarget()
        coordinator.poll()
        XCTAssertEqual(added, [77, 77], "a restarted session with the same AudioObjectID registers again")
        environment.overloadTarget = FakeTarget()
        coordinator.poll()
        XCTAssertEqual(added, [77, 77, 77], "a new session on the same device re-registers")
        XCTAssertEqual(removed, [77, 77], "and removes the old registration first")
    }

    /// G94: a refused registration is not retried every poll; a new device or session tries again.
    func testARefusedRegistrationIsNotRetriedUntilTheSessionChanges() {
        var attempts: [AudioObjectID] = []
        var accept = false
        let listener = ProcessorOverloadListener(registration: .init(
            add: { d, _, _ in attempts.append(d); return accept }, remove: { _, _, _ in }))
        let session = GraphHostInstanceID.next()
        listener.attach(5, session: session)
        listener.attach(5, session: session)
        listener.attach(5, session: session)
        XCTAssertEqual(attempts, [5], "refused once, not retried for the same device and session")
        XCTAssertNil(listener.deviceID)
        accept = true
        listener.attach(6, session: session)
        XCTAssertEqual(attempts, [5, 6])
        XCTAssertEqual(listener.deviceID, 6)
        listener.attach(nil)
        listener.attach(5, session: session)
        XCTAssertEqual(attempts, [5, 6, 5], "a teardown forgets the refusal")
        XCTAssertEqual(listener.deviceID, 5)
    }

    /// G95: Restore all with only a disarmed treatment showing (level 0) logs one History event.
    func testRestoreAllWithOnlyADisarmedTreatmentLogsAnEvent() {
        let target = FakeTarget()
        let environment = FakeEnvironment()
        environment.overloadTarget = target
        let treatments = FakeTreatments()
        let coordinator = OverloadStepDownCoordinator(enabled: true, environment: environment, treatments: treatments)
        var events: [String] = []
        coordinator.onEvent = { events.append($0) }
        coordinator.poll()
        overload(coordinator, target, polls: 1)
        XCTAssertEqual(coordinator.status.level, 0, "one late poll disarms but takes no step")
        XCTAssertEqual(coordinator.status.disarmedTreatments, ["Quiet Zone"])
        coordinator.restoreAll()
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events.last?.contains("stay off until you arm them again") == true)
        XCTAssertTrue(coordinator.status.disarmedTreatments.isEmpty)
        coordinator.restoreAll()
        XCTAssertEqual(events.count, 1, "nothing left to clear: no second event")
    }

    /// G93: the step-down's pause reaches the EQ program analyser and slows the shared meter read-back.
    func testTheStepDownPausesTheProgramAnalyserAndThrottlesTheMeterHub() {
        final class Source: EQProgramAnalysisSource {
            var isAnalysisRunning = true
            let analysisDemandLedger = AnalysisDemandLedger { _ in }
            var isAnalysisVisible: Bool { true }
            func setAnalysisDemand(_ demandMask: UInt32) {}
            func productionAnalysisSnapshot() -> ProductionAnalysisSnapshot { .empty }
            func setAnalyserTapsInstalled(_ installed: Bool) {}
            func setAnalyserTapDemand(_ mask: UInt8) {}
            var analyserTapDemand: UInt8 { 0 }
            var analyserTapsAvailable: Bool { false }
            func analyserTapWindow(afterDynamics: Bool, frames: Int) -> EQAnalyserTapWindow? { nil }
        }
        let suite = testSuiteName("OverloadStepDownUITests.\(UUID().uuidString)")
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let analyser = EQProgramAnalyserController(source: Source(), defaults: store)
        analyser.setOn(true)
        XCTAssertTrue(analyser.isCapturing)
        defer { OverloadStepDownWiring.pauseOtherAnalysis(false, programAnalyser: nil) }
        OverloadStepDownWiring.pauseOtherAnalysis(true, programAnalyser: analyser)
        XCTAssertTrue(analyser.paused)
        XCTAssertFalse(analyser.isCapturing, "paused: the overlay stops capturing")
        XCTAssertTrue(ProductionMeterHub.stepDownThrottled)
        OverloadStepDownWiring.pauseOtherAnalysis(false, programAnalyser: analyser)
        XCTAssertTrue(analyser.isCapturing)
        XCTAssertFalse(ProductionMeterHub.stepDownThrottled)
    }
}
