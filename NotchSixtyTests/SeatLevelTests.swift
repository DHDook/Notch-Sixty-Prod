import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// A device volume control the test sets: a level and its dB value, or none of its own.
private final class FakeVolumeController: MasterVolumeDeviceControlling {
    var onExternalChange: (() -> Void)?
    var snapshots: [AudioDeviceID: MasterVolumeDeviceSnapshot] = [:]

    static func device(level: Double, dB: Double?) -> MasterVolumeDeviceSnapshot {
        MasterVolumeDeviceSnapshot(
            capabilities: MasterVolumeDeviceCapabilities(volumeReadable: true, volumeWritable: true), level: level, muted: nil, levelDB: dB)
    }

    struct Unreadable: Error {}
    var inspectFails = false

    func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
        if inspectFails { throw Unreadable() }
        return snapshots[deviceID] ?? MasterVolumeDeviceSnapshot(capabilities: .softwareOnly, level: nil, muted: nil)
    }

    func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
    func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
    func monitor(deviceID: AudioDeviceID?) throws {}
    func stopMonitoring() {}
}

/// E30 S4 (`e30.everyday`): the seat level calibration, the contour's Calibrated Level source and the Meters estimate. The
/// core maths and the level laws are in `test_seat_level.cpp`, `test_loudness.cpp` and the reference lab's E30 case.
@MainActor
final class SeatLevelTests: XCTestCase {
    private static let rates = EQRenderHarness.rates
    private let volume = FakeVolumeController()

    private func record(
        spl: Double = 75, lufs: Double = -23, deviceDB: Double = -10,
        source: AbsoluteMicrophoneCalibration.Source? = .acousticCalibrator, fixed: Bool = true
    ) -> SeatLevelCalibration {
        SeatLevelCalibration(
            splDB: spl, stimulusLUFS: lufs, deviceVolumeDB: deviceDB, microphoneUID: "mic", microphoneName: "Mic",
            absoluteSource: source, amplifierVolumeFixed: fixed, date: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func makeEngine(rate: Double = 48_000, store: (any MasterVolumePersisting)? = nil, enabled: Bool = true) throws -> AudioIOEngine {
        let ranges = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]
        let devices = [(41, "dac"), (42, "other"), (77, "fixture")].map {
            AudioOutputDevice(deviceID: AudioDeviceID($0.0), uid: $0.1, name: $0.1, nominalSampleRate: rate,
                              availableSampleRateRanges: ranges, outputChannelCount: 2)
        }
        let engine = AudioIOEngine(
            deviceCatalog: OfflineOutputCatalog(devices: devices), masterVolumeController: volume, masterVolumeStore: store)
        engine.seatLevel.isEnabled = enabled
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        return engine
    }

    private func useContour(_ source: LoudnessLevelSource, on engine: AudioIOEngine) throws {
        var dynamics = engine.dynamicsConfiguration
        dynamics.loudnessContour.enabled = true
        dynamics.loudnessContour.levelSource = source
        try engine.replaceDynamicsConfiguration(dynamics)
    }

    private func loudnessBlock(_ engine: AudioIOEngine, rate: Double) throws -> [Float] {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
        return try XCTUnwrap(configuration.stereoStages.loudness)
    }

    private func render(_ engine: AudioIOEngine, rate: Double) throws -> [Float] {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        var out: [Float] = []
        for block in 0..<Int(rate * 0.3 / 512) {
            let input = (0..<512).map { Float(0.1 * sin(2 * Double.pi * 50 * Double(block * 512 + $0) / rate)) }
            out += try host.processOffline(input: [input, input], frames: 512)[0]
        }
        return out
    }

    // MARK: The contour source

    /// The system volume law assumes the reference level at -6 dB of volume. A calibration that says exactly that must
    /// render the same samples.
    func testCalibratedSourceMatchesTheSystemVolumeLawWhenTheLevelsAgreeAtEveryRate() throws {
        for rate in Self.rates {
            volume.snapshots = [:]
            let engine = try makeEngine(rate: rate)
            try engine.setMasterVolumeLevel(0.5)
            try useContour(.systemVolume, on: engine)
            let system = try render(engine, rate: rate)
            XCTAssertEqual(try loudnessBlock(engine, rate: rate).count, 32, "today's block is untouched at \(rate)")

            let target = engine.dynamicsConfiguration.loudnessContour.referencePhons + 6
            let k = target - N60_MEASURE_SEAT_PROGRAMME_LUFS
            engine.setSeatLevelCalibration(record(spl: 80, lufs: 80 - k, deviceDB: 0))
            try useContour(.calibrated, on: engine)
            let block = try loudnessBlock(engine, rate: rate)
            XCTAssertEqual(block.count, 34)
            XCTAssertEqual(block[9], 2)
            XCTAssertEqual(Double(block[33]), target, accuracy: 1e-4)
            let largest = zip(try render(engine, rate: rate), system).map { abs($0 - $1) }.max() ?? 1
            XCTAssertLessThan(largest, 1e-5, "same shelves at \(rate)")
        }
    }

    func testCalibratedSourceFollowsTheDeviceVolumeAndFallsBackWithoutACalibration() throws {
        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: -10)
        volume.snapshots[42] = FakeVolumeController.device(level: 0.5, dB: -10)
        let engine = try makeEngine()
        try useContour(.calibrated, on: engine)
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000)[9], 0, "no calibration: System Volume")
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000).count, 32)
        XCTAssertNotNil(engine.calibratedLevelFallbackNote)

        engine.setSeatLevelCalibration(record())
        XCTAssertNil(engine.calibratedLevelFallbackNote)
        let before = try loudnessBlock(engine, rate: 48_000)[33]
        volume.snapshots[41] = FakeVolumeController.device(level: 0.4, dB: -16)
        volume.onExternalChange?()
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000)[33], before - 6, accuracy: 1e-4)

        try engine.selectOutput(uid: "other")
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000)[9], 0, "another output has no calibration")
        XCTAssertNotNil(engine.calibratedLevelFallbackNote)
        try engine.selectOutput(uid: "dac")
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000)[9], 2, "and the first one keeps its own")

        volume.snapshots[41] = FakeVolumeController.device(level: 0.4, dB: nil)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000)[9], 0, "a volume without dB is unknown")
    }

    func testFlagOffIgnoresAStoredCalibration() throws {
        let engine = try makeEngine()
        engine.setSeatLevelCalibration(record(deviceDB: 0))
        try useContour(.calibrated, on: engine)
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000)[9], 2)
        engine.seatLevel.isEnabled = false
        XCTAssertEqual(try loudnessBlock(engine, rate: 48_000)[9], 0)
        XCTAssertFalse(engine.calibratedLevelSourceAvailable)
        XCTAssertNil(engine.calibratedLevelFallbackNote, "nothing new shows with the flag off")
        XCTAssertNil(engine.estimatedSeatLevelDB(outputLUFS: -20))
        XCTAssertEqual(LoudnessLevelSource.offered(calibrated: false), [.systemVolume, .integrated])
        XCTAssertTrue(LoudnessLevelSource.offered(calibrated: true).contains(.calibrated))
    }

    // MARK: Running sessions follow the volume

    func testARunningStereoSessionFollowsVolumeAndCalibration() throws {
        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: -10)
        let engine = try makeEngine()
        engine.setSeatLevelCalibration(record())
        let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: 48_000)
        session.markIOStartedForTesting()
        try engine.installTestingStereoSession(session)
        defer { session.stop(fadeOut: false) }
        try useContour(.calibrated, on: engine)
        func live() throws -> [Float] {
            let host = try XCTUnwrap(session.unifiedGraphReadback)
            XCTAssertTrue(host.waitForDeferredBuilds())
            return try XCTUnwrap(host.spec.stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId }?.params)
        }
        let before = try live()
        XCTAssertEqual(before.count, 34)
        volume.snapshots[41] = FakeVolumeController.device(level: 0.3, dB: -22)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(try live()[33], before[33] - 12, accuracy: 1e-4)
        engine.setSeatLevelCalibration(nil)
        XCTAssertEqual(try live().count, 32, "forgetting it falls back at once")
    }

    /// N-channel: the software volume is applied after the graph, so it belongs in [33]; a drag is one posted parameter.
    func testARunningWideSessionCountsTheSoftwareVolumeAtEveryRate() throws {
        for rate in Self.rates {
            volume.snapshots = [:]
            let engine = try makeEngine(rate: rate)
            try engine.selectOutput(uid: "fixture")
            engine.setSeatLevelCalibration(record(deviceDB: 0))
            try engine.setMasterVolumeLevel(1)
            var bass = BassManagementConfiguration()
            bass.enabled = true
            try engine.replaceBassManagementConfiguration(bass)
            let session = try makeWideSession(device: try XCTUnwrap(engine.selectedOutputDevice), rate: rate)
            try engine.installTestingNChannelSession(session)
            defer { engine.removeTestingNChannelSession() }
            try useContour(.calibrated, on: engine)
            let host = try XCTUnwrap(session.unifiedGraphReadback)
            func live() throws -> UnifiedGraphStageSpec {
                XCTAssertTrue(host.waitForDeferredBuilds())
                return try XCTUnwrap(host.spec.stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId })
            }
            let full = try live()
            XCTAssertEqual(full.params.count, 34, "at \(rate)")
            let others = host.spec.stages.filter { $0.stageId != UnifiedGraphConfiguration.loudnessStageId }

            try engine.setMasterVolumeLevel(0.5)
            let taper = try XCTUnwrap(MasterVolumeConfiguration.softwareTaperDB(forLevel: 0.5))
            let half = try live()
            XCTAssertEqual(Double(half.params[33]), Double(full.params[33]) + taper, accuracy: 1e-3, "at \(rate)")
            XCTAssertEqual(Array(half.params[0..<33]), Array(full.params[0..<33]))
            XCTAssertEqual(host.spec.stages.filter { $0.stageId != UnifiedGraphConfiguration.loudnessStageId }, others)
            XCTAssertTrue(session.unifiedGraphReadback === host, "no rebuild at \(rate)")

            try engine.setMasterVolumeLevel(0)
            XCTAssertEqual(try live().params[33], 0, "silence is the bottom of the range, not an error")
        }
    }

    /// G14: what the graph turns down before or after the contour is not at the seat, so the contour counts it: the gain
    /// controls, the balance and the speaker trims, as the mean power of the two speakers.
    func testTheStereoSeatLevelCountsTheGraphsOwnGainAtEveryRate() throws {
        for rate in Self.rates {
            volume.snapshots = [:]
            let engine = try makeEngine(rate: rate)
            engine.setSeatLevelCalibration(record(deviceDB: 0))
            try useContour(.calibrated, on: engine)
            func seat() throws -> Double { Double(try loudnessBlock(engine, rate: rate)[33]) }
            let base = try seat()
            try engine.replaceGainConfiguration(DSPGainConfiguration(inputPreampDB: 3, headroomAttenuationDB: -5, outputGainDB: -4))
            XCTAssertEqual(try seat(), base - 6, accuracy: 1e-3, "at \(rate)")
            try engine.replaceGainConfiguration(DSPGainConfiguration())

            var playback = engine.playbackControlConfiguration
            playback.balance = 1
            try engine.replacePlaybackControlConfiguration(playback)
            XCTAssertEqual(try seat(), base - 10 * log10(2), accuracy: 1e-3, "one speaker is silent at \(rate)")
            playback.balance = 0
            try engine.replacePlaybackControlConfiguration(playback)

            var alignment = StereoBassAlignment()
            alignment.left.trimDB = -6
            alignment.right.trimDB = -6
            try engine.applyStereoAlignment(alignment)
            XCTAssertEqual(try seat(), base - 6, accuracy: 1e-3, "speaker trims at \(rate)")
            alignment.right.trimDB = 0
            try engine.applyStereoAlignment(alignment)
            XCTAssertEqual(try seat(), base + 10 * log10((1 + pow(10, -0.6)) / 2), accuracy: 1e-3, "their mean power at \(rate)")
            try engine.applyStereoAlignment(nil)
            XCTAssertEqual(try seat(), base, accuracy: 1e-6)
        }
    }

    /// An output trim is edited in one step with the graph that applies it, so the seat level must use the new one at once.
    func testAnOutputTrimAndTheSeatLevelArriveTogetherAtEveryRate() throws {
        try requireGraduated(.outputProtection)
        let flags = FeatureFlags()
        flags.setEnabled(true, for: .outputProtection)
        UnifiedGraphOutputProtection.refresh(flags, settings: OutputProtectionSettings())
        defer {
            flags.resetOverrides()
            UnifiedGraphOutputProtection.refresh(flags, settings: OutputProtectionSettings())
        }
        for (rate, routed) in Self.rates.flatMap({ [($0, false), ($0, true)] }) {
            volume.snapshots = [:]
            let engine = try makeEngine(rate: rate)
            if routed { try engine.selectOutput(uid: "fixture") }
            engine.setSeatLevelCalibration(record(deviceDB: 0))
            try engine.setMasterVolumeLevel(1)
            var stop = {}
            defer { stop() }
            var host: UnifiedGraphHost?
            if routed {
                try useContour(.calibrated, on: engine)
                host = try startRouted(engine, rate: rate)
                stop = { engine.removeTestingNChannelSession() }
            } else {
                let session = try CoreAudioTransportSession(
                    testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: rate)
                session.markIOStartedForTesting()
                try engine.installTestingStereoSession(session)
                stop = { session.stop(fadeOut: false) }
                try useContour(.calibrated, on: engine)
                host = session.unifiedGraphReadback
            }
            let running = try XCTUnwrap(host)
            func stage(_ id: UInt32) throws -> [Float] {
                XCTAssertTrue(running.waitForDeferredBuilds())
                return try XCTUnwrap(running.spec.stages.first { $0.stageId == id }).params
            }
            let gainStage = UInt32(N60_LSTAGE_OUTPUT_GAIN)
            let base = try stage(UnifiedGraphConfiguration.loudnessStageId)[33], gain = try stage(gainStage)[0]
            var dynamics = engine.dynamicsConfiguration
            var protection = OutputProtectionSettings()
            for lane in 0..<2 { protection.lanes[lane] = .init(trimDB: -6) }
            dynamics.outputProtection = protection
            try engine.replaceDynamicsConfiguration(dynamics)
            XCTAssertEqual(try stage(gainStage)[0] / gain, Float(pow(10, -0.3)), accuracy: 1e-4, "\(rate), routed \(routed)")
            XCTAssertEqual(
                try stage(UnifiedGraphConfiguration.loudnessStageId)[33], base - 6, accuracy: 1e-3, "\(rate), routed \(routed)")
            if routed {
                let resolved = engine.resolvingSeatLevel(dynamics, wide: true, virtualSpeakers: true)
                XCTAssertEqual(
                    Float(try XCTUnwrap(resolved.loudnessContour.calibratedSeatLevelDB)), base, accuracy: 1e-3,
                    "Virtual Speakers have no output trims")
            }
        }
    }

    /// A two-way speaker pair on four channels of "fixture", as `buildRoutedTransport` builds it.
    private func startRouted(_ engine: AudioIOEngine, rate: Double) throws -> UnifiedGraphHost? {
        let output = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [0, 1].map { PhysicalOutputEndpoint(deviceUID: "fixture", channelIndex: $0) }),
                    .init(lane: 1, name: "Right", endpoints: [2, 3].map { PhysicalOutputEndpoint(deviceUID: "fixture", channelIndex: $0) })],
            crossoverHz: [2_000]))
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: [output], sampleRate: rate, selectedOutputUID: "fixture", bassManagementEnabled: false)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: engine.bassManagementConfiguration)
        let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        engine.transport.setSpeakerRoutingConfiguration(routing)
        let configuration = try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: plan, sampleRate: rate, inputs: engine.currentLiveGraphInputs)
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: output, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap, sampleRate: rate,
            unifiedGraphConfiguration: configuration)
        try engine.installTestingNChannelSession(session)
        return session.unifiedGraphReadback
    }

    /// The same in a running wide graph, where a gain change is one posted parameter. The balance is applied but not
    /// counted, as a volume step posts the level without it.
    func testARunningWideSeatLevelFollowsTheGainControlsAtEveryRate() throws {
        for rate in Self.rates {
            volume.snapshots = [:]
            let engine = try makeEngine(rate: rate)
            try engine.selectOutput(uid: "fixture")
            engine.setSeatLevelCalibration(record(deviceDB: 0))
            try engine.setMasterVolumeLevel(1)
            var bass = BassManagementConfiguration()
            bass.enabled = true
            try engine.replaceBassManagementConfiguration(bass)
            let session = try makeWideSession(device: try XCTUnwrap(engine.selectedOutputDevice), rate: rate)
            try engine.installTestingNChannelSession(session)
            defer { engine.removeTestingNChannelSession() }
            try useContour(.calibrated, on: engine)
            func seat() throws -> Double {
                let host = try XCTUnwrap(session.unifiedGraphReadback)
                XCTAssertTrue(host.waitForDeferredBuilds())
                return Double(try XCTUnwrap(host.spec.stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId }).params[33])
            }
            let base = try seat()
            try engine.replaceGainConfiguration(DSPGainConfiguration(inputPreampDB: 3, headroomAttenuationDB: -5, outputGainDB: -4))
            XCTAssertEqual(try seat(), base - 6, accuracy: 1e-3, "at \(rate)")
            try engine.replaceGainConfiguration(DSPGainConfiguration())
            XCTAssertEqual(try seat(), base, accuracy: 1e-6, "and back at \(rate)")
            var playback = engine.playbackControlConfiguration
            playback.balance = 1
            try engine.replacePlaybackControlConfiguration(playback)
            XCTAssertEqual(try seat(), base, accuracy: 1e-6, "a wide seat level leaves the balance out at \(rate)")
        }
    }

    /// N-channel with Automatic Headroom: the seat level and the reserved gain move together, both ways across the reference
    /// and through Forget and an unreadable volume. A (disarmed) treatment stage accepts posts only, so none may rebuild.
    /// Without Automatic Headroom the same changes take the one-parameter post where they can.
    func testTheWideReserveFollowsTheSeatLevelWithoutARebuildAtEveryRate() throws {
        try checkWideSeatLevel(treated: false, headroom: true)
        try checkWideSeatLevel(treated: false, headroom: false)
    }

    func testTheWideSeatLevelIsPostedUnderATreatmentStageAtEveryRate() throws {
        try requireGraduated(.outputProtection, because: "a treatment stage needs the hard limit")
        try checkWideSeatLevel(treated: true, headroom: true)
        try checkWideSeatLevel(treated: true, headroom: false)
    }

    private func checkWideSeatLevel(treated: Bool, headroom: Bool) throws {
        for rate in Self.rates {
            volume.snapshots = [:]
            volume.inspectFails = false
            let engine = try makeEngine(rate: rate)
            try engine.selectOutput(uid: "fixture")
            let deviceID = try XCTUnwrap(engine.selectedOutputDevice).deviceID
            volume.snapshots[deviceID] = FakeVolumeController.device(level: 1, dB: 0)
            engine.handleMasterVolumeDeviceChange()
            let reference = engine.dynamicsConfiguration.loudnessContour.referencePhons
            // 10 dB over the reference at 0 dB of device volume.
            engine.setSeatLevelCalibration(record(
                spl: 60, lufs: 60 - (reference + 10 - N60_MEASURE_SEAT_PROGRAMME_LUFS), deviceDB: 0))
            var bass = BassManagementConfiguration()
            bass.enabled = true
            try engine.replaceBassManagementConfiguration(bass)
            let session = try makeWideSession(device: try XCTUnwrap(engine.selectedOutputDevice), rate: rate)
            try engine.installTestingNChannelSession(session)
            defer { engine.removeTestingNChannelSession() }
            var dynamics = engine.dynamicsConfiguration
            dynamics.automaticHeadroom.enabled = headroom
            try engine.replaceDynamicsConfiguration(dynamics)
            try useContour(.calibrated, on: engine)
            if treated {
                let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
                let filters = MIMOTreatmentFilterSet(
                    sampleRate: rate, lowRateHz: low.lowRateHz, decimation: low.decimation, sourceCount: 1, tapCount: 16,
                    tauSeconds: 0.015, taps: [Float](repeating: 0, count: 16), solved: [], gridLowHz: 0, gridBins: 0)
                try session.applyMIMOStage(UnifiedGraphMIMOStage(filters: filters, sourceLanes: [0]))
                XCTAssertTrue(session.mimoStageAttached)
            }
            func state(_ note: String) throws -> (source: Float, seat: Double, reserveDB: Double) {
                XCTAssertNil(engine.seatLevel.retry, "\(note) was accepted at \(rate), treated \(treated), headroom \(headroom)")
                let host = try XCTUnwrap(session.unifiedGraphReadback)
                XCTAssertTrue(host.waitForDeferredBuilds())
                let params = try XCTUnwrap(host.spec.stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId }).params
                let stage = host.spec.stages.first { $0.stageId == UnifiedGraphProgramDSP.headroomStageId }
                XCTAssertEqual(stage != nil, headroom)
                let gain = stage?.params[0] ?? 1
                return (params[9], Double(params[33]), 20 * log10(Double(gain)))
            }
            let topology = try XCTUnwrap(session.unifiedGraphReadback).spec
            for (deviceDB, reserve) in [(0.0, 0.0), (-40, -10), (0, 0), (-40, -10)] {
                volume.snapshots[deviceID] = FakeVolumeController.device(level: 0.5, dB: deviceDB)
                engine.handleMasterVolumeDeviceChange()
                let now = try state("\(deviceDB) dB")
                XCTAssertEqual(now.source, 2)
                XCTAssertEqual(now.seat, reference + 10 + deviceDB + (headroom ? reserve : 0), accuracy: 1e-3)
                XCTAssertEqual(now.reserveDB, headroom ? reserve : 0, accuracy: 1e-3)
            }
            let calibration = engine.seatLevelCalibration
            engine.setSeatLevelCalibration(nil)
            var now = try state("Forget")
            XCTAssertEqual(now.source, 0)
            // E30 S5 (G8): System Volume follows the device's -40 dB and reserves its boost.
            XCTAssertEqual(now.reserveDB, headroom ? -8.5 : 0, accuracy: 1e-3)
            engine.setSeatLevelCalibration(calibration)
            now = try state("Store")
            XCTAssertEqual(now.source, 2, "a stored calibration plays at \(rate), headroom \(headroom)")
            XCTAssertEqual(now.seat, reference - (headroom ? 40 : 30), accuracy: 1e-3)
            volume.inspectFails = true
            engine.handleMasterVolumeDeviceChange()
            now = try state("an unreadable volume")
            XCTAssertEqual(now.source, 0)
            XCTAssertEqual(now.reserveDB, 0, accuracy: 1e-6)
            volume.inspectFails = false
            engine.handleMasterVolumeDeviceChange()
            now = try state("the volume readable again")
            XCTAssertEqual(now.source, 2)
            XCTAssertEqual(now.seat, reference - (headroom ? 40 : 30), accuracy: 1e-3)
            XCTAssertTrue(try XCTUnwrap(session.unifiedGraphReadback).spec.hasSameTopology(as: topology), "only posts at \(rate)")
            XCTAssertEqual(session.mimoStageAttached, treated)
        }
    }

    /// A publish that fails leaves the level unknown: going back to the earlier level still publishes, and a retry catches up.
    func testAFailedPublishIsRetriedAndNeverLeavesAStaleLevel() async throws {
        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: -10)
        let engine = try makeEngine()
        engine.setSeatLevelCalibration(record())
        try useContour(.calibrated, on: engine)
        let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: 48_000)
        try engine.installTestingStereoSession(session)
        defer { session.stop(fadeOut: false) }
        // Not marked as running, so every publish through the engine throws.
        volume.snapshots[41] = FakeVolumeController.device(level: 0.3, dB: -22)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertNil(engine.seatLevel.published)
        XCTAssertNotNil(engine.seatLevel.retry)
        while engine.seatLevel.retry != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(engine.lastErrorDescription, "running out of tries is reported")
        XCTAssertNil(engine.seatLevel.published)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertNotNil(engine.lastErrorDescription, "another volume event does not hide a contour that is still behind")

        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: -10)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertNotNil(engine.seatLevel.retry, "a new level gets new tries")
        session.markIOStartedForTesting()
        while engine.seatLevel.retry != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(engine.lastErrorDescription, "catching up clears it")
        engine.seatLevel.reportedFailure = "contour"
        engine.setLastError("another failure")
        engine.seatLevel.published = nil
        engine.refreshSeatLevelContour()
        XCTAssertNotNil(engine.seatLevel.published)
        XCTAssertEqual(engine.lastErrorDescription, "another failure", "only its own error is cleared")
        engine.setLastError(nil)
        XCTAssertEqual(engine.seatLevel.published?.levelDB, engine.seatProgrammeLevelDB(wide: false))
        let host = try XCTUnwrap(session.unifiedGraphReadback)
        XCTAssertTrue(host.waitForDeferredBuilds())
        let live = try XCTUnwrap(host.spec.stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId }).params
        XCTAssertEqual(Double(live[33]), try XCTUnwrap(engine.seatProgrammeLevelDB(wide: false)), accuracy: 1e-4)

        volume.inspectFails = true
        engine.handleMasterVolumeDeviceChange()
        XCTAssertFalse(engine.calibratedLevelSourceAvailable, "a volume that cannot be read is unknown")
        XCTAssertTrue(host.waitForDeferredBuilds())
        XCTAssertEqual(host.spec.stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId }?.params[9], 0)
    }

    /// Automatic Headroom reserves the calibrated boost. 30 dB under the reference is 7.5 dB of it, but the reserve itself
    /// makes the programme quieter, so the two settle at 40 dB under and 10 dB (G14).
    func testAutomaticHeadroomCoversTheCalibratedBoost() throws {
        let engine = try makeEngine()
        let reference = engine.dynamicsConfiguration.loudnessContour.referencePhons
        let k = reference - 30 - N60_MEASURE_SEAT_PROGRAMME_LUFS
        engine.setSeatLevelCalibration(record(spl: 60, lufs: 60 - k, deviceDB: 0))
        try engine.setMasterVolumeLevel(1)
        try useContour(.calibrated, on: engine)
        XCTAssertNotNil(engine.calibratedLevelHeadroomNote)
        func headroomDB() throws -> Double {
            20 * log10(Double(try engine.stereoTransportStartGraph(sampleRate: 48_000).headroomGainLinear))
        }
        XCTAssertEqual(try headroomDB(), 0, accuracy: 1e-5, "off: nothing changes the level")
        var dynamics = engine.dynamicsConfiguration
        dynamics.automaticHeadroom.enabled = true
        try engine.replaceDynamicsConfiguration(dynamics)
        XCTAssertNil(engine.calibratedLevelHeadroomNote)
        XCTAssertEqual(try headroomDB(), -10, accuracy: 1e-3)
        XCTAssertEqual(Double(try loudnessBlock(engine, rate: 48_000)[33]), reference - 40, accuracy: 1e-3)
        try useContour(.systemVolume, on: engine)
        XCTAssertEqual(try headroomDB(), 0, accuracy: 1e-5, "today's sources reserve nothing, as before")
    }

    /// The Virtual Speakers (binaural) and N-channel program both come from here: [33] holds the software volume, and so
    /// does its fallback.
    func testTheBinauralProgramCarriesTheSeatLevelAtEveryRate() throws {
        for rate in Self.rates {
            volume.snapshots = [:]
            let engine = try makeEngine(rate: rate)
            engine.setSeatLevelCalibration(record(deviceDB: 0))
            try useContour(.calibrated, on: engine)
            try engine.setMasterVolumeLevel(0.5)
            func block() throws -> [Float] {
                let program = try engine.makeUnifiedProgramDSP(sampleRate: rate, shape: try XCTUnwrap(UnifiedGraphLayoutShape(roles: [.frontLeft, .frontRight])), virtualSpeakers: true)
                return try XCTUnwrap(program?.stages.loudness)
            }
            let params = try block()
            XCTAssertEqual(params.count, 34)
            XCTAssertEqual(Double(params[33]), try XCTUnwrap(engine.seatProgrammeLevelDB(wide: true)), accuracy: 1e-4, "at \(rate)")
            XCTAssertLessThan(params[33], Float(try XCTUnwrap(engine.seatProgrammeLevelDB(wide: false))), "the software volume counts")
            engine.setSeatLevelCalibration(nil)
            XCTAssertEqual(try block().count, 34, "the block keeps its size, so a running graph takes the change as a post")
            XCTAssertEqual(try block()[9], 0)
        }
    }

    /// System Volume to Calibrated Level grows the block, so the running graph is rebuilt under the tone: no sample steps.
    func testChangingTheSourceOnARunningGraphDoesNotClickAtEveryRate() throws {
        for rate in Self.rates {
            volume.snapshots = [:]
            let engine = try makeEngine(rate: rate)
            engine.setSeatLevelCalibration(record(spl: 60, lufs: -20, deviceDB: 0))
            func spec(_ source: LoudnessLevelSource) throws -> UnifiedGraphSpec {
                try useContour(source, on: engine)
                var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
                return try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate)).makeSpec()
            }
            let host = try UnifiedGraphHost(spec: try spec(.systemVolume))
            let blocks = Int(rate * 0.5 / 512)
            var out: [Float] = []
            for block in 0..<blocks {
                if block == blocks / 2 { XCTAssertEqual(try host.apply(try spec(.calibrated)), .published) }
                let input = (0..<512).map { Float(0.1 * sin(2 * Double.pi * 50 * Double(block * 512 + $0) / rate)) }
                out += try host.processOffline(input: [input, input], frames: 512)[0]
            }
            let settled = out.count / 4
            let step = zip(out.dropFirst(settled + 1), out.dropFirst(settled)).map { abs($0 - $1) }.max() ?? 1
            let peak = out.dropFirst(settled).map(abs).max() ?? 0
            XCTAssertLessThan(Double(step), 2 * Double.pi * 50 / rate * Double(peak) * 1.1 + 1e-6, "at \(rate)")
            XCTAssertGreaterThan(peak, 0.105, "the calibrated boost is playing at \(rate)")
        }
    }

    private func makeWideSession(device: AudioOutputDevice, rate: Double) throws -> CoreAudioNChannelTransportSession {
        try WideSessionFixture.make(device: device, rate: rate)
    }

    // MARK: The estimate

    func testTheEstimateIsKPlusLoudnessPlusVolumeAndHidesWhenItCannotBeKnown() throws {
        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: -10)
        let engine = try makeEngine()
        XCTAssertNil(engine.estimatedSeatLevelDB(outputLUFS: -23), "no calibration")
        engine.setSeatLevelCalibration(record())
        XCTAssertEqual(try XCTUnwrap(engine.estimatedSeatLevelDB(outputLUFS: -23)), 75, accuracy: 0.1, "the reading itself")
        volume.snapshots[41] = FakeVolumeController.device(level: 0.4, dB: -20)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(try XCTUnwrap(engine.estimatedSeatLevelDB(outputLUFS: -17)), 71, accuracy: 0.1)
        XCTAssertNil(engine.estimatedSeatLevelDB(outputLUFS: nil), "no loudness yet")
        try engine.setMasterMuted(true)
        XCTAssertNil(engine.estimatedSeatLevelDB(outputLUFS: -17), "muted")
        try engine.setMasterMuted(false)
        for unusable in [record(source: nil), record(fixed: false), record(spl: 20)] {
            engine.setSeatLevelCalibration(unusable)
            XCTAssertNil(engine.estimatedSeatLevelDB(outputLUFS: -17))
            XCTAssertFalse(engine.calibratedLevelSourceAvailable)
        }
        XCTAssertEqual(LoudnessCardText.seatLevel(71.4), "about 71 dB SPL (estimated)")
    }

    // MARK: Several outputs and wide sessions (G11, G12)

    private func useTwoOutputs(_ engine: AudioIOEngine) {
        engine.transport.setSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: ["dac", "other"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 0) }),
                    .init(lane: 1, name: "Right", endpoints: ["dac", "other"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 1) })],
            crossoverHz: [2_000]))
    }

    /// The other output has a volume nobody follows, so no level is claimed and the contour goes by System Volume.
    func testSeveralOutputsUseNoSeatLevelAndSayWhy() throws {
        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: -10)
        let engine = try makeEngine()
        engine.setSeatLevelCalibration(record())
        try useContour(.calibrated, on: engine)
        XCTAssertNil(engine.seatLevelHiddenNote(outputLUFS: -23, wide: false))
        XCTAssertNotNil(engine.usableSeatOffsetDB)
        useTwoOutputs(engine)
        XCTAssertNil(engine.usableSeatOffsetDB)
        XCTAssertNil(engine.estimatedSeatLevelDB(outputLUFS: -23))
        XCTAssertFalse(engine.calibratedLevelSourceAvailable)
        XCTAssertEqual(engine.seatLevelHiddenNote(outputLUFS: -23, wide: false), AudioIOEngine.severalOutputsSeatLevelNote)
        XCTAssertTrue(try XCTUnwrap(engine.calibratedLevelFallbackNote).hasPrefix(AudioIOEngine.severalOutputsSeatLevelNote))
        XCTAssertNotNil(engine.seatLevelCalibration, "the calibration itself stays")
        engine.transport.setSpeakerRoutingConfiguration(nil)
        XCTAssertNotNil(engine.estimatedSeatLevelDB(outputLUFS: -23), "and holds again on the one output")
    }

    func testAMissingEstimateSaysWhy() throws {
        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: -10)
        let engine = try makeEngine()
        XCTAssertNil(engine.seatLevelHiddenNote(outputLUFS: nil, wide: true), "no calibration, nothing to say")
        engine.setSeatLevelCalibration(record())
        XCTAssertNil(engine.seatLevelHiddenNote(outputLUFS: nil, wide: false), "stereo is only waiting for its first window")
        XCTAssertNotNil(engine.seatLevelHiddenNote(outputLUFS: nil, wide: true))
        XCTAssertNil(engine.seatLevelHiddenNote(outputLUFS: -20, wide: true))
        volume.snapshots[41] = FakeVolumeController.device(level: 0.5, dB: nil)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertTrue(try XCTUnwrap(engine.seatLevelHiddenNote(outputLUFS: -20, wide: false)).contains("decibels"))
    }

    func testTheLevelStepRefusesSeveralOutputs() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, extraOutputs: [("other", "Other", 2, nil)])
        defer { rig.tearDown() }
        atLevelStep(rig)
        try importSensitivity(rig)
        let seat = SeatLevelSetupModel(model: rig.model)
        seat.reading = { 75 }
        seat.amplifierVolumeFixed = true
        XCTAssertEqual(seat.block, .noiseStopped)
        let uid = try XCTUnwrap(rig.engine.selectedOutputDevice?.uid)
        rig.engine.transport.setSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [uid, "other"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 0) }),
                    .init(lane: 1, name: "Right", endpoints: [uid, "other"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 1) })],
            crossoverHz: [2_000]))
        seat.refresh()
        XCTAssertEqual(seat.block, .severalOutputs)
        XCTAssertFalse(seat.store())
    }

    /// G13: the Level step's own controls, clicked.
    func testTheSeatLevelControlsWorkWhenClicked() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        atLevelStep(rig)
        try importSensitivity(rig)
        let seat = SeatLevelSetupModel(model: rig.model)
        var clock = 100.0
        seat.now = { clock }
        seat.reading = { 75 }
        let page = HostedPage(SystemSetupSeatLevelSection(seat: seat).frame(width: 700), size: CGSize(width: 760, height: 600))
        func controls() -> [NSView] { page.drawnControls + page.controls.map(\.view) }
        XCTAssertFalse(seat.amplifierVolumeFixed)
        page.click(controls()[2])
        XCTAssertTrue(seat.amplifierVolumeFixed)
        rig.model.toggleNoise()
        seat.refresh()
        clock += 5
        seat.refresh()
        page.settle()
        XCTAssertNil(seat.block)
        page.click(controls()[3])
        XCTAssertNotNil(rig.engine.seatLevelCalibration, seat.message ?? "stored")
        page.settle()
        page.click(controls()[4])
        XCTAssertNil(rig.engine.seatLevelCalibration, "Forget")
        rig.model.stopNoise()
    }

    /// G9
    func testTheMeterIsLabelledForWhatItReads() {
        XCTAssertEqual(SystemSetupMicrophoneStep.meterText(74.96, calibrated: true), "75.0 dB(C)")
        XCTAssertEqual(SystemSetupMicrophoneStep.meterText(-31.2, calibrated: false), "-31.2 dBFS")
    }

    // MARK: Storage

    func testCalibrationsPersistPerOutputAndOldRecordsDecode() throws {
        let name = testSuiteName("SeatLevelTests-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        volume.snapshots = [:]
        let engine = try makeEngine(store: UserDefaultsMasterVolumeStore(defaults: defaults))
        engine.setSeatLevelCalibration(record(deviceDB: 0))

        let relaunched = try makeEngine(store: UserDefaultsMasterVolumeStore(defaults: defaults))
        XCTAssertEqual(relaunched.seatLevelCalibration, record(deviceDB: 0))
        try relaunched.selectOutput(uid: "other")
        XCTAssertNil(relaunched.seatLevelCalibration)
        try relaunched.selectOutput(uid: "dac")
        relaunched.setSeatLevelCalibration(nil)
        XCTAssertNil(try makeEngine(store: UserDefaultsMasterVolumeStore(defaults: defaults)).seatLevelCalibration)

        let partial = try JSONDecoder().decode(SeatLevelCalibration.self, from: Data(#"{"splDB":75,"stimulusLUFS":-23,"deviceVolumeDB":0}"#.utf8))
        XCTAssertNil(partial.usableOffsetDB, "a record without the confirmations is never used")
        XCTAssertEqual(partial.offsetDB, 98)
    }

    /// The seat level is a render input, never a setting: it is not stored, and files from before S4 decode unchanged.
    func testTheRenderedSeatLevelIsNeverStored() throws {
        var contour = LoudnessContourConfiguration()
        contour.levelSource = .calibrated
        contour.calibratedSeatLevelDB = 80
        let data = try JSONEncoder().encode(contour)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("calibratedSeatLevelDB"))
        let decoded = try JSONDecoder().decode(LoudnessContourConfiguration.self, from: data)
        XCTAssertNil(decoded.calibratedSeatLevelDB)
        XCTAssertEqual(decoded.levelSource, .calibrated)
        XCTAssertEqual(decoded.renderedLevelSource, .systemVolume)
    }

    // MARK: Calibration files

    func testOnlyAnUnambiguousSensitivityLineIsRead() throws {
        typealias Parser = RoomCorrectionMicrophoneCalibrationParser
        for line in ["Sensitivity: -28.5 dBFS", "* sensitivity = -28.5 dBFS at 94 dB SPL", "\"Sensitivity -28.5dBFS\"", "# Sensitivity -28.5 dbfs"] {
            XCTAssertEqual(Parser.sensitivityDBFS(in: line), -28.5, line)
        }
        for line in ["\"Sens Factor =-1.25dB, SERNO: 7000000\"", "Sensitivity: 12.5 mV/Pa", "Sensitivity: -28.5 dB", "Sensitivity: 3 dBFS", "20 -28.5"] {
            XCTAssertNil(Parser.sensitivityDBFS(in: line), line)
        }
        let old = try JSONDecoder().decode(RoomCorrectionMicrophoneCalibration.self, from: Data(#"{"schemaVersion":1,"sourceName":"a.txt","points":[]}"#.utf8))
        XCTAssertNil(old.sensitivityDBFS)
    }

    // MARK: The Level step

    private func atLevelStep(_ rig: OfflineSetupRig) {
        rig.engine.seatLevel.isEnabled = true
        rig.chooseTwoPointOneThroughWizard()
        rig.model.selectMicrophone(uid: OfflineSetupRig.inputUID)
    }

    /// The production import path with a file that states the sensitivity.
    private func importSensitivity(_ rig: OfflineSetupRig) throws {
        _ = try rig.microphone.importMicrophoneCalibration(text: "Sensitivity: -26 dBFS\n20 0\n1000 0\n20000 0\n", sourceName: "mic.txt")
        XCTAssertEqual(rig.microphone.microphoneCalibration?.sensitivityDBFS, -26)
    }

    /// Idle playback, the production level session and generator settings: K comes from what the noise's loudness is.
    func testTheLevelStepStoresTheCalibrationAtEveryRate() throws {
        for rate in Self.rates {
            let rig = try OfflineSetupRig(rate: rate, seats: 1)
            defer { rig.tearDown() }
            atLevelStep(rig)
            let seat = SeatLevelSetupModel(model: rig.model)
            var clock = 100.0
            seat.now = { clock }
            seat.reading = { 75 }
            seat.refresh()
            XCTAssertEqual(seat.block, .notCalibrated)
            XCTAssertFalse(seat.store())
            try importSensitivity(rig)
            seat.refresh()
            XCTAssertEqual(seat.block, .amplifierNotConfirmed)
            seat.amplifierVolumeFixed = true
            XCTAssertEqual(seat.block, .noiseStopped)
            rig.model.toggleNoise()
            XCTAssertTrue(rig.model.noiseIsPlaying, rig.model.message ?? "")
            seat.refresh()
            XCTAssertEqual(seat.block, .settling)
            clock += SeatLevelSetupModel.settleSeconds
            XCTAssertTrue(seat.store(), seat.message ?? "")
            rig.model.stopNoise()

            let stored = try XCTUnwrap(rig.engine.seatLevelCalibration)
            XCTAssertEqual(stored.absoluteSource, .calibrationFile)
            XCTAssertEqual(stored.microphoneUID, OfflineSetupRig.inputUID)
            // Two full-range lanes of uncorrelated pink at the level's RMS: loudness is near level + 3 dB, less the K-weighting.
            XCTAssertEqual(stored.stimulusLUFS, rig.model.level.levelDB + 3, accuracy: 3, "at \(rate)")
            XCTAssertEqual(try XCTUnwrap(rig.engine.estimatedSeatLevelDB(outputLUFS: stored.stimulusLUFS)), 75, accuracy: 0.1)

            seat.amplifierVolumeFixed = false
            XCTAssertNil(rig.engine.estimatedSeatLevelDB(outputLUFS: -20), "withdrawing the confirmation hides it")
            seat.forget()
            XCTAssertNil(rig.engine.seatLevelCalibration)
        }
    }

    func testChangingAnythingSettlesAgainAndTheBassChannelIsRefused() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1, secondMicrophone: true)
        defer { rig.tearDown() }
        atLevelStep(rig)
        try importSensitivity(rig)
        let seat = SeatLevelSetupModel(model: rig.model)
        var clock = 0.0
        seat.now = { clock }
        seat.reading = { 75 }
        seat.amplifierVolumeFixed = true
        rig.model.toggleNoise()
        seat.refresh()
        clock += 5
        seat.refresh()
        XCTAssertNil(seat.block)
        rig.model.raiseLevel()
        seat.refresh()
        XCTAssertEqual(seat.block, .settling, "a new level starts the wait again")
        clock += 5
        seat.refresh()
        XCTAssertNil(seat.block)
        rig.model.stopNoise()
        rig.model.selectMicrophone(uid: OfflineSetupRig.secondInputUID)
        seat.refresh()
        XCTAssertEqual(seat.block, .notCalibrated, "a calibration belongs to one microphone")
    }

    /// E23 (G134): the output loudness is asked for only while the window can be seen, and the reading settles again when
    /// it returns, so a figure from a short window that has just restarted is never stored.
    func testTheDemandIsReleasedWhileHiddenAndTheReadingSettlesAgain() throws {
        let visibility = HiddenWindow()
        ProductionMeterHub.resetForTesting(visibility: visibility)
        defer { ProductionMeterHub.resetForTesting() }
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        atLevelStep(rig)
        try importSensitivity(rig)
        let ledger = ProductionMetersView.analysisDemandLedger(for: rig.engine)
        let mask = UInt32(N60_ANALYSIS_DEMAND_STEREO) | ProductionAnalysisDemand.loudness
        let seat = SeatLevelSetupModel(model: rig.model)
        var clock = 100.0
        seat.now = { clock }
        seat.reading = { 75 }
        seat.amplifierVolumeFixed = true
        rig.model.toggleNoise()
        defer { rig.model.stopNoise() }
        seat.begin()
        XCTAssertEqual(ledger.effective, mask)
        clock += 5
        seat.refresh()
        XCTAssertNil(seat.block)

        visibility.metersAreVisible = false
        seat.refresh()
        XCTAssertEqual(ledger.effective, 0)
        clock += 60
        visibility.metersAreVisible = true
        seat.refresh()
        XCTAssertEqual(ledger.effective, mask)
        XCTAssertEqual(seat.block, .settling)
        XCTAssertFalse(seat.store())
        clock += SeatLevelSetupModel.settleSeconds
        seat.refresh()
        XCTAssertNil(seat.block)

        visibility.metersAreVisible = false
        seat.refresh()
        seat.end()
        XCTAssertEqual(ledger.effective, 0)
        visibility.metersAreVisible = true
        seat.refresh()
        XCTAssertEqual(ledger.effective, 0, "after the page has gone nothing is acquired again")
    }

    // MARK: Pages

    func testTheControlsFitTheWindowAndShowOnlyWithTheFlag() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        atLevelStep(rig)
        rig.engine.setSeatLevelCalibration(record(deviceDB: 0))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000), CGSize(width: 620, height: 800)] {
            // The size SwiftUI takes when offered the window: wider than the offer means something does not reflow.
            let taken = NSHostingController(rootView: SystemSetupMicrophoneStep(model: rig.model)).sizeThatFits(in: size)
            XCTAssertLessThanOrEqual(taken.width, size.width + 1, "the Level step at \(size.width)")
            let section = NSHostingController(rootView: SystemSetupSeatLevelSection(model: rig.model)).sizeThatFits(in: size)
            XCTAssertLessThanOrEqual(section.width, size.width + 1, "the seat level rows at \(size.width)")
        }
        try useContour(.calibrated, on: rig.engine)
        for width in [1_280.0 - 220, 1_920.0 - 220] {
            let page = HostedPage(ProductionDynamicsView(engine: rig.engine, initialModule: .loudnessContour), size: CGSize(width: width, height: 800))
            XCTAssertTrue(page.has("Calibrated Level", kind: .segmented))
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, width + 1, "\(control.label) at \(width)")
            }
        }
        func stepHeight() -> CGFloat {
            NSHostingController(rootView: SystemSetupMicrophoneStep(model: rig.model)).sizeThatFits(in: CGSize(width: 1_060, height: 4_000)).height
        }
        let withSection = stepHeight()
        rig.engine.seatLevel.isEnabled = false
        XCTAssertLessThan(stepHeight(), withSection - 100, "the section is gone with the flag off")
        let page = HostedPage(ProductionDynamicsView(engine: rig.engine, initialModule: .loudnessContour), size: CGSize(width: 1_060, height: 800))
        XCTAssertFalse(page.has("Calibrated Level", kind: .segmented))
    }

    func testTheLoudnessCardRowAppearsOnlyWithAnEstimate() {
        func card(_ level: Double?) -> CGFloat {
            var snapshot = ProductionAnalysisSnapshot()
            snapshot.loudnessOutput = LoudnessReadout(isGapped: false, measuredSeconds: 10)
            return HostedPage(ProductionLoudnessCard(
                snapshot: snapshot, source: .output, truePeak: TruePeakMaxHold(), isRunning: true, unavailableReason: nil,
                seatLevelDB: level, onSource: { _ in }, onReset: {}).frame(width: 700)).hosting.fittingSize.height
        }
        XCTAssertGreaterThan(card(72), card(nil))
    }
}

@MainActor
private final class HiddenWindow: MeterVisibilityProviding {
    var metersAreVisible = true
}
