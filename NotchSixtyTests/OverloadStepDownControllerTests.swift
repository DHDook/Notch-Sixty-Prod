import XCTest
@testable import NotchSixty

/// E23 S7b: the overload step-down state machine with injected late-block counters and an injected clock (design note 2
/// and 3, Q16 to Q19). Pure: no engine, no timer.
final class OverloadStepDownControllerTests: XCTestCase {
    private let all: Set<OverloadStep> = Set(OverloadStep.allCases)
    private let key = OverloadContextKey(outputDeviceUID: "out", sampleRate: 48_000, layout: "stereo")
    private final class HostToken {}
    private let hostA = HostToken()
    private let hostB = HostToken()

    /// Drives a controller with a running late counter: each `late` call adds that many late blocks before the poll.
    private struct Driver {
        var controller: OverloadStepDownController
        var counter: UInt64 = 0
        var rebuildCounter: UInt64 = 0
        var now: TimeInterval = 0
        var host: ObjectIdentifier?
        var context: OverloadContextKey?
        var held = false
        var armed = false
        var active: Set<OverloadStep>

        @discardableResult
        mutating func poll(late: UInt64 = 0, inRebuild: UInt64 = 0) -> [OverloadStepDownAction] {
            counter += late
            rebuildCounter += inRebuild
            now += 1
            return controller.poll(OverloadPollInput(
                now: now, hostIdentity: host, context: context, lateBlocks: counter, lateBlocksInRebuild: rebuildCounter,
                held: held, treatmentArmed: armed, activeSteps: active))
        }
    }

    private func driver(enabled: Bool = true, active: Set<OverloadStep>? = nil) -> Driver {
        var d = Driver(controller: OverloadStepDownController(enabled: enabled), host: ObjectIdentifier(hostA), context: key,
                       active: active ?? all)
        d.poll()  // first sight of the host sets the baseline
        return d
    }

    func testPolicyTableMatchesTheCoreSheddableSetAndNeverListsProtectedKinds() {
        var listed: Set<UInt32> = []
        for step in OverloadStep.allCases {
            let kinds = OverloadStepDownPolicy.kinds(for: step)
            XCTAssertFalse(kinds.isEmpty)
            XCTAssertTrue(listed.isDisjoint(with: kinds), "a kind is in one step only")
            listed.formUnion(kinds)
            for kind in kinds { XCTAssertEqual(n60_graph_stage_sheddable(kind), 1, "core allows \(kind)") }
        }
        let never: [n60_stage_kind] = [
            N60_STAGE_PROTECTION, N60_STAGE_THERMAL_LIMIT, N60_STAGE_SANITISE, N60_STAGE_BASS_MGMT, N60_STAGE_STEREO_CROSSOVER,
            N60_STAGE_XOVER, N60_STAGE_ROUTE, N60_STAGE_MUTE, N60_STAGE_ANC_GUARD, N60_STAGE_ANC_INJECT, N60_STAGE_MIMO,
            N60_STAGE_BINAURAL, N60_STAGE_GENERATOR, N60_STAGE_PROBE_FEED, N60_STAGE_DITHER, N60_STAGE_PEQ, N60_STAGE_FIR,
            N60_STAGE_ROOM_FIR, N60_STAGE_SPEAKER_IR, N60_STAGE_LOUDNESS, N60_STAGE_EXTERNAL, N60_STAGE_METER_IN,
            N60_STAGE_FINAL_METER, N60_STAGE_HEADPHONE,
        ]
        for kind in never { XCTAssertFalse(listed.contains(kind.rawValue), "never dropped: \(kind)") }
        XCTAssertEqual(OverloadStepDownPolicy.shedKinds(level: 0), [])
        XCTAssertEqual(OverloadStepDownPolicy.shedKinds(level: 3), listed)
    }

    func testOneSpikeNeverStepsDown() {
        var d = driver()
        d.poll(late: 5)
        for _ in 0..<10 { d.poll() }
        d.poll(late: 1)
        d.poll()
        d.poll()
        XCTAssertEqual(d.controller.level, 0)
        XCTAssertEqual(d.controller.totalLateBlocks, 6)
    }

    func testTwoOfThreeStepsInOrderWithSettleBetween() {
        var d = driver()
        XCTAssertEqual(d.poll(late: 1), [])
        XCTAssertEqual(d.poll(), [])
        XCTAssertEqual(d.poll(late: 2), [.applyLevel(1)], "late in 2 of the last 3 polls")
        XCTAssertEqual(d.controller.takenSteps, [.analysis])
        XCTAssertEqual(d.poll(late: 1), [], "settle 1")
        XCTAssertEqual(d.poll(late: 1), [], "settle 2")
        XCTAssertEqual(d.poll(late: 1), [.applyLevel(2)])
        d.poll(late: 1); d.poll(late: 1)
        XCTAssertEqual(d.poll(late: 1), [.applyLevel(3)])
        XCTAssertEqual(d.controller.takenSteps, [.analysis, .heavyEnhancements, .otherEnhancements])
        XCTAssertEqual(d.controller.shedKinds, OverloadStepDownPolicy.shedKinds(level: 3))
        XCTAssertFalse(d.controller.exhausted)
        d.poll(late: 1); d.poll(late: 1)
        XCTAssertEqual(d.poll(late: 1), [], "nothing more to shed")
        XCTAssertTrue(d.controller.exhausted)
        XCTAssertEqual(d.controller.level, 3)
    }

    func testEmptyStepsAreSkipped() {
        var d = driver(active: [.otherEnhancements])
        d.poll(late: 1)
        XCTAssertEqual(d.poll(late: 1), [.applyLevel(3)])
        XCTAssertEqual(d.controller.takenSteps, [.otherEnhancements])
        var none = driver(active: [])
        none.poll(late: 1)
        XCTAssertEqual(none.poll(late: 1), [])
        XCTAssertFalse(none.controller.exhausted, "nothing was paused, so the notice must not say so")
        XCTAssertEqual(none.controller.level, 0)
    }

    func testNothingReturnsWhileLateBlocksContinueOrAfterTheyStop() {
        var d = driver()
        d.poll(late: 1); d.poll(late: 1)
        XCTAssertEqual(d.controller.level, 1)
        for _ in 0..<600 { XCTAssertEqual(d.poll(), []) }
        XCTAssertEqual(d.controller.level, 1, "ten quiet minutes: still stepped down")
    }

    func testRestoreAllReturnsEverythingAndRecurrenceWithinThirtySecondsIsReported() {
        var d = driver()
        d.poll(late: 1); d.poll(late: 1)
        d.poll(late: 1); d.poll(late: 1); d.poll(late: 1)
        XCTAssertEqual(d.controller.level, 2)
        XCTAssertEqual(d.controller.restoreAll(now: d.now), .applyLevel(0))
        XCTAssertEqual(d.controller.level, 0)
        XCTAssertTrue(d.controller.takenSteps.isEmpty)
        XCTAssertNil(d.controller.restoreAll(now: d.now), "nothing shed: nothing to restore")
        d.poll(late: 1)
        XCTAssertEqual(d.poll(late: 1), [.applyLevel(1)])
        XCTAssertTrue(d.controller.recurredAfterRestore)

        var late = driver()
        late.poll(late: 1); late.poll(late: 1)
        _ = late.controller.restoreAll(now: late.now)
        for _ in 0..<31 { late.poll() }
        late.poll(late: 1); late.poll(late: 1)
        XCTAssertEqual(late.controller.level, 1)
        XCTAssertFalse(late.controller.recurredAfterRestore, "more than 30 s after Restore")
    }

    func testDeviceRateAndLayoutChangesClear() {
        for change in [
            OverloadContextKey(outputDeviceUID: "other", sampleRate: 48_000, layout: "stereo"),
            OverloadContextKey(outputDeviceUID: "out", sampleRate: 96_000, layout: "stereo"),
            OverloadContextKey(outputDeviceUID: "out", sampleRate: 48_000, layout: "n-channel 5.1"),
        ] {
            var d = driver()
            d.poll(late: 1); d.poll(late: 1)
            XCTAssertEqual(d.controller.level, 1)
            d.context = change
            d.host = ObjectIdentifier(hostB)
            XCTAssertEqual(d.poll(), [.applyLevel(0)], "\(change)")
            XCTAssertEqual(d.controller.level, 0)
            XCTAssertEqual(d.controller.contextClears, 1)
        }
    }

    func testStopStartAndSleepWakeKeepTheStepDownAndPutItOnTheNewHost() {
        var d = driver()
        d.poll(late: 1); d.poll(late: 1)
        XCTAssertEqual(d.controller.level, 1)
        // Stopped (or asleep): no host, same context.
        d.host = nil
        d.context = nil
        XCTAssertEqual(d.poll(), [])
        XCTAssertEqual(d.controller.level, 1)
        // Started again on a new host with the same device, rate and layout; its counter restarts from a lower value.
        d.host = ObjectIdentifier(hostB)
        d.context = key
        d.counter = 3
        XCTAssertEqual(d.poll(), [.applyLevel(1)])
        XCTAssertEqual(d.poll(), [], "the new host's first count is a baseline, not late blocks")
        XCTAssertEqual(d.controller.level, 1)
    }

    func testMeasurementAndGeneratorHoldCountsButNeverSteps() {
        var d = driver()
        d.held = true
        for _ in 0..<10 { XCTAssertEqual(d.poll(late: 4), []) }
        XCTAssertEqual(d.controller.level, 0)
        XCTAssertEqual(d.controller.totalLateBlocks, 40)
        d.held = false
        XCTAssertEqual(d.poll(late: 1), [.applyLevel(1)], "the window kept counting while held")
    }

    func testLateBlocksDuringARebuildAreIgnored() {
        var d = driver()
        for _ in 0..<10 { XCTAssertEqual(d.poll(inRebuild: 7), []) }
        XCTAssertEqual(d.controller.level, 0)
        XCTAssertEqual(d.controller.totalLateBlocks, 0)
    }

    func testArmedTreatmentDisarmsAtTheFirstLatePollBeforeAnyStep() {
        var d = driver()
        d.armed = true
        XCTAssertEqual(d.poll(), [], "no late block: stays armed")
        XCTAssertEqual(d.poll(late: 1), [.disarmTreatments], "first late poll disarms, no step yet")
        XCTAssertEqual(d.controller.level, 0)
        d.armed = false
        XCTAssertEqual(d.poll(late: 1), [.applyLevel(1)], "the step follows on the rule")
        XCTAssertEqual(d.controller.treatmentDisarms, 1)
        // While held a late block still disarms (safety first), and still takes no step.
        var held = driver()
        held.held = true
        held.armed = true
        XCTAssertEqual(held.poll(late: 1), [.disarmTreatments])
        held.armed = false
        XCTAssertEqual(held.poll(late: 1), [])
    }

    func testFlagOffDoesNothing() {
        var d = driver(enabled: false)
        d.armed = true
        for _ in 0..<10 { XCTAssertEqual(d.poll(late: 9), []) }
        XCTAssertEqual(d.controller.level, 0)
        XCTAssertNil(d.controller.restoreAll(now: d.now))
        XCTAssertEqual(d.controller.treatmentDisarms, 0)
        XCTAssertGreaterThan(d.controller.totalLateBlocks, 0, "flag off still counts late blocks for diagnostics")
    }

    func testNoticeTextNamesWhatWasPausedAndWhy() {
        var status = OverloadStepDownStatus()
        XCTAssertNil(status.notice)
        status.level = 2
        status.pausedNames = OverloadStepDownPolicy.pausedNames(
            shed: OverloadStepDownPolicy.shedKinds(level: 2),
            present: [N60_STAGE_DENOISER.rawValue, N60_STAGE_MULTIBAND.rawValue, N60_STAGE_PEQ.rawValue])
        XCTAssertEqual(status.notice, "Paused to stop dropouts: Denoiser, Multiband.")
        status.disarmedTreatments = ["Quiet Zone"]
        status.recurredAfterRestore = true
        status.exhausted = true
        let text = try? XCTUnwrap(status.notice)
        XCTAssertTrue(text?.contains("Stopped: Quiet Zone.") == true)
        XCTAssertTrue(text?.contains("came back after Restore") == true)
        XCTAssertTrue(text?.contains("lower sample rate") == true)
    }

    func testProcessingOverloadDisarmReasonIsExplainedAndRecorded() {
        let reason = LiveTreatmentDisarmReason.processingOverload
        XCTAssertNotNil(reason.message)
        var recorder = SafetyFlightRecorder()
        recorder.recordDisarm(reason, at: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(recorder.lastDisarmExplanation, SafetyFlightRecorder.explanation(for: reason))
        XCTAssertTrue(recorder.events.contains { $0.message == "Disarmed (processingOverload)." })
    }
}
