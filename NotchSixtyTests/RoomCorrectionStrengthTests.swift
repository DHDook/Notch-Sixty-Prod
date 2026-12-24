import Foundation
import XCTest
@testable import NotchSixty

/// E30 S2 (`e30.everyday`): correction strength. The core scales the correction (C harness `test_correct`,
/// `test_room_design`, eight rates); these tests cover the wiring: the value on the playback system and its snapshot
/// field, designs made with it, the off-main re-synthesis that installs the result, parking at 0, and flag off.
@MainActor
final class RoomCorrectionStrengthTests: XCTestCase {
    private struct OutputCatalogFixture: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }

    private static let tapCount = 32_768
    private var roots: [URL] = []

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    private func makeController(rate: Double, everyday: Bool = true) throws -> RoomCorrectionProjectController {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-E30S2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()),
            storageURL: root.appendingPathComponent("profiles-v1.json"))
        let controller = RoomCorrectionProjectController(
            profiles: profiles,
            store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("Room Correction")))
        controller.everydayEnabled = everyday
        let top = min(20_000, rate * 0.45)
        let frequencies = (0..<256).map { 20 * pow(top / 20, Double($0) / 255) }
        let quality = RoomCorrectionMeasurementQuality(
            clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
            estimatedSNRDB: 60, sweepComplete: true, directArrivalSeconds: 0.01,
            usableLowHz: frequencies.first, usableHighHz: frequencies.last, warnings: [])
        func channel(_ magnitude: [Double]) -> RoomCorrectionChannelMeasurement {
            RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: 1), rawCapture: [0, 0.25], impulseResponse: [1, 0],
                transferFunction: RoomCorrectionFrequencyResponse(
                    frequenciesHz: frequencies, magnitudeDB: magnitude, phaseRadians: frequencies.map { _ in 0 }),
                quality: quality)
        }
        _ = try controller.retainMeasurement(
            RoomCorrectionMeasurementAnalysis(
                sampleRate: rate,
                left: channel(frequencies.map { 4 * sin(log2($0 / 20) * 1.7) - 1 }),
                right: channel(frequencies.map { 3 * cos(log2($0 / 20) * 1.3) })),
            sweep: RoomCorrectionSweepSettings(
                sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: top, durationSeconds: 5, levelDBFS: -18,
                leadInSeconds: 0.5, tailSeconds: 1, fadeSeconds: 0.02),
            microphone: RoomCorrectionMicrophone(
                stableID: "mic-1", displayName: "Measurement Mic", manufacturer: nil, inputChannelIndex: 0,
                calibration: nil))
        try controller.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        return controller
    }

    private func parameters(rate: Double) -> RoomCorrectionDesignParameters {
        RoomCorrectionDesignParameters(
            correctionLowHz: 30, correctionHighHz: min(20_000, rate * 0.45), smoothingOctaves: 1.0 / 6.0,
            maximumBoostDB: 4, maximumCutDB: 8, requestedTapCount: Self.tapCount)
    }

    // MARK: the snapshot field

    func testStrengthIsAFieldOfThePlaybackSystemStateAndOldStateDecodesAsOne() throws {
        var state = PlaybackSystemState()
        XCTAssertNil(state.correctionStrength)
        XCTAssertEqual(state.effectiveCorrectionStrength, 1)
        let plain = try JSONEncoder().encode(state)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("correctionStrength"), "unset leaves the stored profile as before")
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSystemState.self, from: plain), state)
        state.correctionStrength = 0.4
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSystemState.self, from: data).correctionStrength, 0.4)
    }

    func testTheProfileStoresClampsAndPersistsTheStrength() throws {
        let controller = try makeController(rate: 48_000)
        let profiles = controller.profiles
        XCTAssertEqual(controller.correctionStrength, 1)
        profiles.setSelectedSystemCorrectionStrength(0.5)
        XCTAssertEqual(controller.correctionStrength, 0.5)
        profiles.setSelectedSystemCorrectionStrength(7)
        XCTAssertNil(profiles.selectedSystemProfile?.state.correctionStrength, "1 is stored as unset")
        profiles.setSelectedSystemCorrectionStrength(-3)
        XCTAssertEqual(controller.correctionStrength, 0)
        profiles.setSelectedSystemCorrectionStrength(.nan)
        XCTAssertEqual(controller.correctionStrength, 0, "a non-finite value changes nothing")
        profiles.setSelectedSystemCorrectionStrength(0.25)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.correctionStrength, 0.25)
    }

    // MARK: designs carry the strength

    /// At the standard rates a preview with strength 1 equals today's, 0.5 is half the dB, 0 is exactly 0 dB.
    func testPreviewScalesInTheCoreAtTheStandardRates() throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let label = "\(rate) Hz"
            let controller = try makeController(rate: rate)
            let params = parameters(rate: rate)
            let base = try controller.previewDesign(parameters: params)
            controller.profiles.setSelectedSystemCorrectionStrength(1)
            let full = try controller.previewDesign(parameters: params)
            XCTAssertEqual(full, base, label)
            XCTAssertGreaterThan(base.maximumPositiveCorrectionDB, 0.5, label)
            controller.profiles.setSelectedSystemCorrectionStrength(0.5)
            let half = try controller.previewDesign(parameters: params)
            for (h, f) in zip(half.leftCorrectionResponse.magnitudeDB, full.leftCorrectionResponse.magnitudeDB) {
                XCTAssertEqual(h, 0.5 * f, accuracy: 1e-9, label)
            }
            controller.profiles.setSelectedSystemCorrectionStrength(0)
            let zero = try controller.previewDesign(parameters: params)
            XCTAssertTrue(zero.leftCorrectionResponse.magnitudeDB.allSatisfy { $0 == 0 }, label)
            XCTAssertTrue(zero.rightCorrectionResponse.magnitudeDB.allSatisfy { $0 == 0 }, label)
            XCTAssertEqual(zero.estimatedHeadroomDB, 0, label)
        }
    }

    func testFlagOffIgnoresTheStrength() async throws {
        let controller = try makeController(rate: 48_000, everyday: false)
        let params = parameters(rate: 48_000)
        let base = try controller.previewDesign(parameters: params)
        controller.profiles.setSelectedSystemCorrectionStrength(0.5)
        XCTAssertEqual(try controller.previewDesign(parameters: params), base)
        let design = try await controller.generateDesignOffMain(parameters: params)
        XCTAssertNil(design.parameters.strength)
        try await controller.setCorrectionStrength(0.2)
        XCTAssertEqual(controller.correctionStrength, 0.5, "off: the call does nothing")
    }

    // MARK: re-synthesis

    func testChangingTheStrengthResynthesisesTheInstalledDesignOffMainAndFullStrengthComesBackBitIdentical() async throws {
        for rate in [48_000.0, 384_000] {
            let label = "\(rate) Hz"
            let controller = try makeController(rate: rate)
            let original = try await controller.generateDesignOffMain(parameters: parameters(rate: rate))
            try await controller.deploySelectedDesignOffMain()
            XCTAssertEqual(controller.installedDesign?.id, original.id, label)
            let count = controller.designs.count

            let probe = MainThreadStallProbe()
            probe.start()
            try await controller.setCorrectionStrength(0.5)
            probe.stop()
            XCTAssertNil(probe.failure("strength 0.5 at \(label)"))
            let half = try XCTUnwrap(controller.installedDesign)
            XCTAssertNotEqual(half.id, original.id, label)
            XCTAssertEqual(half.parameters.strength, 0.5, label)
            XCTAssertNotEqual(half.filter.leftTaps, original.filter.leftTaps, label)
            XCTAssertEqual(controller.designs.count, count, "the control edits the installed design in place, \(label)")
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, true, label)
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.correctionStrength, 0.5, label)

            // 0 parks the stage; the filter stays stored.
            try await controller.setCorrectionStrength(0)
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, false, label)
            XCTAssertNotNil(controller.profiles.selectedSystemProfile?.state.roomCorrection.filter, label)

            // Back to 1: re-synthesised, switched on, and the filter is the original's bit for bit.
            try await controller.setCorrectionStrength(1)
            let full = try XCTUnwrap(controller.installedDesign)
            XCTAssertNil(full.parameters.strength, label)
            XCTAssertEqual(full.filter.leftTaps, original.filter.leftTaps, label)
            XCTAssertEqual(full.filter.rightTaps, original.filter.rightTaps, label)
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, true, label)
        }
    }

    func testAnUserSwitchedOffCorrectionStaysOffWhenTheStrengthChanges() async throws {
        let controller = try makeController(rate: 48_000)
        let original = try await controller.generateDesignOffMain(parameters: parameters(rate: 48_000))
        try await controller.deploySelectedDesignOffMain()
        try controller.profiles.setSelectedSystemRoomCorrectionEnabled(false)
        try await controller.setCorrectionStrength(0.6)
        XCTAssertEqual(controller.installedDesign?.id, original.id, "nothing was re-synthesised")
        XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, false)
        XCTAssertEqual(controller.correctionStrength, 0.6, "the next design uses it")
        let next = try await controller.generateDesignOffMain(parameters: parameters(rate: 48_000))
        XCTAssertEqual(next.parameters.strength, 0.6)
    }

    func testALaterChangeReplacesOneStillRunning() async throws {
        let controller = try makeController(rate: 48_000)
        _ = try await controller.generateDesignOffMain(parameters: parameters(rate: 48_000))
        try await controller.deploySelectedDesignOffMain()
        // Start the first call and let it reach its off-main design before the second begins (two `async let`s may
        // start in either order, which would make 0.3 the later call).
        let first = Task { @MainActor in try await controller.setCorrectionStrength(0.3) }
        for _ in 0..<100_000 where controller.correctionStrength != 0.3 { await Task.yield() }
        XCTAssertEqual(controller.correctionStrength, 0.3)
        try await controller.setCorrectionStrength(0.7)
        try await first.value
        XCTAssertEqual(controller.correctionStrength, 0.7)
        XCTAssertEqual(controller.installedDesign?.parameters.strength, 0.7)
        XCTAssertEqual(controller.designs.count, 1, "no stray designs are left behind")
    }

    // MARK: Off, raises from 0 and restores (E30 G41 to G44), with seat presets on and off

    /// Holds the verification of a design at `strength`, as a long filter does in the app.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock(), release = DispatchSemaphore(value: 0)
        private var armed = false, entered = 0
        nonisolated(unsafe) var failure: (any Error)?
        var held: Int { lock.withLock { entered } }
        func arm() { lock.withLock { armed = true } }
        func open() { release.signal() }
        func pass() throws {
            let waits = lock.withLock { () -> Bool in
                defer { armed = false }
                if armed { entered += 1 }
                return armed
            }
            if waits { _ = release.wait(timeout: .now() + 20) }
            if waits, let failure { throw failure }
        }
    }

    /// A controller whose first design plays; a verification waits at the gate when it is armed.
    private func playing(presets: Bool, rate: Double = 48_000) async throws -> (RoomCorrectionProjectController, Gate, RoomCorrectionDesign) {
        let controller = try makeController(rate: rate), gate = Gate(), profiles = controller.profiles
        controller.seatPresetsEnabled = presets
        controller.connectSeatPresetLookups()
        // As in production: the stored design carries the context, so a check is never answered by an earlier report.
        controller.measurementContextProvider = { MeasurementContext(stamp: profiles.currentCalibrationStamp()) }
        // An accepting report: the real verifier has its own tests and takes seconds per design in a Debug build.
        controller.verifyDesign = { design, _ in
            try gate.pass()
            return RoomCorrectionDesignVerificationReport(
                designID: design.id, confidence: 1, rmsErrorBeforeDB: 3, rmsErrorAfterDB: 1, improvementDB: 2,
                maximumAbsoluteErrorAfterDB: 2, worstPositionRegressionDB: 0, stereoMismatchBeforeDB: 0,
                stereoMismatchAfterDB: 0, maximumUnscaledFilterGainDB: 0, maximumDeploymentFilterGainDB: 0,
                maximumOutOfBandDeviationDB: 0, storedPredictionDisagreementDB: nil, positionReports: [],
                blockingReasons: [], warnings: [])
        }
        let design = try await controller.generateDesignOffMain(parameters: parameters(rate: rate))
        try await controller.deploySelectedDesignOffMain()
        XCTAssertTrue(on(controller))
        return (controller, gate, design)
    }

    private func on(_ controller: RoomCorrectionProjectController) -> Bool {
        let engine = controller.profiles.engine.roomCorrectionConfiguration.enabled
        XCTAssertEqual(engine, controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, "engine and profile agree")
        return engine
    }

    private func until(_ what: String, line: UInt = #line, _ done: () -> Bool) async throws {
        for _ in 0..<4_000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done(), what, line: line)
    }

    private func snapshots(_ controller: RoomCorrectionProjectController, everyday: Bool = true) -> ConfigurationSnapshotService {
        let service = ConfigurationSnapshotService(
            engine: controller.profiles.engine, profiles: controller.profiles,
            store: ConfigurationSnapshotStore(url: roots.last!.appendingPathComponent("snapshots.json")))
        service.everydayEnabled = everyday
        controller.connectSnapshots(service.store)  // as ProductController does
        return service
    }

    func testTwoQuickRaisesFromZeroSwitchTheCorrectionOn() async throws {
        for presets in [true, false] {
            let (controller, gate, _) = try await playing(presets: presets)
            try await controller.setCorrectionStrength(0)
            XCTAssertFalse(on(controller))
            gate.arm()
            let first = Task { @MainActor in try await controller.setCorrectionStrength(0.4) }
            try await until("the first is checked") { gate.held == 1 }
            let second = Task { @MainActor in try await controller.setCorrectionStrength(0.8) }
            try await until("the second asked") { controller.correctionStrength == 0.8 }
            gate.open()
            try await first.value
            try await second.value
            XCTAssertTrue(on(controller), "presets \(presets)")
            XCTAssertEqual(controller.installedDesign?.parameters.strength, 0.8)
            XCTAssertEqual(controller.correctionStrength, 0.8)
            XCTAssertEqual(controller.designs.count, 1)
            XCTAssertTrue(controller.profiles.strengthUnsettled.isEmpty)
        }
    }

    /// E30 G50: the guided setup's choice is the later one. A page change that still designs installs nothing afterwards and
    /// puts no strength back, whether its design works or fails.
    func testTheGuidedSetupsStrengthReplacesAPageChangeThatStillDesigns() async throws {
        for fails in [false, true] {
            let (controller, gate, design) = try await playing(presets: false)
            let before = controller.profiles.engine.roomCorrectionConfiguration
            gate.failure = fails ? RoomCorrectionProjectControllerError.designInputsChanged : nil
            gate.arm()
            let page = Task { @MainActor in try await controller.setCorrectionStrength(0.4) }
            try await until("the page's change is checked") { gate.held == 1 }
            controller.replaceStrengthChange()  // as `SystemSetupFlowModel.setCorrectionStrength` does
            controller.profiles.setSelectedSystemCorrectionStrength(0.7)
            gate.open()
            _ = try? await page.value
            XCTAssertEqual(controller.correctionStrength, 0.7, "fails \(fails)")
            XCTAssertEqual(controller.profiles.engine.roomCorrectionConfiguration, before, "fails \(fails)")
            XCTAssertEqual(controller.installedDesign?.id, design.id)
            XCTAssertTrue(controller.profiles.strengthUnsettled.isEmpty)
        }
    }

    /// Two quick raises that both fail go back to 0, not to the strength between them.
    func testAFailedRaiseGoesBackToWhatPlaysAndTheNextOneWorks() async throws {
        struct Broken: LocalizedError { var errorDescription: String? { "No room on the disk." } }
        for (presets, starts) in [(true, [0.0]), (false, [0.0, 0.6])] {
            for start in starts {
                let label = "presets \(presets), from \(start)"
                let (controller, gate, _) = try await playing(presets: presets)
                try await controller.setCorrectionStrength(start)
                let playing = controller.profiles.engine.roomCorrectionConfiguration
                gate.failure = Broken()
                gate.arm()
                let first = Task { @MainActor in try await controller.setCorrectionStrength(0.4) }
                try await until("checked, \(label)") { gate.held == 1 }
                let second = Task { @MainActor in try await controller.setCorrectionStrength(0.8) }
                try await until("the second asked, \(label)") { controller.correctionStrength == 0.8 }
                gate.arm()
                gate.open()
                try? await first.value
                XCTAssertEqual(controller.correctionStrength, 0.8, "the newer change still runs, \(label)")
                gate.open()
                do { try await second.value; XCTFail("expected an error, \(label)") } catch {
                    XCTAssertEqual(error.localizedDescription, "No room on the disk.", label)
                }
                XCTAssertEqual(controller.correctionStrength, start, label)
                XCTAssertEqual(controller.profiles.engine.roomCorrectionConfiguration, playing, label)
                gate.failure = nil
                try await controller.setCorrectionStrength(0.7)
                XCTAssertTrue(on(controller), label)
                XCTAssertEqual(controller.installedDesign?.parameters.strength, 0.7, label)
                XCTAssertEqual(controller.designs.count, 1, label)
            }
        }
    }

    func testAnOffWinsOverAPageDeployStillBeingChecked() async throws {
        let offs: [(String, @MainActor (RoomCorrectionProjectController) async throws -> Void)] = [
            ("the switch", { try $0.profiles.setSelectedSystemRoomCorrectionEnabled(false) }),
            ("strength 0", { try await $0.setCorrectionStrength(0) }),
        ]
        for presets in [true, false] {
            for (name, off) in offs {
                let label = "\(name), presets \(presets)"
                let (controller, gate, first) = try await playing(presets: presets)
                var other = parameters(rate: 48_000)
                other.maximumBoostDB = 2
                let next = try await controller.generateDesignOffMain(parameters: other)
                gate.arm()
                let deploy = Task { @MainActor in try await controller.deploySelectedDesignOffMain() }
                try await until("checked, \(label)") { gate.held == 1 }
                try await off(controller)
                gate.open()
                do { try await deploy.value; XCTFail("expected an error, \(label)") } catch {
                    XCTAssertEqual(error as? RoomCorrectionProjectControllerError, .correctionChangedMeanwhile, label)
                }
                XCTAssertFalse(on(controller), label)
                XCTAssertEqual(controller.installedDesign?.id, first.id, label)
                // The user's next Deploy goes through.
                XCTAssertEqual(controller.selectedDesign?.id, next.id)
                try await controller.deploySelectedDesignOffMain()
                XCTAssertTrue(on(controller), label)
            }
        }
    }

    /// A restore during a raise brings its own correction and strength; the raise installs nothing over it.
    func testARestoreDuringARaiseWinsWhetherItSwitchesTheCorrectionOffOrOn() async throws {
        for presets in [true, false] {
            for restoresOn in [false, true] {
                let label = "presets \(presets), restores on \(restoresOn)"
                let (controller, gate, _) = try await playing(presets: presets)
                let service = snapshots(controller)
                if !restoresOn { try controller.profiles.setSelectedSystemRoomCorrectionEnabled(false) }
                let saved = service.save(named: "Before")
                try await controller.setCorrectionStrength(0)
                let designs = controller.designs.map(\.id)
                if !restoresOn { try controller.profiles.setSelectedSystemRoomCorrectionEnabled(true) }
                try await controller.setCorrectionStrength(0)
                gate.arm()
                let raise = Task { @MainActor in try await controller.setCorrectionStrength(0.5) }
                if restoresOn { try await until("checked, \(label)") { gate.held == 1 } } else {
                    try await until("asked, \(label)") { controller.correctionStrength == 0.5 }
                }
                _ = try service.restore(saved.id)
                gate.open()
                try? await raise.value
                XCTAssertEqual(on(controller), restoresOn, label)
                XCTAssertEqual(controller.correctionStrength, 1, label)
                XCTAssertEqual(controller.designs.map(\.id), designs, "no design is left behind, \(label)")
                XCTAssertTrue(controller.profiles.strengthUnsettled.isEmpty, label)
            }
        }
    }

    /// While a new strength designs, the correction that plays still has the earlier one: that pair is what a snapshot holds
    /// and what a setup change with another correction leaves (a restore that cannot start: `SetupCommitTests`).
    func testWhileAStrengthDesignsTheOneThatPlaysIsKeptWithItsCorrection() async throws {
        for end in ["snapshot", "finished", "setup change"] {
            let (controller, gate, _) = try await playing(presets: false)
            let profiles = controller.profiles, service = snapshots(controller)
            let playing = profiles.engine.roomCorrectionConfiguration
            gate.arm()
            let change = Task { @MainActor in try await controller.setCorrectionStrength(0.5) }
            try await until("checked, \(end)") { gate.held == 1 }
            XCTAssertEqual(controller.correctionStrength, 0.5)
            switch end {
            case "snapshot":
                let saved = service.save(named: "Meanwhile")
                XCTAssertNil(saved.system.correctionStrength, "full, as it plays")
                _ = try service.restore(saved.id)
                gate.open()
                try await change.value
            case "finished":
                let saved = service.save(named: "Meanwhile")
                gate.open()
                try await change.value
                XCTAssertEqual(service.capture(name: "After").system.correctionStrength, 0.5)
                // G41: the design of full strength is kept for the snapshot, so it comes back with its strength.
                _ = try service.restore(saved.id)
            default:
                var to = SpeakerSetupState(), other = playing
                other.enabled = false
                to.roomCorrection = .captured(other)
                let result = await profiles.commit(to)
                XCTAssertEqual(result.outcome, .committed)
                XCTAssertFalse(on(controller))
                gate.open()
                try await change.value
                XCTAssertFalse(on(controller), "the strength change installs nothing over it")
                XCTAssertEqual(controller.correctionStrength, 1)
                continue
            }
            XCTAssertEqual(controller.correctionStrength, 1, end)
            XCTAssertEqual(profiles.engine.roomCorrectionConfiguration, playing, end)
            XCTAssertTrue(profiles.strengthUnsettled.isEmpty, end)
        }
    }

    /// Everyday on: parked at 0, or moved while the correction was off, the snapshot's strength comes back with its
    /// correction, at every rate. Off: the strength is left alone, as before.
    func testARestoreBringsTheStrengthBackAtEveryRate() async throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            for everyday in rate == 48_000 ? [true, false] : [true] {
                let label = "\(rate) Hz, everyday \(everyday)"
                let (controller, _, design) = try await playing(presets: false, rate: rate)
                let playing = controller.profiles.engine.roomCorrectionConfiguration
                let service = snapshots(controller, everyday: everyday), saved = service.save(named: "Full")
                XCTAssertEqual(saved.holdsSystemSettings, true)
                try await controller.setCorrectionStrength(0)
                let before = try service.restore(saved.id)
                XCTAssertEqual(controller.profiles.engine.roomCorrectionConfiguration, playing, label)
                XCTAssertEqual(controller.correctionStrength, everyday ? 1 : 0, label)
                XCTAssertEqual(controller.installedDesign?.id, design.id, label)
                guard everyday else { continue }
                XCTAssertTrue(on(controller), label)
                _ = try service.restore(before.id)
                XCTAssertFalse(on(controller), label)
                XCTAssertEqual(controller.correctionStrength, 0, label)
            }
        }
    }

    /// A snapshot from before the strength and arrangement were captured says nothing about them.
    func testAnOlderSnapshotLeavesTheStrengthAlone() async throws {
        let (controller, _, _) = try await playing(presets: true)
        let service = snapshots(controller)
        var old = service.capture(name: "Old")
        old.holdsSystemSettings = nil
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("holdsSystemSettings"))
        service.store.add(try JSONDecoder().decode(ConfigurationSnapshot.self, from: data))
        try await controller.setCorrectionStrength(0)
        _ = try service.restore(old.id)
        XCTAssertEqual(controller.correctionStrength, 0)
    }

    // MARK: a snapshot keeps the design of an earlier strength (G41)

    /// At every rate, with seat presets on and off: two strengths above 0, back and forth, the sound the snapshot had.
    func testASnapshotFromBeforeAMoveBetweenTwoStrengthsRestoresAtEveryRate() async throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            for presets in rate == 48_000 ? [true, false] : [false] {
                let label = "\(rate) Hz, presets \(presets)"
                let (controller, _, full) = try await playing(presets: presets, rate: rate)
                let service = snapshots(controller), playing = controller.profiles.engine.roomCorrectionConfiguration
                let saved = service.save(named: "Full")
                try await controller.setCorrectionStrength(0.5)
                let half = controller.profiles.engine.roomCorrectionConfiguration
                XCTAssertNotEqual(half, playing, label)
                XCTAssertEqual(controller.project?.snapshotDesigns?.map(\.designID), [full.id], label)
                XCTAssertEqual(controller.listedDesigns.count, 1, "the kept design is not in the page's list, \(label)")
                let before = try service.restore(saved.id)
                XCTAssertEqual(controller.profiles.engine.roomCorrectionConfiguration, playing, label)
                XCTAssertEqual(controller.correctionStrength, 1, label)
                XCTAssertEqual(controller.installedDesign?.id, full.id, label)
                XCTAssertTrue(controller.listedDesigns.contains { $0.id == full.id }, "what plays is listed, \(label)")
                _ = try service.restore(before.id)
                XCTAssertEqual(controller.profiles.engine.roomCorrectionConfiguration, half, label)
                XCTAssertEqual(controller.correctionStrength, 0.5, label)
            }
        }
    }

    func testAKeptDesignGoesWithTheLastSnapshotThatNamesItAndSurvivesARelaunch() async throws {
        let (controller, _, full) = try await playing(presets: false)
        let service = snapshots(controller)
        let first = service.save(named: "One"), second = service.save(named: "Two")
        for strength in [0.9, 0.7, 0.5, 0.3] { try await controller.setCorrectionStrength(strength) }
        XCTAssertEqual(controller.designs.count, 2, "one per named correction, however often the slider moves")

        // Read from disk again, as at launch.
        try controller.reloadForSelectedPlaybackSystem()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.project?.snapshotDesigns?.map(\.designID), [full.id])

        service.store.remove(first.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.designs.count, 2, "the second still names it")
        service.store.remove(second.id)
        try await until("removed with the last one") { controller.designs.count == 1 }
        XCTAssertNil(controller.project?.snapshotDesigns)
        XCTAssertEqual(controller.installedDesign?.parameters.strength, 0.3)
        XCTAssertTrue(on(controller))
    }

    /// Moving away and back makes the named correction again with the same content: it is kept once.
    func testMovingBackAndForthKeepsANamedDesignOnce() async throws {
        for presets in [true, false] {
            let (controller, _, _) = try await playing(presets: presets)
            let service = snapshots(controller), saved = service.save(named: "Full")
            for strength in [0.5, 1, 0.5, 1, 0.5] { try await controller.setCorrectionStrength(strength) }
            XCTAssertEqual(controller.project?.snapshotDesigns?.count, 1, "presets \(presets)")
            XCTAssertEqual(controller.designs.count, 2, "presets \(presets)")
            _ = try service.restore(saved.id)
            XCTAssertEqual(controller.correctionStrength, 1)
            XCTAssertTrue(on(controller))
        }
    }

    /// The snapshot that named a kept design goes while that design plays: it stays, as an ordinary design.
    func testAKeptDesignThatPlaysIsNeverRemoved() async throws {
        let (controller, _, full) = try await playing(presets: false)
        let service = snapshots(controller), saved = service.save(named: "Full")
        try await controller.setCorrectionStrength(0.5)
        _ = try service.restore(saved.id)
        for snapshot in service.store.snapshots { service.store.remove(snapshot.id) }
        try await until("no longer kept") { controller.project?.snapshotDesigns == nil }
        XCTAssertEqual(controller.installedDesign?.id, full.id)
        XCTAssertTrue(controller.listedDesigns.contains { $0.id == full.id })
        XCTAssertTrue(on(controller))
    }

    // MARK: the slider and what plays (G46, G49, G4)

    func testSwitchingOnDesignsTheStrengthThatWasMovedWhileOff() async throws {
        for presets in [true, false] {
            let (controller, _, _) = try await playing(presets: presets)
            try controller.profiles.setSelectedSystemRoomCorrectionEnabled(false)
            try await controller.setCorrectionStrength(0.4)
            XCTAssertFalse(on(controller), "moving the slider does not switch it on")
            try controller.profiles.setSelectedSystemRoomCorrectionEnabled(true)
            try await controller.correctionSwitchedOn()
            XCTAssertTrue(on(controller))
            XCTAssertEqual(controller.correctionStrength, 0.4)
            XCTAssertEqual(controller.installedDesign?.parameters.strength, 0.4)

            // At 0 the switch means "on": the slider goes to what plays, nothing is designed.
            try await controller.setCorrectionStrength(0)
            let design = controller.installedDesign?.id
            try controller.profiles.setSelectedSystemRoomCorrectionEnabled(true)
            try await controller.correctionSwitchedOn()
            XCTAssertEqual(controller.correctionStrength, 0.4)
            XCTAssertEqual(controller.installedDesign?.id, design)
        }
    }

    func testDeployingADesignOfAnotherStrengthMovesTheSlider() async throws {
        let (controller, _, full) = try await playing(presets: false)
        let service = snapshots(controller)
        service.save(named: "Full")
        try await controller.setCorrectionStrength(0.5)
        try controller.selectDesign(id: full.id)
        try await controller.deploySelectedDesignOffMain()
        XCTAssertEqual(controller.correctionStrength, 1)
        XCTAssertEqual(controller.installedDesign?.id, full.id)
        XCTAssertTrue(controller.profiles.strengthUnsettled.isEmpty)
    }

    /// The app ended while a strength designed: the new value is stored, the earlier design plays.
    func testAStoredStrengthNoDesignHasIsSettledAtLaunchWithoutChangingTheSound() async throws {
        let (controller, _, _) = try await playing(presets: false)
        let playing = controller.profiles.engine.roomCorrectionConfiguration
        controller.profiles.setSelectedSystemCorrectionStrength(0.3)
        controller.settleStoredStrengths()
        XCTAssertEqual(controller.correctionStrength, 1)
        XCTAssertEqual(controller.profiles.engine.roomCorrectionConfiguration, playing)

        // Off: the stored strength is the user's and is designed at the next On.
        try controller.profiles.setSelectedSystemRoomCorrectionEnabled(false)
        controller.profiles.setSelectedSystemCorrectionStrength(0.3)
        controller.settleStoredStrengths()
        XCTAssertEqual(controller.correctionStrength, 0.3)
    }

    /// A restore on one Playback System leaves the strength that still designs on another alone.
    func testRestoresAreCountedPerPlaybackSystem() throws {
        let controller = try makeController(rate: 48_000), profiles = controller.profiles
        let id = try XCTUnwrap(profiles.selectedSystemProfileID)
        profiles.setSelectedSystemCorrectionStrength(0.5)
        profiles.strengthUnsettled[id] = .init(changeID: UUID(), settled: 0.8, restores: 0)
        profiles.correctionRestores[UUID()] = 3
        XCTAssertEqual(profiles.settledCorrectionStrength, 0.8)
        profiles.correctionRestores[id] = 1
        XCTAssertEqual(profiles.settledCorrectionStrength, 0.5)
    }

    func testAnUndoOfTheStrengthDesignsAgain() async throws {
        let (controller, _, _) = try await playing(presets: false)
        try await controller.setCorrectionStrength(0.5)
        // The two halves the page's undo uses: the value at once, then the design.
        let change = try XCTUnwrap(controller.storeCorrectionStrength(1))
        XCTAssertEqual(controller.correctionStrength, 1)
        try await controller.finish(change)
        XCTAssertEqual(controller.installedDesign?.parameters.strength ?? 1, 1)
        XCTAssertTrue(on(controller))
        XCTAssertNil(controller.storeCorrectionStrength(1), "the stored one is no change")
    }

    // MARK: the control

    /// G3: the row on the Room Correction card, at both page sizes; and its slider through the 300 ms wait to the filter.
    func testTheSliderOnThePageReachesTheInstalledFilter() async throws {
        let (controller, _, _) = try await playing(presets: false)
        let before = controller.profiles.engine.roomCorrectionConfiguration
        let page = HostedPage(
            RoomCorrectionStrengthControl(projects: controller, profiles: controller.profiles), size: CGSize(width: 900, height: 120))
        let slider = try XCTUnwrap(page.drawnControls.map(page.frame).max { $0.width < $1.width })
        func point(_ x: CGFloat) -> CGPoint { page.hosting.convert(CGPoint(x: slider.minX + slider.width * x, y: slider.midY), to: nil) }
        page.drag(from: point(0.97), to: point(0.5))
        try await until("stored") { abs(controller.correctionStrength - 0.5) <= 0.051 }
        try await until("designed and installed") {
            controller.installedDesign?.parameters.strength == controller.correctionStrength
        }
        XCTAssertNotEqual(controller.profiles.engine.roomCorrectionConfiguration, before)
        XCTAssertTrue(on(controller))
    }

    func testTheStrengthRowsStayInsideThePage() async throws {
        let (controller, _, _) = try await playing(presets: false)
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000), CGSize(width: 420, height: 800)] {
            for page in [
                HostedPage(RoomCorrectionStrengthControl(projects: controller, profiles: controller.profiles), size: size),
                HostedPage(SystemSetupCorrectionStrengthControl(model: rig.model), size: size),
            ] {
                let frames = page.drawnControls.map(page.frame) + page.controls.map { page.frame($0.view) }
                XCTAssertGreaterThanOrEqual(frames.count, 2, "the slider and Full")
                for frame in frames {
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5)
                }
            }
        }
    }

    func testTheSliderGoesBackWithTheReasonAndFollowsARestore() async throws {
        struct Broken: LocalizedError { var errorDescription: String? { "No room on the disk." } }
        final class Stored { var value = 0.0, asked: [Double] = [] }
        let stored = Stored(), model = RoomCorrectionStrengthModel(delay: .milliseconds(1))
        model.follow(0)
        model.change(to: 0.5, stored: { stored.value }) { stored.asked.append($0); throw Broken() }
        XCTAssertEqual(model.strength, 0.5, "it follows the hand")
        model.follow(0.2)
        XCTAssertEqual(model.strength, 0.5, "and nothing else until it is handed over")
        await model.pending?.value
        XCTAssertEqual(model.strength, 0)
        XCTAssertEqual(model.errorText, "No room on the disk.")
        model.change(to: 0.7, stored: { stored.value }) { stored.asked.append($0); stored.value = $0 }
        XCTAssertNil(model.errorText)
        await model.pending?.value
        XCTAssertEqual(model.strength, 0.7)
        model.follow(0.3)
        XCTAssertEqual(model.strength, 0.3, "a restore moves the slider")
        XCTAssertEqual(stored.asked, [0.5, 0.7])
    }

    func testAChangeJustBeforeThePageClosesIsStillApplied() async throws {
        final class Asked { var all: [Double] = [] }
        let asked = Asked()
        var model: RoomCorrectionStrengthModel? = RoomCorrectionStrengthModel(delay: .milliseconds(20))
        model?.change(to: 0, stored: { 0 }) { asked.all.append($0) }
        let pending = model?.pending
        model = nil
        await pending?.value
        XCTAssertEqual(asked.all, [0])
    }

    /// A change that fails after a newer one, or after another Playback System was selected, says nothing on the control.
    func testAnOlderChangeThatFailsLateIsNotReported() async throws {
        struct Broken: Error {}
        for resets in [false, true] {
            let model = RoomCorrectionStrengthModel(delay: .milliseconds(1))
            var release: CheckedContinuation<Void, Never>?
            model.change(to: 0.5, stored: { 0.2 }) { _ in await withCheckedContinuation { release = $0 }; throw Broken() }
            let older = model.pending
            try await until("handed over") { release != nil }
            if resets { model.reset(to: 0.8) } else {
                model.change(to: 0.8, stored: { 0.8 }) { _ in }
                await model.pending?.value
            }
            release?.resume()
            await older?.value
            XCTAssertNil(model.errorText)
            XCTAssertEqual(model.strength, 0.8)
        }
    }

    func testAQuickDragHandsOverOnlyItsLastValue() async throws {
        final class Asked { var all: [Double] = [] }
        let asked = Asked(), model = RoomCorrectionStrengthModel(delay: .milliseconds(80))
        for value in [0.9, 0.6, 0.4] { model.change(to: value, stored: { 0.4 }) { asked.all.append($0) } }
        await model.pending?.value
        XCTAssertEqual(asked.all, [0.4])
        model.change(to: 0.2, stored: { 0.4 }) { asked.all.append($0) }
        model.reset(to: 1)  // another Playback System
        await model.pending?.value
        XCTAssertEqual(asked.all, [0.4], "the change of the system that was left is not made on this one")
        XCTAssertEqual(model.strength, 1)
    }

    // MARK: text

    func testTheControlTextIsHonestAboutWhatIsScaled() {
        XCTAssertEqual(RoomCorrectionStrengthText.percent(0.55), "55 %")
        XCTAssertTrue(RoomCorrectionStrengthText.detail(1).contains("never scaled"))
        XCTAssertTrue(RoomCorrectionStrengthText.detail(0.5).contains("50 %"))
        XCTAssertTrue(RoomCorrectionStrengthText.detail(0).contains("switched off"))
    }
    // MARK: E30 S3 measurement context

    /// A new design records the live context while `e30.everyday` is on, the deployed summary copies it, and a
    /// rate-adapted or strength-resynthesised design is stamped again; flag off stamps nothing.
    func testNewDesignsRecordTheMeasurementContextAndTheSummaryCopiesIt() async throws {
        let live = MeasurementContext(outputUID: "dac-1", routing: 11, arrangement: 22)
        let on = try makeController(rate: 48_000)
        on.measurementContextProvider = { live }
        let design = try await on.generateDesignOffMain(parameters: parameters(rate: 48_000))
        XCTAssertEqual(design.measurementContext, live)
        XCTAssertEqual(on.project?.designs.first { $0.id == design.id }?.measurementContext, live)
        XCTAssertEqual(try on.deploymentSummary(for: design).measurementContext, live)

        let off = try makeController(rate: 48_000, everyday: false)
        off.measurementContextProvider = { live }
        let plain = try await off.generateDesignOffMain(parameters: parameters(rate: 48_000))
        XCTAssertNil(plain.measurementContext)
        XCTAssertNil(try off.deploymentSummary(for: plain).measurementContext)
    }
}
