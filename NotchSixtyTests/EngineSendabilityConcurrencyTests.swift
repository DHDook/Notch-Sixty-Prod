import CoreAudio
import XCTest
@testable import NotchSixty

/// E40 S4: every engine type whose lock changed, used from many threads at once. The assertions check that no reader sees a
/// half-made value; run under Thread Sanitizer, the same tests also report any access the locks miss.
final class EngineSendabilityConcurrencyTests: XCTestCase {
    private static let threads = 8
    private static let rounds = 200

    override func tearDown() {
        GraphStereoRig.restoreOutputProtection()
        super.tearDown()
    }

    private func concurrently(_ body: @Sendable (Int) -> Void) {
        DispatchQueue.concurrentPerform(iterations: Self.threads, execute: body)
    }

    // MARK: Launch policies and process-wide counters

    func testGraphHostIDsStayUniqueAcrossThreads() {
        let seen = Guarded<[GraphHostInstanceID]>([])
        concurrently { _ in
            let mine = (0..<Self.rounds).map { _ in GraphHostInstanceID.next() }
            seen.update { $0 += mine }
        }
        XCTAssertEqual(seen.value.count, Self.threads * Self.rounds)
        XCTAssertEqual(Set(seen.value).count, seen.value.count)
    }

    func testLaunchPoliciesCanBeReadWhileTheyAreSet() {
        let idle = IdleRenderPolicy.isEnabled, parallel = ParallelRenderPolicy.isEnabled, tuning = UnifiedGraphLiveHeadphoneTuning.isOn
        defer {
            IdleRenderPolicy.setEnabledForTesting(idle)
            ParallelRenderPolicy.setEnabledForTesting(parallel)
            UnifiedGraphLiveHeadphoneTuning.set(tuning)
        }
        concurrently { thread in
            for round in 0..<Self.rounds {
                if thread == 0 {
                    IdleRenderPolicy.setEnabledForTesting(round.isMultiple(of: 2))
                    ParallelRenderPolicy.setEnabledForTesting(round.isMultiple(of: 2))
                    UnifiedGraphLiveHeadphoneTuning.set(round.isMultiple(of: 2))
                } else {
                    _ = IdleRenderPolicy.isEnabled
                    _ = ParallelRenderPolicy.isEnabled
                    _ = UnifiedGraphLiveHeadphoneTuning.isOn
                }
            }
        }
        XCTAssertFalse(IdleRenderPolicy.isEnabled, "the last value set")
        XCTAssertFalse(ParallelRenderPolicy.isEnabled)
        XCTAssertFalse(UnifiedGraphLiveHeadphoneTuning.isOn)
    }

    /// The flag is written on the main actor while graph configurations read the scheme on other threads.
    @MainActor
    func testTheFIRSchemeAndTheProtectionPolicyCanBeReadWhileTheyChange() async {
        let known = [UnifiedGraphFIRScheme.uniform, UnifiedGraphFIRScheme.nonUniform]
        var independent = OutputProtectionSettings()
        independent.independent = true
        let allowed: [UnifiedGraphOutputProtection?] = [
            nil, UnifiedGraphOutputProtection(OutputProtectionSettings()), UnifiedGraphOutputProtection(independent)]
        let previous = UnifiedGraphOutputProtection.apply(settings: independent)
        defer {
            UnifiedGraphOutputProtection.apply(settings: previous)
            UnifiedGraphFIRScheme.refresh()
            UnifiedGraphOutputProtection.refresh()
        }
        let readers = (0..<Self.threads).map { _ in
            Task.detached {
                (0..<Self.rounds).allSatisfy { _ in
                    known.contains(UnifiedGraphFIRScheme.current()) && allowed.contains(UnifiedGraphOutputProtection.current())
                }
            }
        }
        for round in 0..<Self.rounds {
            UnifiedGraphFIRScheme.refresh()
            UnifiedGraphOutputProtection.refresh(settings: round.isMultiple(of: 2) ? independent : OutputProtectionSettings())
            UnifiedGraphOutputProtection.apply(settings: independent)
        }
        for reader in readers {
            let consistent = await reader.value
            XCTAssertTrue(consistent)
        }
    }

    // MARK: Design caches

    func testTheLinearPhaseEQCacheIsSharedByThreads() {
        var equaliser = EQRenderHarness.peakConfiguration(gainDB: 6, frequency: 1_000)
        equaliser.phaseMode = .linearPhase
        equaliser.linearPhaseLength = .ms21
        let configuration = equaliser
        let cache = EQGroupFIRCache()
        let failures = Guarded(0)
        concurrently { _ in
            for _ in 0..<4 {
                do { _ = try cache.design(configuration, sampleRate: 48_000) } catch { failures.update { $0 += 1 } }
                _ = cache.designCount
            }
        }
        XCTAssertEqual(failures.value, 0)
        let settled = cache.designCount
        XCTAssertGreaterThan(settled, 0)
        XCTAssertNoThrow(try cache.design(configuration, sampleRate: 48_000))
        XCTAssertEqual(cache.designCount, settled, "a design already made is not made again")
    }

    func testTheRoomCorrectionRateCacheIsSharedByThreads() throws {
        let frequencies = try RoomCorrectionCore.gridFrequencies()
        let grid = RoomCorrectionGridDesign(
            correctionDB: frequencies.map { $0 < 1_000 ? -3 : 0 },
            correctionPhaseRadians: [Double](repeating: 0, count: frequencies.count),
            coherence: [Double](repeating: 0, count: frequencies.count), seatContribution: [])
        let design = RoomCorrectionMultiLaneDesign(
            latencyMode: .video, laneCount: 2,
            lanes: [RoomCorrectionLaneDesign(lane: 0, grid: grid), RoomCorrectionLaneDesign(lane: 1, grid: grid)])
        let cache = RoomCorrectionRateCache()
        let failures = Guarded(0)
        concurrently { thread in
            for _ in 0..<3 {
                do { _ = try cache.plan(for: design, sampleRate: thread.isMultiple(of: 2) ? 44_100 : 48_000) } catch {
                    failures.update { $0 += 1 }
                }
                _ = cache.synthesisCount
            }
        }
        XCTAssertEqual(failures.value, 0)
        let settled = cache.synthesisCount
        XCTAssertGreaterThan(settled, 0)
        XCTAssertNoThrow(try cache.plan(for: design, sampleRate: 48_000))
        XCTAssertEqual(cache.synthesisCount, settled, "a filter already made is not made again")
    }

    // MARK: The graph host

    /// The spec a host records is read off the publishing thread while graphs are published into it.
    func testAHostsRecordedSpecIsAlwaysOneThatWasPublished() throws {
        func graph(_ gain: Float, stages: UInt32) -> UnifiedGraphSpec {
            UnifiedGraphSpec(
                sampleRate: 48_000, maxBlockFrames: 512, inputChannels: 2, outputChannels: 2,
                stages: (1...stages).map { UnifiedGraphStageSpec(kind: N60_STAGE_GAIN.rawValue, stageId: $0, laneA: N60_LANE_ALL, params: [gain]) },
                denoiserPark: nil)
        }
        let specs = [graph(1, stages: 1), graph(0.5, stages: 2)]
        let host = try UnifiedGraphHost(spec: specs[0])
        defer { host.release() }
        let strangers = Guarded(0), done = Guarded(false)
        let readers = DispatchGroup()
        for _ in 0..<4 {
            DispatchQueue.global().async(group: readers) {
                while !done.value {
                    if !specs.contains(host.recordedSpec) { strangers.update { $0 += 1 } }
                }
            }
        }
        let silence = [[Float]](repeating: [Float](repeating: 0, count: 512), count: 2)
        for round in 1...40 {
            XCTAssertNoThrow(try host.apply(specs[round % 2]))
            _ = try host.processOffline(input: silence, frames: 512)
        }
        done.update { $0 = true }
        readers.wait()
        XCTAssertEqual(strangers.value, 0)
        XCTAssertEqual(host.recordedSpec, specs[0])
    }

    // MARK: The driver path's capture source

    /// The steering timer's step runs on its own queue while the control plane reads the source and closes it.
    func testTheCaptureSourceCanBeReadAndClosedWhileItSteers() throws {
        let ring = VirtualDeviceCaptureTests.MemoryRing(channels: 2, rate: 48_000)
        let source = VirtualDeviceCaptureSource(
            mapper: VirtualDeviceCaptureTests.FakeMapper(ring: ring),
            access: VirtualDeviceCaptureTests.FakePlugIn())
        let bridge = try XCTUnwrap(N60RealtimeAudioBridgeCreate(4096))
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        for _ in 0..<10 {
            try source.open(
                .init(outputUID: "dac", dacRate: 48_000, dacRates: [48_000], layout: .stereo, maxCallbackFrames: 512,
                      appGroupID: "ABCDE12345.group.n60vd", plugIn: 77), bridge: bridge)
            let opened = source
            concurrently { thread in
                for round in 0..<50 {
                    switch thread {
                    case 0: opened.steerOnce(dt: 0.25)
                    case 1: if round == 25 { opened.close() }
                    default:
                        _ = (opened.counters?.fillFrames, opened.lastScalar, opened.lastScalarStatus, opened.isOpen, opened.pump)
                    }
                }
            }
            XCTAssertFalse(source.isOpen)
            XCTAssertNil(source.pump)
            XCTAssertNil(source.counters)
        }
    }

    // MARK: The rack's fault monitor

    /// Monitoring started again while a check of the timer before it may still run on the monitor's queue.
    func testTheRackFaultMonitorCanBeStoppedAndStartedAgain() throws {
        let runtime = try AudioUnitLiveRackRuntime(
            format: AudioUnitRackProcessingFormat(sampleRate: 48_000, channelCount: 2, maximumFramesPerSlice: 64),
            totalLatencyFrames: 0,
            stages: [AudioUnitLiveBypassStage(slotIndex: 0, component: nil, channelCount: 2, latencyFrames: 0)],
            componentsBySlot: [nil])
        let faults = Guarded(0)
        for _ in 0..<6 {
            runtime.startFaultMonitoring { _ in faults.update { $0 += 1 } }
            Thread.sleep(forTimeInterval: 0.101)
            runtime.stopFaultMonitoring()
        }
        XCTAssertEqual(faults.value, 0, "a healthy rack reports nothing")
    }
}
