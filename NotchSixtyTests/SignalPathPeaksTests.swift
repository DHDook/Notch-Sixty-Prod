import XCTest
@testable import NotchSixty

/// E31 S7 part 3 (G11): the measured peak margins of the Signal path page: the tap reads, the hold, every lane of the meter
/// stages, and the page's own source over a running engine.
@MainActor
final class SignalPathPeaksTests: XCTestCase {
    private typealias F = SignalPathFixtures
    private typealias Kind = SignalPathMeterPoint

    /// The two tap rings: `level` is what a window read holds.
    private final class Taps: EQProgramAnalysisSource {
        var isAnalysisRunning = true
        var rate = 48_000.0
        var level: (eq: Float, dynamics: Float) = (0, 0)
        var analyserTapsAvailable = true
        var analyserTapDemand: UInt8 = 0
        private(set) var installs = 0
        private(set) var frames: [Int] = []
        let analysisDemandLedger = AnalysisDemandLedger { _ in }
        var isAnalysisVisible: Bool { true }
        func setAnalysisDemand(_ demandMask: UInt32) {}
        func productionAnalysisSnapshot() -> ProductionAnalysisSnapshot { .empty }
        func setAnalyserTapsInstalled(_ installed: Bool) { installs += installed ? 1 : 0 }
        func setAnalyserTapDemand(_ mask: UInt8) { analyserTapDemand = mask }
        func analyserTapWindow(afterDynamics: Bool, frames count: Int) -> EQAnalyserTapWindow? {
            frames.append(count)
            let peak = afterDynamics ? level.dynamics : level.eq
            var left = [Float](repeating: 0, count: count)
            left[count / 2] = -peak
            return EQAnalyserTapWindow(left: left, right: left.map { $0 * 0.5 }, sampleRate: rate)
        }
    }

    // MARK: The taps

    func testConsecutiveTapReadsOverlapAndFitTheRingAtEveryRate() {
        for rate in F.rates {
            let plan = SignalPathTapPeaks.plan(sampleRate: rate)
            XCTAssertLessThanOrEqual(plan.frames, Int(UnifiedGraphAnalyserTaps.capacityFrames) / 2, "\(rate)")
            XCTAssertGreaterThanOrEqual(Double(plan.frames), plan.interval * rate * 1.49, "no gap between two reads at \(rate)")
            XCTAssertLessThanOrEqual(plan.interval, 0.25, "\(rate)")
            XCTAssertGreaterThan(plan.interval, 0.02, "\(rate)")
        }
    }

    func testTapPeaksAreTheLoudestSinceTheLastTakePerChannel() {
        let taps = Taps()
        let peaks = SignalPathTapPeaks(source: taps, sampleRate: { taps.rate }, isPaused: { false })
        taps.level = (0.25, 0.5)
        peaks.poll()
        taps.level = (0.125, 0.75)
        peaks.poll()
        XCTAssertGreaterThan(taps.installs, 0)
        XCTAssertEqual(peaks.take(), [Kind.afterEQ.stageKind: [0.25, 0.125], Kind.afterDynamics.stageKind: [0.75, 0.375]])
        XCTAssertTrue(peaks.take().isEmpty, "taken once")
        taps.rate = 96_000
        let stale = SignalPathTapPeaks(source: taps, sampleRate: { 48_000 }, isPaused: { false })
        stale.poll()
        XCTAssertTrue(stale.take().isEmpty, "a window from a graph at another rate is not used")
    }

    func testTheTapDemandFollowsPauseRestartAndTheEnd() {
        let taps = Taps()
        var paused = false
        let peaks = SignalPathTapPeaks(source: taps, sampleRate: { 48_000 }, isPaused: { paused })
        peaks.poll()
        XCTAssertEqual(taps.analyserTapDemand, 0b11)
        paused = true
        peaks.poll()
        XCTAssertEqual(taps.analyserTapDemand, 0, "the overload step-down idles the taps")
        paused = false
        peaks.poll()
        XCTAssertEqual(taps.analyserTapDemand, 0b11)
        taps.analyserTapDemand = 0
        peaks.poll()
        XCTAssertEqual(taps.analyserTapDemand, 0b11, "a restarted session is asked again")
        peaks.end()
        XCTAssertEqual(taps.analyserTapDemand, 0, "leaving the page releases the taps")
        taps.isAnalysisRunning = false
        peaks.poll()
        XCTAssertEqual(taps.analyserTapDemand, 0, "nothing is asked while stopped")
    }

    /// The page that opens next may set its own demand before this page has gone.
    func testClosingThePageLeavesTheDemandOfThePageThatOpenedAlone() {
        for next in [UInt8(1), 2] {
            let taps = Taps()
            let peaks = SignalPathTapPeaks(source: taps, sampleRate: { 48_000 }, isPaused: { false })
            peaks.poll()
            taps.setAnalyserTapDemand(next)
            peaks.poll()
            XCTAssertEqual(taps.analyserTapDemand, next, "a last read does not take the taps back")
            peaks.end()
            XCTAssertEqual(taps.analyserTapDemand, next, "the Equalizer or Meters page keeps its tap")
        }
        // The other way round: a page that closes late clears the demand this page set.
        let taps = Taps()
        taps.analyserTapDemand = 1
        let peaks = SignalPathTapPeaks(source: taps, sampleRate: { 48_000 }, isPaused: { false })
        peaks.poll()
        XCTAssertEqual(taps.analyserTapDemand, 0b11)
        taps.setAnalyserTapDemand(0)
        peaks.poll()
        XCTAssertEqual(taps.analyserTapDemand, 0b11)
    }

    // MARK: The margins

    func testMarginsNameWhatWasMeasured() {
        var hold = SignalPathPeakHold()
        let present = Set([Kind.input, .program, .output].map(\.stageKind))
        XCTAssertEqual(hold.margins(present: present).map(\.value), [.silent, .notMeasured, .notMeasured, .silent, .silent])
        hold.merge(SignalPathLive(peakDBFS: [Kind.input.stageKind: [-12, -6], Kind.output.stageKind: [-20, -9, 1.5]]))
        hold.merge(SignalPathLive(peakDBFS: [Kind.input.stageKind: [-30, -30], Kind.output.stageKind: [-20, -9, -40]]))
        let margins = hold.margins(present: present)
        XCTAssertEqual(margins.map(\.point), Kind.allCases)
        XCTAssertEqual(margins[0].value, .margin(db: 6, lane: 1), "the loudest peak is held")
        XCTAssertEqual(margins[4].value, .margin(db: -1.5, lane: 2), "over full scale is negative")
        XCTAssertEqual(margins[4].text(laneLabels: ["L", "R", "Sub"]), "-1.5 dB · Sub")
        XCTAssertEqual(margins[0].text(laneLabels: ["L", "R"]), "6.0 dB", "a stereo path does not name the channel")
        XCTAssertEqual(margins[1].text(laneLabels: []), "Not measured")
        XCTAssertEqual(margins[3].text(laneLabels: []), "—")
        hold.reset()
        XCTAssertEqual(hold.margins(present: present)[0].value, .silent)
    }

    func testAChangedChainStartsTheMarginsAgainAndSkipsTheReadingsThatStraddleIt() async {
        let source = FakeSignalPathSource(F.snapshot(F.stereo(48_000)))
        let kind = Kind.output.stageKind
        source.liveValue = SignalPathLive(peakDBFS: [kind: [-3, -3]])
        let page = SignalPathPageModel(source: source)
        func output() -> SignalPathPeakMargin.Value? { page.margins.last?.value }
        await page.pollOnce()
        XCTAssertEqual(output(), .margin(db: 3, lane: 0))
        var changed = F.stereo(48_000)
        changed.stages[2].params = [0.5]
        source.snap = F.snapshot(changed)
        for reading in 1...3 {
            await page.pollOnce()
            XCTAssertEqual(output(), .silent, "reading \(reading) can still hold a peak of the old chain")
        }
        source.liveValue = SignalPathLive(peakDBFS: [kind: [-9, -9]])
        await page.pollOnce()
        XCTAssertEqual(output(), .margin(db: 9, lane: 0))
        // Stopped and started again, perhaps with other settings: the last peak from before the stop is not used either.
        source.running = false
        await page.refresh()
        source.running = true
        for reading in 1...3 {
            await page.pollOnce()
            XCTAssertEqual(output(), .silent, "reading \(reading) after a restart")
        }
        await page.pollOnce()
        XCTAssertEqual(output(), .margin(db: 9, lane: 0))
    }

    /// Head tracking writes the pose into the running spec all the time; the margins must survive it. Any other change of the
    /// chain still starts them again.
    func testHeadMovementDoesNotStartTheMarginsAgain() async throws {
        let taps = 4, orientations = 3
        var responses = [Float](repeating: 0, count: orientations * 2 * 2 * taps)
        for cell in 0..<orientations {
            responses[cell * 4 * taps] = 1
            responses[(cell * 4 + 3) * taps] = 1
        }
        let host = try UnifiedGraphHost(spec: UnifiedGraphTranslator.layoutSpec(
            layoutIdentifier: UInt32(N60_LAYOUT_STEREO.rawValue), sampleRate: 48_000,
            binaural: UnifiedGraphTranslator.BinauralProfile(
                taps: UInt32(taps), orientations: UInt32(orientations), yawStartDeg: -30, yawStepDeg: 30, wrap: 0,
                equalEarChannel: -1, responses: responses),
            protection: false))
        defer { host.release() }
        let kind = try XCTUnwrap(Kind.allCases.map(\.stageKind).first { point in host.spec.stages.contains { $0.kind == point } })
        func measured(_ page: SignalPathPageModel) -> SignalPathPeakMargin.Value? {
            page.margins.first { $0.point.stageKind == kind }?.value
        }
        let source = FakeSignalPathSource(F.snapshot(host.appliedSpec))
        source.liveValue = SignalPathLive(peakDBFS: [kind: [-3, -3]])
        let page = SignalPathPageModel(source: source)
        await page.pollOnce()
        source.liveValue = SignalPathLive(peakDBFS: [kind: [-20, -20]])
        for yaw in [Float(5), 10, -30] {
            let before = host.appliedSpec
            _ = try host.setBinauralPose(yaw: yaw, pitch: 2, roll: 1)
            XCTAssertNotEqual(host.appliedSpec, before, "the pose is part of the running spec")
            source.snap = F.snapshot(host.appliedSpec)
            await page.pollOnce()
            XCTAssertEqual(measured(page), .margin(db: 3, lane: 0), "yaw \(yaw)")
        }
        var changed = host.appliedSpec
        let binaural = try XCTUnwrap(changed.stages.firstIndex { $0.stageId == N60_LSTAGE_BINAURAL })
        let last = changed.stages[binaural].params.count - 1
        changed.stages[binaural].params[last] += 0.25
        source.snap = F.snapshot(changed)
        await page.pollOnce()
        XCTAssertEqual(measured(page), .silent, "another head profile is another chain")
    }

    // MARK: Through the engine

    // MARK: The chain (G34)

    func testAMovedHeadIsTheSameChainAndAnythingElseIsNot() {
        func spec(_ kind: n60_stage_kind, _ params: [Float]) -> UnifiedGraphSpec {
            UnifiedGraphSpec(sampleRate: 384_000, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2,
                             stages: [UnifiedGraphStageSpec(kind: kind.rawValue, stageId: 9, laneA: 0, laneMask: 3, params: params)])
        }
        func same(_ a: UnifiedGraphSpec, _ b: UnifiedGraphSpec) -> Bool { SignalPathChain(spec: a) == SignalPathChain(spec: b) }
        let base = spec(N60_STAGE_BINAURAL, [0, 0, 0, 4, 5, 6])
        XCTAssertTrue(same(base, spec(N60_STAGE_BINAURAL, [30, -5, 2, 4, 5, 6])))
        XCTAssertFalse(same(base, spec(N60_STAGE_BINAURAL, [0, 0, 0, 4, 5, 7])))
        XCTAssertFalse(same(base, spec(N60_STAGE_BINAURAL, [0, 0, 0, 4, 5, 6, 0])))
        XCTAssertFalse(same(base, spec(N60_STAGE_GAIN, [0, 0, 0, 4, 5, 6])))
        XCTAssertTrue(same(spec(N60_STAGE_ANALYSER_TAP_EQ, [0]), spec(N60_STAGE_ANALYSER_TAP_EQ, [1])))
        XCTAssertFalse(same(spec(N60_STAGE_GAIN, [0]), spec(N60_STAGE_GAIN, [1])))
        var moved = base
        moved.stages[0].stageId = 10
        XCTAssertFalse(same(base, moved))
        moved = base
        moved.sampleRate = 192_000
        XCTAssertFalse(same(base, moved))
        moved = base
        moved.stages = []
        XCTAssertFalse(same(base, moved))
    }

    /// The largest profile the graph takes: 8,388,608 response floats and a tail of as many. The page compares it once a second
    /// on the main thread while the head moves. Copying the profile and comparing the copies, as before, took about 140 ms here
    /// in a Debug build and this about 2 ms.
    func testComparingTheLargestHeadProfileIsShort() {
        var params = [Float](repeating: 0.25, count: 5 + 2 * UnifiedGraphTranslator.binauralMaxResponseFloats)
        let stage = UnifiedGraphStageSpec(kind: N60_STAGE_BINAURAL.rawValue, stageId: 9, laneA: 0, laneMask: 3, params: params)
        let a = UnifiedGraphSpec(sampleRate: 384_000, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2, stages: [stage])
        var b = a
        params[0] = 12  // its own storage, as after a pose post
        b.stages[0].params = params
        let clock = ContinuousClock(), budget: (moved: Duration, still: Duration) = (.milliseconds(40), .milliseconds(1))
        var equal = true
        let moved = (0..<5).map { _ in clock.measure { equal = equal && SignalPathChain(spec: a) == SignalPathChain(spec: b) } }.min()!
        let still = (0..<5).map { _ in clock.measure { equal = equal && SignalPathChain(spec: a) == SignalPathChain(spec: a) } }.min()!
        XCTAssertTrue(equal)
        XCTAssertLessThan(moved, budget.moved, "a copy and an element-wise compare of this profile take longer")
        XCTAssertLessThan(still, budget.still, "shared storage is not read")
    }

    private final class Visible: MeterVisibilityProviding { var metersAreVisible = true }

    /// G33: the graph's peaks are cleared by each read. A burst that another reader of the diagnostics (a running Headroom
    /// Assistant, the source-rate probe, a report) takes between two polls still reaches the margins,
    /// and reaches the meters with no page open too. `SignalPathEndToEndTests` holds the routed session's case.
    func testABurstAnotherDiagnosticsReaderTookStillReachesTheMarginsAtEveryRate() async throws {
        let visible = Visible()
        defer { ProductionMeterHub.resetForTesting() }
        for rate in F.rates {
            ProductionMeterHub.resetForTesting(visibility: visible)
            let device = AudioOutputDevice(
                deviceID: 9_742, uid: "e31-stolen", name: "Out", nominalSampleRate: rate,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device]))
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: device.uid)
            let session = try CoreAudioTransportSession(testingSelectedOutput: device, sampleRate: rate)
            defer { session.stop(fadeOut: false) }
            XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)))
            session.markIOStartedForTesting()
            try engine.installTestingStereoSession(session)
            let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
            let source = EngineSignalPathSource(engine: engine)
            source.beginLive()
            let hub = ProductionMeterHub.shared(for: engine)
            let page = SignalPathPageModel(source: source)
            func play(_ level: Float) throws {
                let block = [Float](repeating: level, count: 1_024)
                for _ in 0..<Int((rate * 0.1 / 1_024).rounded(.up)) {
                    _ = try host.processOffline(input: [block, block], frames: block.count)
                }
            }
            func poll() async throws {
                hub.pollOnce()
                try await Task.sleep(for: .milliseconds(120))
                await page.pollOnce()
            }
            for _ in 0..<5 {
                try play(0.05)
                try await poll()
            }
            try play(0.5)
            let other = engine.diagnosticsSnapshot()
            XCTAssertEqual(try XCTUnwrap(other.renderKernelDiagnostics).inputMeter.peakLeft, 0.5, accuracy: 0.001, "it took the burst at \(rate)")
            _ = engine.productionTransportMeterSnapshot()
            try play(0.05)
            try await poll()
            for point in [Kind.input, .program, .output] {
                guard case .margin(let db, _)? = page.margins.first(where: { $0.point == point })?.value else {
                    XCTFail("\(point) at \(rate): \(page.margins)")
                    continue
                }
                XCTAssertEqual(db, 6.02, accuracy: 0.1, "\(point) at \(rate)")
            }
            // Handed over once: the live value falls back with the programme.
            try play(0.05)
            try await poll()
            XCTAssertLessThan(try XCTUnwrap(page.live.peakDBFS[Kind.input.stageKind]?.first), -25, "\(rate)")
            source.endLive()
            try play(0.5)
            _ = engine.diagnosticsSnapshot()
            for expected in [Float(0.5), 0] {
                let meters = try XCTUnwrap(engine.diagnosticsSnapshot(for: .meters).renderKernelDiagnostics)
                XCTAssertEqual(meters.inputMeter.peakLeft, expected, accuracy: 0.001, "the meters get it without a page, once, at \(rate)")
            }
        }
    }

    /// The page's own source, the shared hub and the running stereo graph: a -6 dBFS tone shows a 6 dB margin at the
    /// input, 9.1 dB from the EQ on (an input gain of 0.7) and 15.1 dB at the output (a master gain of a half).
    func testThePageShowsTheMarginsOfARunningStereoGraphAtEveryRate() async throws {
        let visible = Visible()
        defer { ProductionMeterHub.resetForTesting() }
        for rate in F.rates {
            ProductionMeterHub.resetForTesting(visibility: visible)
            let device = AudioOutputDevice(
                deviceID: 9_741, uid: "e31-peaks", name: "Out", nominalSampleRate: rate,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device]))
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: device.uid)
            let session = try CoreAudioTransportSession(testingSelectedOutput: device, sampleRate: rate)
            defer { session.stop(fadeOut: false) }
            let storage = DSPGraphSnapshotStorage(unityAt: rate)
            storage.value.inputGainLinear = 0.7
            storage.value.masterGainLinear = 0.5
            XCTAssertTrue(session.publishForTesting(storage))
            session.markIOStartedForTesting()
            try engine.installTestingStereoSession(session)
            let host = try XCTUnwrap(session.unifiedGraphHostForTesting)

            let source = EngineSignalPathSource(engine: engine)
            source.beginLive()
            let hub = ProductionMeterHub.shared(for: engine)
            let page = SignalPathPageModel(source: source)
            let tone = (0..<1_024).map { Float(0.5 * sin(2 * Double.pi * Double($0) / 64)) }
            func play() throws {
                for _ in 0..<Int((rate * 0.45 / 1_024).rounded(.up)) {
                    _ = try host.processOffline(input: [tone, tone], frames: tone.count)
                }
            }
            try play()
            for _ in 0..<6 {
                try play()
                hub.pollOnce()
                try await Task.sleep(for: .milliseconds(120))
                await page.pollOnce()
            }
            let values = Dictionary(uniqueKeysWithValues: page.margins.map { ($0.point, $0.value) })
            func db(_ point: Kind) -> Double {
                guard case .margin(let db, _)? = values[point] else { return .nan }
                return db
            }
            XCTAssertEqual(db(.input), 6.02, accuracy: 0.1, "input at \(rate): \(values)")
            XCTAssertEqual(db(.output), 15.14, accuracy: 0.1, "output at \(rate): \(values)")
            for point in [Kind.afterEQ, .afterDynamics, .program] {
                XCTAssertEqual(db(point), 9.12, accuracy: 0.1, "\(point) at \(rate): \(values)")
            }
            // The overload step-down pauses the taps: their last peak is no longer a live value, the margin stays.
            let live = try XCTUnwrap(source.live())
            XCTAssertNotNil(live.peakDBFS[Kind.afterEQ.stageKind], "\(rate)")
            ProductionMeterHub.stepDownThrottled = true
            defer { ProductionMeterHub.stepDownThrottled = false }
            try await Task.sleep(for: .milliseconds(400))
            hub.pollOnce()
            await page.pollOnce()
            XCTAssertNil(page.live.peakDBFS[Kind.afterEQ.stageKind], "\(rate)")
            XCTAssertNil(page.live.peakDBFS[Kind.afterDynamics.stageKind], "\(rate)")
            XCTAssertNil(page.live.peakDBFS[Kind.program.stageKind], "the step-down pauses this meter too at \(rate)")
            XCTAssertNotNil(page.live.peakDBFS[Kind.output.stageKind], "\(rate)")
            XCTAssertEqual(page.margins.first { $0.point == .afterEQ }?.value, values[.afterEQ], "\(rate)")
            source.endLive()
            XCTAssertEqual(ProductionMeterHub.signalPathReaders, 0)
            XCTAssertEqual(session.analyserTapDemand, 0)
        }
    }
}
