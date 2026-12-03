import CoreAudio
import XCTest
@testable import NotchSixty

/// Regression coverage for the RC safety/reliability fixes: software master
/// volume persistence and start gain, wake/recovery retry policy, activity-based
/// N-channel activation gating, and LFE playback gain.
final class RCSafetyReliabilityTests: XCTestCase {
    // MARK: Master volume

    @MainActor
    func testSoftwareVolumeIsRestoredPerOutputOnFirstSync() throws {
        let store = InMemoryMasterVolumeStore()
        store.stored["dac"] = MasterVolumeConfiguration(level: 0.4, muted: false)
        let engine = makeEngine(store: store)

        try engine.selectOutput(uid: "dac")

        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.4, accuracy: 1.0e-9)
        XCTAssertEqual(engine.masterVolumeCapabilities.controlMode, .softwareDSP)
    }

    @MainActor
    func testSoftwareVolumeChangesArePersistedForSelectedOutput() throws {
        let store = InMemoryMasterVolumeStore()
        let engine = makeEngine(store: store)
        try engine.selectOutput(uid: "dac")

        try engine.setMasterVolumeLevel(0.6)
        try engine.setMasterMuted(true)

        XCTAssertEqual(store.stored["dac"], MasterVolumeConfiguration(level: 0.6, muted: true))
    }

    @MainActor
    func testResyncForSameOutputDoesNotOverwriteCurrentLevel() throws {
        let store = InMemoryMasterVolumeStore()
        let volume = SoftwareOnlyVolumeController()
        let engine = makeEngine(store: store, volume: volume)
        try engine.selectOutput(uid: "dac")
        try engine.setMasterVolumeLevel(0.6)

        store.stored["dac"] = MasterVolumeConfiguration(level: 0.9, muted: false)
        volume.onExternalChange?()

        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6, accuracy: 1.0e-9)
    }

    @MainActor
    func testSwitchingOutputsRestoresEachOutputsOwnLevel() throws {
        let store = InMemoryMasterVolumeStore()
        store.stored["dac"] = MasterVolumeConfiguration(level: 0.3, muted: false)
        store.stored["headphones"] = MasterVolumeConfiguration(level: 0.7, muted: false)
        let engine = makeEngine(store: store)

        try engine.selectOutput(uid: "dac")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.3, accuracy: 1.0e-9)
        try engine.selectOutput(uid: "headphones")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.7, accuracy: 1.0e-9)
        try engine.selectOutput(uid: "dac")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.3, accuracy: 1.0e-9)
    }

    func testUserDefaultsStoreUsesSafeFirstUseLevelAndRoundTrips() throws {
        let suite = "com.dhdook.NotchSixty.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsMasterVolumeStore(defaults: defaults)

        XCTAssertEqual(
            store.restoredSoftwareVolume(forOutputUID: "never-seen"),
            MasterVolumeConfiguration(
                level: UserDefaultsMasterVolumeStore.firstUseSoftwareLevel,
                muted: false
            )
        )
        XCTAssertEqual(
            try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(
                forLevel: UserDefaultsMasterVolumeStore.firstUseSoftwareLevel
            )),
            -18,
            accuracy: 1e-9,
            "first use stays at −18 dB"
        )

        store.storeSoftwareVolume(MasterVolumeConfiguration(level: 0.55, muted: true), forOutputUID: "dac")
        XCTAssertEqual(
            UserDefaultsMasterVolumeStore(defaults: defaults).restoredSoftwareVolume(forOutputUID: "dac"),
            MasterVolumeConfiguration(level: 0.55, muted: true)
        )
    }

    /// Levels saved under the cubic taper keep their dB after the update, so
    /// nothing plays louder; entries saved under the loudness taper are read
    /// as they are.
    func testUserDefaultsStoreConvertsCubicTaperLevelsAtTheSameDecibels() throws {
        let suite = "com.dhdook.NotchSixty.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(
            [
                "old": ["level": 0.5, "muted": false],
                "silent": ["level": 0.0, "muted": true],
                "full": ["level": 1.0, "muted": false],
            ],
            forKey: UserDefaultsMasterVolumeStore.defaultsKey
        )
        let store = UserDefaultsMasterVolumeStore(defaults: defaults)

        let old = try XCTUnwrap(store.restoredSoftwareVolume(forOutputUID: "old"))
        XCTAssertEqual(
            try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(forLevel: old.level)),
            20 * 3 * log10(0.5),
            accuracy: 1e-9,
            "same −18.06 dB as the cubic taper gave"
        )
        XCTAssertEqual(old.level, 0.286, accuracy: 0.001)
        XCTAssertEqual(store.restoredSoftwareVolume(forOutputUID: "silent"), MasterVolumeConfiguration(level: 0, muted: true))
        XCTAssertEqual(store.restoredSoftwareVolume(forOutputUID: "full")?.level, 1)

        store.storeSoftwareVolume(old, forOutputUID: "old")
        XCTAssertEqual(
            try XCTUnwrap(UserDefaultsMasterVolumeStore(defaults: defaults).restoredSoftwareVolume(forOutputUID: "old")).level,
            old.level,
            accuracy: 1e-12,
            "converted once, not again on the next launch"
        )
    }

    @MainActor
    func testStereoTransportStartGraphCarriesSoftwareMasterGainAndMute() throws {
        let engine = makeEngine(store: InMemoryMasterVolumeStore())
        try engine.selectOutput(uid: "dac")
        try engine.setMasterVolumeLevel(0.5)

        let graph = try engine.stereoTransportStartGraph(sampleRate: 48_000)
        XCTAssertEqual(graph.masterGainLinear, 0.316_228, accuracy: 1.0e-6, "0.5 on the loudness taper is −10 dB")

        try engine.setMasterMuted(true)
        XCTAssertEqual(try engine.stereoTransportStartGraph(sampleRate: 48_000).masterGainLinear, 0)
    }

    func testSoftwareTaperGivesFineLowLevelControl() throws {
        XCTAssertEqual(MasterVolumeConfiguration.softwareTaperGain(forLevel: 1), 1)
        XCTAssertEqual(MasterVolumeConfiguration.softwareTaperGain(forLevel: 0), 0)
        // Loudness taper: −10 dB (half as loud) per halving of the position.
        XCTAssertEqual(try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(forLevel: 0.5)), -10, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(forLevel: 0.25)), -20, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(forLevel: 0.75)), -4.15, accuracy: 0.01)
        let topStep = try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(forLevel: 15.0 / 16.0))
        XCTAssertEqual(topStep, -0.93, accuracy: 0.01, "fine control near full scale")
        for db in stride(from: -80.0, through: 0, by: 2.5) {
            XCTAssertEqual(
                try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(
                    forLevel: MasterVolumeConfiguration.level(forSoftwareTaperDB: db)
                )),
                db,
                accuracy: 1e-9
            )
        }
        let levels = (1...16).map { Double($0) / 16 }
        let steps = zip(levels.dropFirst(), levels).map {
            MasterVolumeConfiguration.softwareTaperDB(forLevel: $0)!
                - MasterVolumeConfiguration.softwareTaperDB(forLevel: $1)!
        }
        XCTAssertTrue(steps.allSatisfy { $0 > 0 }, "taper is monotonic")
        XCTAssertNil(MasterVolumeConfiguration.softwareTaperDB(forLevel: 0))
    }

    // MARK: Wake and recovery

    func testIdleMayEnterOutputRecoveryForResumeAfterWake() {
        XCTAssertTrue(AudioLifecycleStateMachine.canTransition(from: .idle, to: .recoveringOutput))
        var machine = AudioLifecycleStateMachine()
        XCTAssertNoThrow(try machine.transition(to: .recoveringOutput))
        XCTAssertNoThrow(try machine.transition(to: .stopping))
        XCTAssertNoThrow(try machine.transition(to: .idle))
    }

    func testRecoveryBuildRetriesBackOffAndEventuallyFail() {
        let delays = (1...8).map {
            OutputRecoveryRetryPolicy.buildRetryDelay(afterConsecutiveFailures: $0)
        }
        XCTAssertEqual(delays, [0.5, 1, 2, 4, 8, 10, 10, 10])
        XCTAssertFalse(OutputRecoveryRetryPolicy.shouldFail(afterConsecutiveFailures: 7))
        XCTAssertTrue(OutputRecoveryRetryPolicy.shouldFail(afterConsecutiveFailures: 8))
        XCTAssertEqual(OutputRecoveryRetryPolicy.buildRetryDelay(afterConsecutiveFailures: 1_000), 10)
    }

    // MARK: Realtime underrun

    func testMatchedRateUnderrunFadesPartialBlockAndRearmsGate() throws {
        let bridge = try XCTUnwrap(N60RealtimeAudioBridgeCreate(4_096))
        let host = try BridgeGraphTestSupport.attachUnityGraph(bridge, rate: 48_000)
        defer { N60RealtimeAudioBridgeDestroy(bridge); withExtendedLifetime(host) {} }
        N60RealtimeAudioBridgeConfigureOutputGate(bridge, 256, 1)

        let harness = StereoIOProcHarness(bridge: bridge)
        harness.capture(frames: 512, value: 0.5)
        _ = harness.render(frames: 256)
        XCTAssertTrue(N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen)

        harness.capture(frames: 100, value: 0.5)
        let full = harness.render(frames: 256)
        XCTAssertEqual(full[200], 0.5, accuracy: 1.0e-3)

        // 100 frames remain for a 256-frame callback.
        let partial = harness.render(frames: 256)
        XCTAssertGreaterThan(partial[0], 0.45)
        XCTAssertLessThan(abs(partial[99]), 0.05, "partial block fades to zero")
        for index in 1..<100 {
            XCTAssertLessThanOrEqual(partial[index], partial[index - 1] + 1.0e-6)
        }
        XCTAssertTrue(partial[100...].allSatisfy { $0 == 0 })
        XCTAssertFalse(N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen, "gate re-armed after underrun")

        // Re-primes before audio resumes.
        harness.capture(frames: 100, value: 0.5)
        XCTAssertTrue(harness.render(frames: 256).allSatisfy { $0 == 0 })
        harness.capture(frames: 400, value: 0.5)
        let resumed = harness.render(frames: 256)
        XCTAssertTrue(N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen)
        XCTAssertEqual(resumed[200], 0.5, accuracy: 1.0e-3)
    }

    // A graph publish fades down, swaps, then fades up, waiting for each ramp
    // to be acknowledged. While the output gate is closed the output is
    // silent, so the ramp must still complete and be acknowledged; otherwise
    // the publish waits until input resumes and every later change stalls.
    func testTransitionRampsAreAcknowledgedWhileOutputGateIsClosed() throws {
        for sampleRate in Self.standardSampleRates {
            let bridge = try XCTUnwrap(N60RealtimeAudioBridgeCreate(4_096))
            let host = try BridgeGraphTestSupport.attachUnityGraph(bridge, rate: sampleRate)
            defer { N60RealtimeAudioBridgeDestroy(bridge); withExtendedLifetime(host) {} }
            N60RealtimeAudioBridgeConfigureOutputGate(bridge, 256, 1)
            let harness = StereoIOProcHarness(bridge: bridge)

            // Idle: the gate has never opened.
            assertRampAcknowledgedInSilence(bridge, harness, sampleRate: sampleRate)

            // After a matched-rate underrun re-armed the gate.
            harness.capture(frames: 512, value: 0.5)
            _ = harness.render(frames: 256)
            harness.capture(frames: 100, value: 0.5)
            _ = harness.render(frames: 256)
            _ = harness.render(frames: 256)
            XCTAssertFalse(N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen, "\(sampleRate) Hz")
            assertRampAcknowledgedInSilence(bridge, harness, sampleRate: sampleRate)

            // Audio resumes at the acknowledged unity gain after a re-prime.
            harness.capture(frames: 512, value: 0.5)
            let resumed = harness.render(frames: 256)
            XCTAssertTrue(N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen, "\(sampleRate) Hz")
            XCTAssertEqual(resumed[200], 0.5, accuracy: 1.0e-3, "\(sampleRate) Hz")
        }
    }

    func testTransitionRampsAreAcknowledgedWhileAdaptiveRateInputIsStarved() throws {
        let bridge = try XCTUnwrap(N60RealtimeAudioBridgeCreate(16_384))
        let host = try BridgeGraphTestSupport.attachUnityGraph(bridge, rate: 96_000)
        defer { N60RealtimeAudioBridgeDestroy(bridge); withExtendedLifetime(host) {} }
        XCTAssertTrue(N60RealtimeAudioBridgeConfigureAdaptiveSampleRate(bridge, 48_000, 96_000, 1_024))
        N60RealtimeAudioBridgeConfigureOutputGate(bridge, 256, 1)
        let harness = StereoIOProcHarness(bridge: bridge)

        harness.capture(frames: 4_096, value: 0.5)
        for _ in 0..<64 { _ = harness.render(frames: 256) }
        XCTAssertFalse(N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen, "input starved")
        assertRampAcknowledgedInSilence(bridge, harness, sampleRate: 96_000)
    }

    /// E37 S2b: the same starved-input ramp case on the clock core (program mode), plus the snapshot mapping and a
    /// starved block re-arming the gate. The harness stamps carry no host time, so the fill loop alone steers.
    func testClockSyncStereoBridgeMapsStatusRearmsGateAndAcknowledgesRamps() throws {
        for (input, output) in [(48_000.0, 96_000.0), (96_000.0, 44_100.0), (44_100.0, 384_000.0)] {
            let bridge = try XCTUnwrap(N60RealtimeAudioBridgeCreate(16_384))
            let host = try BridgeGraphTestSupport.attachUnityGraph(bridge, rate: output)
            defer { N60RealtimeAudioBridgeDestroy(bridge); withExtendedLifetime(host) {} }
            XCTAssertTrue(N60RealtimeAudioBridgeConfigureClockSync(bridge, input, output, 256, 256))
            N60RealtimeAudioBridgeConfigureOutputGate(bridge, 256, 1)
            let harness = StereoIOProcHarness(bridge: bridge)
            let label = "\(input) -> \(output) Hz"

            // Starved input: the gate stays closed and a ramp is acknowledged in silence.
            for _ in 0..<8 { _ = harness.render(frames: 256) }
            XCTAssertFalse(N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen, label)
            assertRampAcknowledgedInSilence(bridge, harness, sampleRate: output)

            // Prime and play: audio at unity, gate open, status mapped.
            harness.capture(frames: 8_192, value: 0.5)
            var last: [Float] = []
            var rendered = 0
            var captured = 0
            for _ in 0..<32 {
                last = harness.render(frames: 256)
                rendered += 256
                let due = Int((Double(rendered) * input / output).rounded()) - captured
                if due > 0 { harness.capture(frames: due, value: 0.5); captured += due }
            }
            var snapshot = N60RealtimeAudioBridgeGetSnapshot(bridge)
            XCTAssertTrue(snapshot.outputGateOpen, label)
            XCTAssertTrue(snapshot.clockSyncEnabled, label)
            XCTAssertTrue(snapshot.adaptiveSampleRateEnabled, label)
            XCTAssertEqual(last[200], 0.5, accuracy: 2.0e-3, label)
            XCTAssertEqual(snapshot.bufferedFrames, UInt32(snapshot.clock.fillFrames), label)
            XCTAssertGreaterThan(snapshot.clockLatencyFrames, 0, label)
            XCTAssertEqual(snapshot.clockInputRate, input, label)
            XCTAssertEqual(snapshot.clockOutputRate, output, label)

            // Run dry: the gate re-arms, starved frames are counted and the ramp is still acknowledged.
            for _ in 0..<200 where N60RealtimeAudioBridgeGetSnapshot(bridge).outputGateOpen {
                _ = harness.render(frames: 256)
            }
            snapshot = N60RealtimeAudioBridgeGetSnapshot(bridge)
            XCTAssertFalse(snapshot.outputGateOpen, "starvation re-arms the gate: \(label)")
            XCTAssertGreaterThan(snapshot.clock.starvedFrames, 0, label)
            assertRampAcknowledgedInSilence(bridge, harness, sampleRate: output)
        }
    }

    private static let standardSampleRates: [Double] = [
        44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000
    ]

    private func assertRampAcknowledgedInSilence(
        _ bridge: OpaquePointer,
        _ harness: StereoIOProcHarness,
        sampleRate: Double,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        N60RealtimeAudioBridgeRampTransitionGain(bridge, 0, 64)
        XCTAssertTrue(harness.render(frames: 256).allSatisfy { $0 == 0 }, file: file, line: line)
        var snapshot = N60RealtimeAudioBridgeGetSnapshot(bridge)
        XCTAssertEqual(snapshot.transitionFramesRemaining, 0, "fade-down \(sampleRate) Hz", file: file, line: line)
        XCTAssertEqual(snapshot.transitionGain, 0, "fade-down \(sampleRate) Hz", file: file, line: line)

        // A ramp longer than one callback advances by the silent frames.
        N60RealtimeAudioBridgeRampTransitionGain(bridge, 1, 64)
        _ = harness.render(frames: 32)
        snapshot = N60RealtimeAudioBridgeGetSnapshot(bridge)
        XCTAssertEqual(snapshot.transitionFramesRemaining, 32, "fade-up \(sampleRate) Hz", file: file, line: line)
        XCTAssertEqual(snapshot.transitionGain, 0.5, accuracy: 1.0e-6, "fade-up \(sampleRate) Hz", file: file, line: line)
        _ = harness.render(frames: 32)
        snapshot = N60RealtimeAudioBridgeGetSnapshot(bridge)
        XCTAssertEqual(snapshot.transitionFramesRemaining, 0, "fade-up \(sampleRate) Hz", file: file, line: line)
        XCTAssertEqual(snapshot.transitionGain, 1, "fade-up \(sampleRate) Hz", file: file, line: line)
    }

    // MARK: HRTF conversion

    func testHRIRResamplingPreservesFrequencyResponse() throws {
        let sourceRate = 48_000.0
        let taps = 256
        var left = [Float](repeating: 0, count: taps)
        var right = [Float](repeating: 0, count: taps)
        left[20] = 0.8
        for index in 20..<taps {
            right[index] = 0.5 * Float(exp(-Double(index - 20) / 6.0))
        }
        let asset = BinauralProfileAsset(
            displayName: "Fixture",
            sampleRate: sourceRate,
            tapCount: taps,
            declaredLatencyFrames: 20,
            measurements: [
                BinauralMeasurement(
                    azimuthDegrees: 30, elevationDegrees: 0, distanceMeters: 1.5,
                    leftIR: left, rightIR: right
                ),
            ]
        )
        for targetRate in [44_100.0, 96_000.0, 192_000.0] {
            let converted = try asset.resampled(to: targetRate)
            XCTAssertEqual(converted.sampleRate, targetRate)
            XCTAssertEqual(converted.tapCount, Int(ceil(Double(taps) * targetRate / sourceRate)))
            XCTAssertEqual(converted.declaredLatencyFrames, Int((20 * targetRate / sourceRate).rounded()))
            for frequency in [100.0, 1_000.0, 8_000.0, 16_000.0] {
                for (source, result) in [
                    (left, converted.measurements[0].leftIR),
                    (right, converted.measurements[0].rightIR),
                ] {
                    let before = magnitudeDB(source, frequency: frequency, sampleRate: sourceRate)
                    let after = magnitudeDB(result, frequency: frequency, sampleRate: targetRate)
                    XCTAssertEqual(after, before, accuracy: 0.1, "\(frequency) Hz at \(targetRate)")
                }
            }
        }
        XCTAssertEqual(try asset.resampled(to: sourceRate), asset)
    }

    private func magnitudeDB(_ ir: [Float], frequency: Double, sampleRate: Double) -> Double {
        var re = 0.0, im = 0.0
        for (n, value) in ir.enumerated() {
            let phase = -2 * Double.pi * frequency * Double(n) / sampleRate
            re += Double(value) * cos(phase)
            im += Double(value) * sin(phase)
        }
        return 20 * log10(max(hypot(re, im), 1.0e-12))
    }

    // MARK: Room project persistence

    func testRoomProjectStoresSamplesInSidecarsAndRoundTrips() throws {
        let (store, root) = makeProjectStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = makeProject(captureFrames: 48_000)

        let url = try store.save(project)
        XCTAssertEqual(url.lastPathComponent, RoomCorrectionProjectStore.projectFileName)
        let json = try Data(contentsOf: url)
        XCTAssertLessThan(json.count, 64 * 1_024, "sample arrays must not be inlined in the JSON")
        let samples = store.projectDirectory(for: project.id)
            .appendingPathComponent(RoomCorrectionProjectStore.sampleDirectoryName)
        let files = try FileManager.default.contentsOfDirectory(atPath: samples.path)
        XCTAssertEqual(files.count, 6, "4 measurement arrays + 2 design tap arrays")
        XCTAssertEqual(try store.load(project.id), project)
    }

    func testRoomProjectReusesUnchangedSidecarsAndRemovesSuperseded() throws {
        let (store, root) = makeProjectStore()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = makeProject(captureFrames: 4_800)
        try store.save(project)
        let samples = store.projectDirectory(for: project.id)
            .appendingPathComponent(RoomCorrectionProjectStore.sampleDirectoryName)
        let captureFile = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(atPath: samples.path)
                .first { $0.contains(".left.capture-") }
        )
        let captureURL = samples.appendingPathComponent(captureFile)
        let before = try FileManager.default.attributesOfItem(atPath: captureURL.path)[.modificationDate] as? Date

        project.name = "Renamed"
        try store.save(project)
        let after = try FileManager.default.attributesOfItem(atPath: captureURL.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after, "unchanged samples are not rewritten")

        project.designs = []
        project.selectedDesignID = nil
        try store.save(project)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: samples.path).count, 4)
        XCTAssertEqual(try store.load(project.id), project)
    }

    func testLegacyInlineProjectLoadsAndMigratesOnSave() throws {
        let (store, root) = makeProjectStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = makeProject(captureFrames: 480)
        let legacy = store.legacyProjectURL(for: project.id)
        try FileManager.default.createDirectory(
            at: legacy.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(project).write(to: legacy)

        XCTAssertEqual(try store.load(project.id), project)
        try store.save(project)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(try store.load(project.id), project)
    }

    func testMissingSidecarIsReportedAsCorruptProject() throws {
        let (store, root) = makeProjectStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = makeProject(captureFrames: 480)
        try store.save(project)
        let samples = store.projectDirectory(for: project.id)
            .appendingPathComponent(RoomCorrectionProjectStore.sampleDirectoryName)
        let first = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: samples.path).first)
        try FileManager.default.removeItem(at: samples.appendingPathComponent(first))

        XCTAssertThrowsError(try store.load(project.id)) {
            XCTAssertEqual($0 as? RoomCorrectionProjectError, .corruptProject(project.id))
        }
    }

    private func makeProjectStore() -> (RoomCorrectionProjectStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-RCStore-\(UUID().uuidString)", isDirectory: true)
        return (RoomCorrectionProjectStore(rootDirectory: root), root)
    }

    private func makeProject(captureFrames: Int) -> RoomCorrectionProject {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let response = RoomCorrectionFrequencyResponse(
            frequenciesHz: [20, 1_000, 20_000],
            magnitudeDB: [1, 0, -1],
            phaseRadians: nil
        )
        let quality = RoomCorrectionMeasurementQuality(
            clipped: false,
            playbackPeakDBFS: -18,
            capturePeakDBFS: -12,
            estimatedNoiseFloorDBFS: -70,
            estimatedSNRDB: 58,
            sweepComplete: true,
            directArrivalSeconds: 0.012,
            usableLowHz: 25,
            usableHighHz: 19_000,
            warnings: []
        )
        func channel(_ seed: Float) -> RoomCorrectionChannelMeasurement {
            RoomCorrectionChannelMeasurement(
                capturedAt: created,
                rawCapture: (0..<captureFrames).map { seed * sin(Float($0) * 0.01) },
                impulseResponse: (0..<(captureFrames / 4)).map { seed * exp(-Float($0) / 200) },
                transferFunction: response,
                quality: quality
            )
        }
        var project = RoomCorrectionProject(playbackSystemID: UUID(), name: "Sidecar Fixture")
        let position = RoomCorrectionMeasurementPosition(
            name: "Seat",
            sampleRate: 48_000,
            left: channel(0.5),
            right: channel(0.4)
        )
        project.measurements = [position]
        project.aggregate = RoomCorrectionAggregateResponse(
            generatedAt: created,
            includedPositionIDs: [position.id],
            leftResponse: response,
            rightResponse: response
        )
        let design = RoomCorrectionDesign(
            name: "Design",
            createdAt: created,
            sampleRate: 48_000,
            parameters: RoomCorrectionDesignParameters(
                correctionLowHz: 25,
                correctionHighHz: 19_000,
                smoothingOctaves: 1.0 / 6.0,
                maximumBoostDB: 6,
                maximumCutDB: 12,
                requestedTapCount: 1_024
            ),
            filter: RoomCorrectionFilter(
                name: "Design",
                sampleRate: 48_000,
                leftTaps: (0..<1_024).map { $0 == 0 ? 0.9 : 0.001 * Float($0 % 7) },
                rightTaps: (0..<1_024).map { $0 == 0 ? 0.8 : 0.001 * Float($0 % 5) },
                declaredLatencyFrames: 0
            ),
            predictedLeftResponse: response,
            predictedRightResponse: response,
            recommendedHeadroomDB: 3,
            algorithmVersion: "fixture"
        )
        project.designs = [design]
        project.selectedDesignID = design.id
        return project
    }

    // MARK: Working state

    @MainActor
    func testUnsavedContentEditsSurviveRelaunchAndClearOnPresetSelection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-Working-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("profiles.json")

        let engine = AudioIOEngine(deviceCatalog: FixedOutputCatalog())
        let profiles = ProductProfileController(engine: engine, storageURL: storage)
        profiles.restoreSelectedLayers()
        let savedPreamp = engine.gainConfiguration.inputPreampDB
        try engine.setInputPreampDB(savedPreamp - 4.5)
        XCTAssertTrue(profiles.selectedContentPresetIsDirty)
        profiles.recordWorkingContentStateIfNeeded()

        let relaunchedEngine = AudioIOEngine(deviceCatalog: FixedOutputCatalog())
        let relaunched = ProductProfileController(engine: relaunchedEngine, storageURL: storage)
        relaunched.restoreSelectedLayers()
        XCTAssertEqual(relaunchedEngine.gainConfiguration.inputPreampDB, savedPreamp - 4.5, accuracy: 1.0e-9)
        XCTAssertTrue(relaunched.selectedContentPresetIsDirty, "restored edits remain unsaved")

        let presetID = try XCTUnwrap(relaunched.selectedContentPresetID)
        relaunched.selectContentPreset(presetID)
        XCTAssertFalse(relaunched.selectedContentPresetIsDirty)

        let thirdEngine = AudioIOEngine(deviceCatalog: FixedOutputCatalog())
        let third = ProductProfileController(engine: thirdEngine, storageURL: storage)
        third.restoreSelectedLayers()
        XCTAssertEqual(thirdEngine.gainConfiguration.inputPreampDB, savedPreamp, accuracy: 1.0e-9)
    }

    @MainActor
    func testToolbarSaveButtonShowsOnlyForUnsavedContentEdits() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-Save-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = AudioIOEngine(deviceCatalog: FixedOutputCatalog())
        let profiles = ProductProfileController(
            engine: engine,
            storageURL: root.appendingPathComponent("profiles.json")
        )
        profiles.restoreSelectedLayers()
        func action() -> ProductionProfileToolbarPolicy.ContentSaveAction {
            ProductionProfileToolbarPolicy.contentSaveAction(
                isDirty: profiles.selectedContentPresetIsDirty,
                canOverwrite: profiles.canOverwriteSelectedContentPreset
            )
        }

        profiles.saveCurrentContentPreset(named: "Toolbar Save")
        XCTAssertEqual(action(), .hidden, "a freshly saved preset has nothing to save")

        let savedPreamp = engine.gainConfiguration.inputPreampDB
        try engine.setInputPreampDB(savedPreamp - 3)
        XCTAssertEqual(action(), .overwrite)

        profiles.overwriteSelectedContentPreset()
        XCTAssertEqual(action(), .hidden, "saving hides the button again")

        XCTAssertEqual(
            ProductionProfileToolbarPolicy.contentSaveAction(isDirty: true, canOverwrite: false),
            .saveAsNew,
            "a factory preset with edits offers Save As instead of overwriting"
        )
    }

    func testABComparisonToolbarControlStaysHiddenUntilEnabled() {
        XCTAssertFalse(
            ProductionProfileToolbarPolicy.showsABComparison(enabled: false, auditionInProgress: false)
        )
        XCTAssertTrue(
            ProductionProfileToolbarPolicy.showsABComparison(enabled: true, auditionInProgress: false)
        )
        XCTAssertTrue(
            ProductionProfileToolbarPolicy.showsABComparison(enabled: false, auditionInProgress: true),
            "an audition in progress keeps its controls so it can be exited"
        )

        let suite = "NotchSixty-AB-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: ProductionProfileToolbarPolicy.abComparisonEnabledKey))
        defaults.set(true, forKey: ProductionProfileToolbarPolicy.abComparisonEnabledKey)
        XCTAssertTrue(
            UserDefaults(suiteName: suite)!.bool(forKey: ProductionProfileToolbarPolicy.abComparisonEnabledKey),
            "the enable switch persists across launches"
        )
    }

    // MARK: Activation gating

    func testDisabledButEditedPlaybackControlsAreInactive() {
        var playback = PlaybackControlConfiguration()
        XCTAssertFalse(playback.hasActiveImageProcessing)

        playback.speakerCrossfeedAmount = 0.3
        playback.symmetryBalancePosition = 0.4
        playback.crosstalkCancellationAmount = 0.9
        XCTAssertNotEqual(playback, PlaybackControlConfiguration())
        XCTAssertFalse(playback.hasActiveImageProcessing)

        playback.speakerCrossfeedEnabled = true
        XCTAssertTrue(playback.hasActiveImageProcessing)
    }

    func testPlaybackActivityCoversBalanceDelayAndAudition() {
        var balance = PlaybackControlConfiguration()
        balance.balance = -0.2
        XCTAssertTrue(balance.hasActiveImageProcessing)

        var delay = PlaybackControlConfiguration()
        delay.interChannelDelayMs = 0.5
        XCTAssertTrue(delay.hasActiveImageProcessing)

        var audition = PlaybackControlConfiguration()
        audition.auditionMode = .reference
        XCTAssertTrue(audition.hasActiveImageProcessing)

        var bypass = PlaybackControlConfiguration()
        bypass.globalBypassed = true
        XCTAssertFalse(bypass.hasActiveImageProcessing, "Global bypass is gated separately")
        XCTAssertNotNil(LiveNChannelTransportError.globalBypassUnsupported.errorDescription)
    }

    func testDisabledButEditedDynamicsAreInactive() {
        var dynamics = DynamicsConfiguration()
        XCTAssertFalse(dynamics.hasActiveProcessing)

        dynamics.compressor.thresholdDB = -30
        dynamics.oversampling = .four
        XCTAssertNotEqual(dynamics, DynamicsConfiguration())
        XCTAssertFalse(dynamics.hasActiveProcessing)

        dynamics.limiter.enabled = true
        XCTAssertTrue(dynamics.hasActiveProcessing)

        var mono = DynamicsConfiguration()
        mono.stereoMode = .trueMono
        XCTAssertTrue(mono.hasActiveProcessing)
    }

    // MARK: LFE

    func testBassManagedLFEReceivesInBandGainAndLowPass() throws {
        let graph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: fiveOneRoutePlan(bassManagementEnabled: true),
            sampleRate: 48_000,
            gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: true)
        )

        XCTAssertEqual(graph.bassManagement.lfeGainLinear, Float(pow(10.0, 0.5)), accuracy: 1.0e-4)
        XCTAssertTrue(graph.bassManagement.lfeLowPassEnabled)
        XCTAssertEqual(laneGain(graph, channel: 3), 1.0, accuracy: 1.0e-6,
                       "LFE in-band gain must not be applied twice")
    }

    func testDirectlyMappedLFEReceivesInBandGainWithoutBassManagement() throws {
        let graph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: fiveOneRoutePlan(bassManagementEnabled: false),
            sampleRate: 48_000,
            gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false)
        )

        XCTAssertEqual(laneGain(graph, channel: 0), 1.0, accuracy: 1.0e-6)
        XCTAssertEqual(laneGain(graph, channel: 3), Float(pow(10.0, 0.5)), accuracy: 1.0e-4)
    }

    // MARK: Fixtures

    @MainActor
    private func makeEngine(
        store: InMemoryMasterVolumeStore,
        volume: SoftwareOnlyVolumeController = SoftwareOnlyVolumeController()
    ) -> AudioIOEngine {
        let engine = AudioIOEngine(
            deviceCatalog: FixedOutputCatalog(),
            masterVolumeController: volume,
            masterVolumeStore: store
        )
        _ = try? engine.refreshOutputDevices()
        return engine
    }

    private func fiveOneRoutePlan(bassManagementEnabled: Bool) -> LiveNChannelOutputRoutePlan {
        LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne,
            orderedDeviceUIDs: ["interface"],
            referenceDeviceUID: "interface",
            physicalChannelCount: 6,
            programPhysicalChannels: bassManagementEnabled
                ? [0, 1, 2, UInt32.max, 4, 5]
                : [0, 1, 2, 3, 4, 5],
            subwooferPhysicalChannels: bassManagementEnabled ? [3] : [],
            subwooferCount: bassManagementEnabled ? 1 : 0,
            bassManagementEnabled: bassManagementEnabled,
            speakerCalibrations: [:],
            subwooferCalibrations: bassManagementEnabled ? [nil] : []
        )
    }

    private func laneGain(_ graph: N60LiveNChannelRenderGraph, channel: Int) -> Float {
        var lanes = graph.laneGraph.lanes
        return withUnsafePointer(to: &lanes) { pointer in
            pointer.withMemoryRebound(
                to: N60ProgramLaneSnapshot.self,
                capacity: Int(N60_MAX_PROGRAM_CHANNELS)
            ) { $0[channel].gainLinear }
        }
    }
}

private final class InMemoryMasterVolumeStore: MasterVolumePersisting {
    var stored: [String: MasterVolumeConfiguration] = [:]

    func restoredSoftwareVolume(forOutputUID uid: String) -> MasterVolumeConfiguration? {
        stored[uid]
    }

    func storeSoftwareVolume(_ configuration: MasterVolumeConfiguration, forOutputUID uid: String) {
        stored[uid] = configuration
    }
}

private final class SoftwareOnlyVolumeController: MasterVolumeDeviceControlling {
    var onExternalChange: (() -> Void)?

    func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
        MasterVolumeDeviceSnapshot(capabilities: .softwareOnly, level: nil, muted: nil)
    }

    func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
    func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
    func monitor(deviceID: AudioDeviceID?) throws {}
    func stopMonitoring() {}
}

private struct FixedOutputCatalog: OutputDeviceCataloging {
    func outputDevices() throws -> [AudioOutputDevice] {
        [
            AudioOutputDevice(
                deviceID: 41,
                uid: "dac",
                name: "DAC",
                nominalSampleRate: 96_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]
            ),
            AudioOutputDevice(
                deviceID: 42,
                uid: "headphones",
                name: "Headphones",
                nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 192_000)]
            ),
        ]
    }
}

/// Drives the stereo bridge's capture/output IOProcs with interleaved stereo
/// buffers; returns the left channel of each rendered output buffer.
final class StereoIOProcHarness {
    private let bridge: OpaquePointer
    private var timestamp = AudioTimeStamp()

    init(bridge: OpaquePointer) {
        self.bridge = bridge
    }

    func capture(frames: Int, value: Float) {
        var samples = [Float](repeating: value, count: frames * 2)
        samples.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)
                )
            )
            var unusedOutput = AudioBufferList()
            _ = N60CaptureIOProc(
                0, &timestamp, &list, &timestamp, &unusedOutput, &timestamp,
                UnsafeMutableRawPointer(bridge)
            )
        }
    }

    func render(frames: Int) -> [Float] {
        var samples = [Float](repeating: -1, count: frames * 2)
        samples.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)
                )
            )
            var unusedInput = AudioBufferList()
            _ = N60OutputIOProc(
                0, &timestamp, &unusedInput, &timestamp, &list, &timestamp,
                UnsafeMutableRawPointer(bridge)
            )
        }
        return stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
    }
}
