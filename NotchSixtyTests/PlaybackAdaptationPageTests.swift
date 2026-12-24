import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E30 S1 (`e30.everyday`): Playback Adaptation on its own page with the guided quiet baseline.
///
/// - The AMBIENT stage response for each mode, Strength 0 / 0.5 / 1 and Maximum lift, from the planner through the
///   production snapshot mapping and the translator to the rendered unified graph, at the eight standard rates.
/// - The guided baseline: refused while playing or not steady, stored with its microphone and spectrum, survives a
///   relaunch, and a different microphone asks for a new one.
/// - The Playback-group row after Dynamics, the Active Acoustics link, screen fit and undo.
@MainActor
final class PlaybackAdaptationPageTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    // MARK: Fixtures

    private struct InputCatalog: InputDeviceCataloging {
        let devices: [AudioInputDevice]
        func inputDevices() throws -> [AudioInputDevice] { devices }
    }

    private struct Permission: MicrophonePermissionRequesting, Sendable {
        func currentStatus() -> MicrophonePermissionStatus { .authorized }
        func requestAccess() async -> MicrophonePermissionStatus { .authorized }
    }

    private final class SilentMonitor: AmbientMonitorTransporting {
        let sampleRate = 48_000.0
        func start() throws {}
        func stop() {}
        func readAvailableFrames(maximumFrames: Int) throws -> [Float] { [] }
        func discardBufferedFrames() {}
    }

    /// A quiet room: low steady noise, a poll's worth at each read.
    private final class QuietRoomMonitor: AmbientMonitorTransporting {
        let sampleRate = 48_000.0
        private var seed: UInt32 = 1
        func start() throws {}
        func stop() {}
        func readAvailableFrames(maximumFrames: Int) throws -> [Float] {
            (0..<min(maximumFrames, 12_000)).map { _ in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return (Float(seed >> 8) / Float(1 << 23) - 1) * 0.001
            }
        }
        func discardBufferedFrames() {}
    }

    private struct Rig {
        var engine: AudioIOEngine
        var profiles: ProductProfileController
        var calibration: RoomCorrectionCalibrationController
        var projects: RoomCorrectionProjectController
        var ambient: AmbientCompensationController
        var quietZone: ActiveQuietZoneController
    }

    private func microphone(_ uid: String) -> AudioInputDevice {
        AudioInputDevice(
            deviceID: uid == "mic" ? 22 : 23, uid: uid, name: uid == "mic" ? "Mic" : "Other Mic", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)])
    }

    /// A production controller stack on temporary storage. Reusing `root` is a relaunch.
    private func makeRig(root: URL? = nil, guided: Bool = true, engine given: AudioIOEngine? = nil, quietRoom: Bool = false) -> Rig {
        let root = root ?? {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            return url
        }()
        let engine = given ?? AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        let calibration = RoomCorrectionCalibrationController(
            engine: engine, inputCatalog: InputCatalog(devices: [microphone("mic"), microphone("mic2")]),
            permissionClient: Permission())
        calibration.prepareForUse()
        calibration.selectInput(uid: "mic")
        let projects = RoomCorrectionProjectController(
            profiles: profiles,
            store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("rc", isDirectory: true)))
        let ambient = AmbientCompensationController(
            engine: engine, profiles: profiles, microphone: calibration, projects: projects,
            transportFactory: { _, _ in quietRoom ? QuietRoomMonitor() as any AmbientMonitorTransporting : SilentMonitor() })
        ambient.guidedBaselineEnabled = guided
        let quietZone = ActiveQuietZoneController(engine: engine, profiles: profiles, ambient: ambient)
        return Rig(engine: engine, profiles: profiles, calibration: calibration, projects: projects, ambient: ambient,
                   quietZone: quietZone)
    }

    private func band(_ hz: Double, _ level: Double) -> AmbientSpectrumBand {
        AmbientSpectrumBand(lowerFrequencyHz: hz / 1.1, centerFrequencyHz: hz, upperFrequencyHz: hz * 1.1, levelDBFS: level)
    }

    private func snapshot(ambientDBFS: Double, confidence: Double = 0.95, stationarity: Double = 0.95,
                          spectrum: [AmbientSpectrumBand]? = nil,
                          mode: AmbientSeparationMode = .modeledPlaybackSubtraction) -> AmbientAnalysisSnapshot {
        AmbientAnalysisSnapshot(
            sampleRate: 48_000, analyzedFrames: 16_384, separationMode: mode, separationConfidence: confidence,
            predictionGain: mode == .modeledPlaybackSubtraction ? 1 : nil, microphoneLevelDBFS: ambientDBFS + 8,
            predictedPlaybackLevelDBFS: mode == .modeledPlaybackSubtraction ? ambientDBFS + 6 : nil,
            ambientLevelDBFS: ambientDBFS, ambientLevelDBSPL: nil, stationarityScore: stationarity,
            periodicityScore: 0.2, periodicFrequencyHz: nil, lowFrequencyEnergyFraction: 0.3,
            cancellationCandidateScore: 0.2, character: .broadband,
            spectrum: spectrum ?? [
                band(80, ambientDBFS - 3), band(160, ambientDBFS - 2), band(1_000, ambientDBFS),
                band(2_500, ambientDBFS - 1), band(6_000, ambientDBFS - 2), band(12_000, ambientDBFS - 4),
            ],
            tonalComponents: [])
    }

    // MARK: Stage response at the standard rates

    private func configuration(_ mode: ActiveAcousticsPlaybackAdaptationMode, strength: Double, maximumLift: Double = 3)
        -> AmbientCompensationConfiguration
    {
        var c = AmbientCompensationConfiguration()
        c.playbackAdaptationMode = mode
        c.enabled = mode != .off
        c.strength = strength
        c.maximumLevelCompensationDB = maximumLift
        c.baselineAmbientLevelDBFS = -50
        if mode == .conversationFocus {
            c.conversationPreservation = ConversationPreservationConfiguration(
                maximumOverallAttenuationDB: 4, maximumPresenceCutDB: 3, maximumLowRestorationDB: 1.75,
                maximumDetailRestorationDB: 0.75, minimumConversationEvidence: 0.35, attackSeconds: 1.5, releaseSeconds: 8)
        }
        return c
    }

    private func plan(_ mode: ActiveAcousticsPlaybackAdaptationMode, strength: Double, maximumLift: Double = 3) throws
        -> AmbientCompensationTarget
    {
        let c = configuration(mode, strength: strength, maximumLift: maximumLift)
        switch mode {
        case .off:
            return .unity
        case .musicFocus:
            return try AmbientCompensationPlanner().plan(
                snapshot: snapshot(ambientDBFS: -24), configuration: c, availableHeadroomDB: 6)
        case .conversationFocus:
            return try ConversationPreservationPlanner().plan(
                snapshot: snapshot(ambientDBFS: -28, stationarity: 0.52, spectrum: [
                    band(80, -62), band(160, -56), band(300, -41), band(600, -35), band(1_000, -31), band(2_000, -30),
                    band(3_500, -33), band(6_000, -50), band(10_000, -58),
                ]),
                configuration: c)
        }
    }

    private static let probeHz: [Double] = [100, 1_000, 2_200, 9_000]

    /// Rendered gain in dB at each probe tone through the production mapping (engine snapshot attach, translator,
    /// unified graph host).
    private func renderedGainsDB(_ target: AmbientCompensationTarget, rate: Double) throws -> [Double] {
        var graph = N60DSPGraphSnapshotMakeUnity(rate)
        try AudioIOEngine().attachAmbientCompensation(target, to: &graph)
        let stereo = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &graph, sampleRate: rate))
        let host = try UnifiedGraphHost(spec: stereo.makeSpec())
        defer { host.release() }
        let frames = Int(rate * 0.5) / block * block
        let input = (0..<frames).map { i in
            Float(Self.probeHz.reduce(0.0) { $0 + 0.05 * sin(2 * .pi * $1 * Double(i) / rate) })
        }
        var output: [Float] = []
        var position = 0
        while position + block <= frames {
            let chunk = Array(input[position..<position + block])
            output += try host.processOffline(input: [chunk, chunk], frames: block)[0]
            position += block
        }
        let start = frames / 2
        return Self.probeHz.map { hz in
            20 * log10(level(Array(output[start...]), hz: hz, rate: rate) / level(Array(input[start...]), hz: hz, rate: rate))
        }
    }

    /// Hann-windowed single-bin DFT magnitude (test measurement only).
    private func level(_ x: [Float], hz: Double, rate: Double) -> Double {
        var re = 0.0, im = 0.0
        let n = Double(x.count)
        for (i, v) in x.enumerated() {
            let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / n)
            let phase = 2 * .pi * hz * Double(i) / rate
            re += w * Double(v) * cos(phase)
            im -= w * Double(v) * sin(phase)
        }
        return (re * re + im * im).squareRoot()
    }

    /// The control-plane model's gain at `hz` (dense grid, nearest point).
    private func modelGainDB(_ target: AmbientCompensationTarget, hz: Double, rate: Double) -> Double {
        let points = AmbientCompensationResponseModel.response(target: target, sampleRate: rate, pointCount: 4_000)
        return points.min { abs(log($0.frequencyHz / hz)) < abs(log($1.frequencyHz / hz)) }?.gainDB ?? .nan
    }

    func testStageResponseForEachModeStrengthAndLiftAtEveryRate() throws {
        let off = try plan(.off, strength: 1)
        let music = try [0, 0.5, 1].map { try plan(.musicFocus, strength: $0) }
        let conversation = try plan(.conversationFocus, strength: 1)
        let smallLift = try plan(.musicFocus, strength: 1, maximumLift: 1)
        let largeLift = try plan(.musicFocus, strength: 1, maximumLift: 6)

        // Strength scales the adaptation: nothing at 0, more at 1 than at 0.5.
        XCTAssertFalse(music[0].active, "Strength 0 changes nothing")
        XCTAssertGreaterThan(abs(music[2].presenceSupportDB) + abs(music[2].levelDB),
                             abs(music[1].presenceSupportDB) + abs(music[1].levelDB))
        XCTAssertGreaterThan(music[1].levelDB + music[1].presenceSupportDB, 0)
        // Maximum lift bounds the level lift.
        XCTAssertLessThanOrEqual(smallLift.levelDB, 1 + 1e-9)
        XCTAssertLessThanOrEqual(largeLift.levelDB, 6 + 1e-9)
        XCTAssertGreaterThan(largeLift.levelDB, smallLift.levelDB)
        // Conversation Focus only turns music down.
        XCTAssertLessThan(conversation.levelDB, 0)
        XCTAssertLessThan(conversation.presenceSupportDB, 0)

        for rate in Self.rates {
            for (name, target) in [("off", off), ("music 0", music[0]), ("music 0.5", music[1]), ("music 1", music[2]),
                                   ("conversation", conversation), ("lift 1", smallLift), ("lift 6", largeLift)] {
                let rendered = try renderedGainsDB(target, rate: rate)
                for (hz, gain) in zip(Self.probeHz, rendered) {
                    let expected = target.active || name == "conversation" ? modelGainDB(target, hz: hz, rate: rate) : 0
                    XCTAssertEqual(gain, expected, accuracy: 0.15, "\(name) at \(hz) Hz, \(rate) Hz")
                }
                if name == "conversation" {
                    XCTAssertLessThanOrEqual(rendered.max() ?? 0, 0.05, "conversation never lifts at \(rate)")
                }
                if name == "lift 1" {
                    XCTAssertLessThan(rendered[0], 1 + max(target.lowSupportDB, 0) + 0.2, "lift bound at \(rate)")
                }
            }
            let strengths = try [music[1], music[2]].map { try renderedGainsDB($0, rate: rate)[2] }
            XCTAssertGreaterThan(strengths[1], strengths[0] + 0.1, "Strength 1 lifts presence more than 0.5 at \(rate)")
        }
    }

    // MARK: Guided baseline

    private func quietWindow(_ level: Double = -60, swing: Double = 0) -> AmbientAnalysisSnapshot {
        snapshot(ambientDBFS: level + swing, mode: .microphoneOnly)
    }

    func testGuidedBaselineCapturesASteadyQuietRoomWithItsMicrophone() throws {
        let rig = makeRig()
        try rig.ambient.beginGuidedQuietBaseline()
        XCTAssertEqual(rig.ambient.baselineCapture, .collecting(progress: 0))
        for i in 0..<11 {
            rig.ambient.feedGuidedBaselineForTesting(quietWindow(swing: i % 2 == 0 ? 0.4 : -0.4), playbackPeakDBFS: -.infinity)
            guard case .collecting = rig.ambient.baselineCapture else { return XCTFail("window \(i) ended the check") }
        }
        rig.ambient.feedGuidedBaselineForTesting(quietWindow(swing: -0.4), playbackPeakDBFS: -90)
        guard case .captured = rig.ambient.baselineCapture else {
            return XCTFail("steady quiet room refused: \(rig.ambient.baselineCapture)")
        }
        let record = try XCTUnwrap(rig.ambient.storedQuietBaseline)
        XCTAssertEqual(record.microphoneUID, "mic")
        XCTAssertEqual(record.inputChannelIndex, 0)
        XCTAssertEqual(record.levelDBFS, -60, accuracy: 0.1)
        XCTAssertEqual(record.bands.count, 6)
        XCTAssertEqual(rig.ambient.configuration.baselineAmbientLevelDBFS ?? 0, record.levelDBFS, accuracy: 1e-12)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.ambientCompensation?.quietBaseline, record,
                       "stored with the Playback System")
        XCTAssertFalse(rig.ambient.guidedQuietBaselineRunning)
    }

    /// G2: the whole path, from the button's action through the monitor's own polls and the playback reference of a running
    /// session. A paused player passes, one that plays ends the check.
    func testTheGuidedCheckReadsTheRealPollsAndThePlaybackReference() async throws {
        struct Outputs: OutputDeviceCataloging {
            let device = AudioOutputDevice(
                deviceID: 41, uid: "dac", name: "DAC", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 2)
            func outputDevices() throws -> [AudioOutputDevice] { [device] }
        }
        for amplitude in [0, 0.4] {
            let engine = AudioIOEngine(deviceCatalog: Outputs())
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: "dac")
            let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: 48_000)
            session.markIOStartedForTesting()
            try engine.installTestingStereoSession(session)
            let bridge = try XCTUnwrap(session.bridgeForTesting)
            N60RealtimeAudioBridgeSetOutputGain(bridge, 1)
            N60RealtimeAudioBridgeConfigureOutputGate(bridge, 0, 0)
            let rig = makeRig(engine: engine, quietRoom: true)
            XCTAssertEqual(engine.lifecycleState, .running)
            try rig.ambient.beginGuidedQuietBaseline()
            defer { rig.ambient.stopMonitoring(); session.stop(fadeOut: false) }
            var position = 0
            for _ in 0..<1_500 where rig.ambient.guidedQuietBaselineRunning {
                for _ in 0..<4 { play(256, amplitude: amplitude, position: &position, through: bridge) }
                try await Task.sleep(for: .milliseconds(10))
            }
            if amplitude > 0 {
                XCTAssertEqual(rig.ambient.baselineCapture, .refused(.playing))
                XCTAssertNil(rig.ambient.storedQuietBaseline)
            } else {
                XCTAssertNotNil(rig.ambient.storedQuietBaseline, "\(rig.ambient.baselineCapture)")
            }
        }
    }

    /// One capture and one output callback, as Core Audio would make them.
    private func play(_ frames: Int, amplitude: Double, position: inout Int, through bridge: OpaquePointer) {
        var input = (0..<frames).flatMap { i -> [Float] in
            let v = Float(amplitude * sin(2 * .pi * 1_000 * Double(position + i) / 48_000))
            return [v, v]
        }
        position += frames
        var output = [Float](repeating: 0, count: frames * 2)
        input.withUnsafeMutableBytes { inBytes in
            output.withUnsafeMutableBytes { outBytes in
                var inList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(inBytes.count), mData: inBytes.baseAddress))
                var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
                var stamp = AudioTimeStamp()
                _ = N60CaptureIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
                _ = N60OutputIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
            }
        }
    }

    func testGuidedBaselineIsRefusedWhilePlaying() throws {
        let rig = makeRig()
        try rig.ambient.beginGuidedQuietBaseline()
        rig.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: -.infinity)
        rig.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: -24)
        XCTAssertEqual(rig.ambient.baselineCapture, .refused(.playing), "music playing ends the check at once")
        XCTAssertNil(rig.ambient.storedQuietBaseline)

        // A poll with no playback reference is skipped, not counted as quiet or as playing...
        try rig.ambient.beginGuidedQuietBaseline()
        rig.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: .nan)
        XCTAssertEqual(rig.ambient.baselineCapture, .collecting(progress: 0), "an unknown first poll is skipped")
        for _ in 0..<12 { rig.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: -.infinity) }
        guard case .captured = rig.ambient.baselineCapture else { return XCTFail("\(rig.ambient.baselineCapture)") }
        try rig.ambient.clearQuietBaseline()

        // ...but a run of them means a pause cannot be confirmed.
        try rig.ambient.beginGuidedQuietBaseline()
        for _ in 0...AmbientCompensationController.maximumUnconfirmedBaselineWindows {
            rig.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: .nan)
        }
        XCTAssertEqual(rig.ambient.baselineCapture, .refused(.playbackUnconfirmed))
        XCTAssertNil(rig.ambient.configuration.baselineAmbientLevelDBFS)
    }

    func testGuidedBaselineIsRefusedWhenTheRoomIsNotSteady() throws {
        let rig = makeRig()
        try rig.ambient.beginGuidedQuietBaseline()
        for i in 0..<12 {
            rig.ambient.feedGuidedBaselineForTesting(quietWindow(swing: i == 6 ? 9 : 0), playbackPeakDBFS: -.infinity)
        }
        XCTAssertEqual(rig.ambient.baselineCapture, .refused(.levelUnsteady))
        XCTAssertNil(rig.ambient.storedQuietBaseline)
        XCTAssertEqual(
            PlaybackAdaptationPageModel.baselineStatus(
                capture: rig.ambient.baselineCapture, record: nil, legacyLevelDBFS: nil, needsNewMicrophone: false),
            QuietBaselineRefusal.levelUnsteady.message)
    }

    func testGuidedBaselineNeedsAMicrophone() {
        let rig = makeRig()
        rig.calibration.selectInput(uid: nil)
        XCTAssertThrowsError(try rig.ambient.beginGuidedQuietBaseline())
        XCTAssertEqual(rig.ambient.baselineCapture, .refused(.microphoneRequired))
    }

    func testBaselineSurvivesRelaunchAndAnotherMicrophoneAsksForANewOne() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let first = makeRig(root: root)
        try first.ambient.beginGuidedQuietBaseline()
        for _ in 0..<12 { first.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: -.infinity) }
        let record = try XCTUnwrap(first.ambient.storedQuietBaseline)

        // Relaunch: new controllers on the same files.
        let second = makeRig(root: root)
        second.ambient.prepareForUse()
        XCTAssertEqual(second.ambient.storedQuietBaseline, record)
        XCTAssertEqual(second.ambient.effectiveQuietBaselineSpectrum, record.spectrum, "band spectrum restored")
        XCTAssertEqual(second.ambient.planningConfiguration.baselineAmbientLevelDBFS ?? 0, record.levelDBFS, accuracy: 1e-12)
        XCTAssertFalse(second.ambient.quietBaselineNeedsNewMicrophone)

        // Another microphone: the stored baseline is not used and the planner asks for a new one.
        second.calibration.selectInput(uid: "mic2")
        XCTAssertTrue(second.ambient.quietBaselineNeedsNewMicrophone)
        XCTAssertNil(second.ambient.planningConfiguration.baselineAmbientLevelDBFS)
        XCTAssertNil(second.ambient.effectiveQuietBaselineSpectrum)
        var c = second.ambient.planningConfiguration
        c.playbackAdaptationMode = .musicFocus
        let target = try AmbientCompensationPlanner().plan(
            snapshot: snapshot(ambientDBFS: -24), configuration: c, availableHeadroomDB: 6)
        XCTAssertEqual(target.holdReason, .baselineRequired)
        XCTAssertTrue(PlaybackAdaptationPageModel.baselineStatus(
            capture: .idle, record: record, legacyLevelDBFS: record.levelDBFS, needsNewMicrophone: true)
            .contains("another microphone"))

        // Flag off: today's behaviour, the level baseline is used whatever the microphone.
        let legacy = makeRig(root: root, guided: false)
        legacy.ambient.prepareForUse()
        legacy.calibration.selectInput(uid: "mic2")
        XCTAssertFalse(legacy.ambient.quietBaselineNeedsNewMicrophone)
        XCTAssertNotNil(legacy.ambient.planningConfiguration.baselineAmbientLevelDBFS)
        XCTAssertNil(legacy.ambient.effectiveQuietBaselineSpectrum)
    }

    func testConfigurationWrittenBeforeE30StillDecodes() throws {
        var old = AmbientCompensationConfiguration()
        old.baselineAmbientLevelDBFS = -55
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "quietBaseline")
        let decoded = try JSONDecoder().decode(
            AmbientCompensationConfiguration.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.quietBaseline)
        XCTAssertEqual(decoded.baselineAmbientLevelDBFS, -55)
        XCTAssertTrue(PlaybackAdaptationPageModel.baselineStatus(
            capture: .idle, record: nil, legacyLevelDBFS: -55, needsNewMicrophone: false).contains("Measure again"))
    }

    func testClearRemovesTheStoredBaseline() throws {
        let rig = makeRig()
        try rig.ambient.beginGuidedQuietBaseline()
        for _ in 0..<12 { rig.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: -.infinity) }
        XCTAssertNotNil(rig.ambient.storedQuietBaseline)
        try rig.ambient.clearQuietBaseline()
        XCTAssertNil(rig.ambient.storedQuietBaseline)
        XCTAssertNil(rig.profiles.selectedSystemProfile?.state.ambientCompensation?.quietBaseline)
        XCTAssertNil(rig.ambient.effectiveQuietBaselineSpectrum)
    }

    // MARK: Undo

    /// Undo puts the tuning back through the same setters and never touches the measured baseline.
    func testUndoRestoresTuningAndKeepsTheBaseline() throws {
        let rig = makeRig()
        try rig.ambient.beginGuidedQuietBaseline()
        for _ in 0..<12 { rig.ambient.feedGuidedBaselineForTesting(quietWindow(), playbackPeakDBFS: -.infinity) }
        let record = try XCTUnwrap(rig.ambient.storedQuietBaseline)
        let before = ActiveAcousticsEditState.current(ambient: rig.ambient, quietZone: rig.quietZone)
        try rig.ambient.setStrength(0.3)
        try rig.ambient.setMaximumLevelCompensationDB(5)
        try ActiveAcousticsEditState.apply(before, ambient: rig.ambient, quietZone: rig.quietZone)
        XCTAssertEqual(rig.ambient.configuration.strength, before.strength)
        XCTAssertEqual(rig.ambient.configuration.maximumLevelCompensationDB, before.maximumLevelCompensationDB)
        XCTAssertEqual(rig.ambient.storedQuietBaseline, record, "undo never removes the measured baseline")
    }

    // MARK: Navigation and layout

    func testPlaybackAdaptationRowFollowsDynamicsOnlyWithTheFlag() {
        let on = ProductionSection.sidebarGroups(playbackAdaptation: true).first { $0.title == "Playback" }?.sections ?? []
        XCTAssertEqual(on, [.equalizer, .dynamics, .playbackAdaptation, .meters])
        let all = ProductionSection.sidebarGroups(upmixer: true, playbackAdaptation: true)
            .first { $0.title == "Playback" }?.sections ?? []
        XCTAssertEqual(all, [.equalizer, .dynamics, .playbackAdaptation, .upmixer, .meters])
        let designed = ProductionSection.sidebarGroups(designLanguage: true, playbackAdaptation: true)
            .first { $0.title == "Playback" }?.sections ?? []
        XCTAssertEqual(designed.firstIndex(of: .playbackAdaptation), 2)
        let off = ProductionSection.sidebarGroups().flatMap(\.sections)
        XCTAssertFalse(off.contains(.playbackAdaptation))
        XCTAssertEqual(ProductionSection.playbackAdaptation.title, "Playback Adaptation")
        XCTAssertFalse(FeatureFlag.everyday.defaultEnabled)
        XCTAssertTrue(FeatureFlag.all.contains(.everyday))
    }

    private func page(_ rig: Rig, size: CGSize) -> HostedPage {
        HostedPage(
            ProductionPlaybackAdaptationView(
                engine: rig.engine, ambient: rig.ambient, quietZone: rig.quietZone, microphone: rig.calibration,
                projects: rig.projects),
            size: size)
    }

    private func assertFits(width: CGFloat, height: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let rig = makeRig()
        let hosted = page(rig, size: CGSize(width: width, height: height))
        let controls = hosted.controls.filter { [.popup, .segmented, .toggle, .slider, .button].contains($0.kind) }
        XCTAssertTrue(controls.contains { $0.kind == .segmented }, "the mode picker is shown", file: file, line: line)
        // Design sliders and glass buttons are drawn by SwiftUI, not AppKit; the harness checks the hosted controls.
        XCTAssertTrue(controls.contains { $0.kind == .popup || $0.kind == .toggle }, "the tuning controls are shown",
                      file: file, line: line)
        for control in controls {
            let frame = control.view.convert(control.view.bounds, to: hosted.hosting)
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) starts left of the page at \(width)", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(control.label) ends past the page at \(width)", file: file, line: line)
        }
    }

    func testEveryControlFitsAt1280x800() { assertFits(width: 1_280, height: 800) }

    func testEveryControlFitsAt1920x1000() { assertFits(width: 1_920, height: 1_000) }

    /// The page's mode picker drives the controller through the production setter.
    func testModePickerSetsTheMode() throws {
        let rig = makeRig()
        let hosted = page(rig, size: CGSize(width: 1_280, height: 800))
        let picker = try XCTUnwrap(hosted.controls.first { $0.kind == .segmented && $0.items.contains("Music Focus") })
        let segmented = try XCTUnwrap(picker.view as? NSSegmentedControl)
        let index = try XCTUnwrap(picker.items.firstIndex(of: "Music Focus"))
        segmented.selectedSegment = index
        _ = segmented.sendAction(segmented.action, to: segmented.target)
        hosted.settle()
        XCTAssertEqual(rig.ambient.playbackAdaptationMode, .musicFocus)
        try rig.ambient.setPlaybackAdaptationMode(.off)
    }

    /// With the flag on, Active Acoustics shows the mode and a link instead of its own mode picker and tuning controls.
    /// (Glass-styled buttons are not AppKit controls, so the harness checks the picker that the link replaces.)
    func testActiveAcousticsLinksToThePageWithTheFlag() {
        let rig = makeRig()
        func hosted(link: (() -> Void)?) -> HostedPage {
            HostedPage(
                ProductionActiveAcousticsWorkspace(
                    engine: rig.engine, ambient: rig.ambient, quietZone: rig.quietZone,
                    adaptiveQuietZone: AdaptiveQuietZoneShadow(quietZone: rig.quietZone, ambient: rig.ambient),
                    feedForwardSurvey: QuietZoneFeedForwardSurveyController(
                        quietZone: rig.quietZone, calibration: rig.calibration),
                    feedForwardShadow: QuietZoneFeedForwardShadow(), feedForwardArming: nil, mimoTreatment: nil,
                    microphone: rig.calibration, projects: rig.projects, openPlaybackAdaptation: link),
                size: CGSize(width: 1_280, height: 2_400))
        }
        func modePicker(_ page: HostedPage) -> PageControl? {
            page.controls.first { ($0.kind == .segmented || $0.kind == .popup) && $0.items.contains("Music Focus") }
        }
        XCTAssertNil(modePicker(hosted(link: {})), "the page owns the mode picker when the flag is on")
        XCTAssertNotNil(modePicker(hosted(link: nil)), "flag off keeps today's picker")
    }

    // MARK: The real buttons (G1)

    func testClickingMeasureQuietRoomStartsTheGuidedCheckAndCancelStopsIt() throws {
        let rig = makeRig()
        let hosted = page(rig, size: CGSize(width: 1_280, height: 1_400))
        XCTAssertFalse(rig.ambient.guidedQuietBaselineRunning)
        hosted.click(hosted.drawnControls[1])
        XCTAssertTrue(rig.ambient.guidedQuietBaselineRunning, "Measure Quiet Room")
        hosted.settle()
        hosted.click(hosted.drawnControls[1])
        XCTAssertFalse(rig.ambient.guidedQuietBaselineRunning, "Cancel")
    }

    func testClickingOpenPlaybackAdaptationOpensThePage() {
        let rig = makeRig()
        var opened = 0
        let page = HostedPage(
            ProductionActiveAcousticsWorkspace(
                engine: rig.engine, ambient: rig.ambient, quietZone: rig.quietZone,
                adaptiveQuietZone: AdaptiveQuietZoneShadow(quietZone: rig.quietZone, ambient: rig.ambient),
                feedForwardSurvey: QuietZoneFeedForwardSurveyController(quietZone: rig.quietZone, calibration: rig.calibration),
                feedForwardShadow: QuietZoneFeedForwardShadow(), feedForwardArming: nil, mimoTreatment: nil,
                microphone: rig.calibration, projects: rig.projects, openPlaybackAdaptation: { opened += 1 }),
            size: CGSize(width: 1_280, height: 2_400))
        page.click(page.drawnControls[1])
        XCTAssertEqual(opened, 1)
    }
}
