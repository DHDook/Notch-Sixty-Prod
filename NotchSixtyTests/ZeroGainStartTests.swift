import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 G165: software volume 0, mute and a full balance are settings, not errors. Each used to end a start (or a live change)
/// with "gain out of range", because the stereo eligibility check, the lane guard and the balance product all refused a zero
/// gain. The engine runs a hardware-free session here: its own setters publish through production code, and the test renders
/// the session's graph block by block. Eight standard rates.
@MainActor
final class ZeroGainStartTests: XCTestCase {
    private static let rates = EQRenderHarness.rates
    private nonisolated static let amplitude: Float = 0.25

    /// An output with no volume control of its own, so the app's volume and mute are gains in the graph.
    private final class NoDeviceVolume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(capabilities: .softwareOnly, level: nil, muted: nil)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    private var sessions: [CoreAudioTransportSession] = []

    override func tearDown() async throws {
        sessions.forEach { $0.stop(fadeOut: false) }
        sessions.removeAll()
    }

    private func makeEngine(rate: Double) throws -> AudioIOEngine {
        let device = AudioOutputDevice(
            deviceID: 9_465, uid: "zero-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(
            deviceCatalog: OfflineOutputCatalog(devices: [device]), masterVolumeController: NoDeviceVolume(), masterVolumeStore: nil)
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "zero-out")
        return engine
    }

    /// The graph half of a stereo start: the engine's start graph published to its session, which throws exactly as a start does.
    private func start(_ engine: AudioIOEngine, rate: Double) throws -> Player {
        let session = try CoreAudioTransportSession(
            testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: rate)
        sessions.append(session)
        session.markIOStartedForTesting()
        try session.publishDSPGraph(try engine.stereoTransportStartGraphStorage(sampleRate: rate))
        try engine.installTestingStereoSession(session)
        return Player(host: try XCTUnwrap(session.unifiedGraphHostForTesting), rate: rate)
    }

    /// Plays a continuing 1 kHz tone, the same on both sides, and measures it.
    private final class Player {
        let host: UnifiedGraphHost
        let rate: Double
        private var position = 0
        private var last: [Float] = [0, 0]

        init(host: UnifiedGraphHost, rate: Double) {
            self.host = host
            self.rate = rate
        }

        struct Reading {
            /// Peak and largest sample-to-sample step per side, the step from the block before included.
            var peak: [Float] = [0, 0]
            var step: [Float] = [0, 0]
            var finite = true
        }

        func play(_ seconds: Double) throws -> Reading {
            XCTAssertTrue(host.waitForDeferredBuilds())
            var reading = Reading()
            for _ in 0..<(Int(rate * seconds) / 512 + 1) {
                let tone = (0..<512).map { amplitude * Float(sin(2 * Double.pi * 1_000 * Double(position + $0) / rate)) }
                let out = try host.processOffline(input: [tone, tone], frames: 512)
                for side in 0..<2 {
                    for value in out[side] {
                        reading.finite = reading.finite && value.isFinite
                        reading.peak[side] = max(reading.peak[side], abs(value))
                        reading.step[side] = max(reading.step[side], abs(value - last[side]))
                        last[side] = value
                    }
                }
                position += 512
            }
            return reading
        }
    }

    /// The most a 1 kHz tone at `gain` moves in one sample, plus what the 5 ms gain ramp adds.
    private func smooth(_ gain: Float, _ rate: Double) -> Float {
        let level = amplitudeAt(gain)
        return level * Float(2 * Double.pi * 1_000 / rate + 1 / (0.005 * rate)) * 1.02 + 1e-6
    }

    private func amplitudeAt(_ gain: Float) -> Float { Self.amplitude * gain }

    private func assertLevel(_ reading: Player.Reading, _ left: Float, _ right: Float, _ what: String) {
        XCTAssertTrue(reading.finite, what)
        for (side, gain) in [left, right].enumerated() {
            if gain == 0 {
                XCTAssertEqual(reading.peak[side], 0, "exact silence on side \(side), \(what)")
            } else {
                XCTAssertEqual(reading.peak[side], amplitudeAt(gain), accuracy: amplitudeAt(gain) * 0.01, "side \(side), \(what)")
            }
        }
    }

    // MARK: Volume 0 and mute

    func testAStereoStartAtVolumeZeroOrMutedIsSilentAndComesUpSmoothlyAtEveryRate() throws {
        for rate in Self.rates {
            for muted in [false, true] {
                let what = "\(muted ? "muted" : "volume 0") at \(rate)"
                let engine = try makeEngine(rate: rate)
                try engine.setMasterVolumeLevel(muted ? 0.7 : 0)
                if muted { try engine.setMasterMuted(true) }
                XCTAssertEqual(engine.currentMasterSoftwareGain, 0)
                let player = try start(engine, rate: rate)
                assertLevel(try player.play(0.05), 0, 0, what)

                if muted { try engine.setMasterMuted(false) } else { try engine.setMasterVolumeLevel(0.7) }
                let gain = engine.currentMasterSoftwareGain
                XCTAssertGreaterThan(gain, 0.05)
                let rising = try player.play(0.03)
                XCTAssertLessThanOrEqual(rising.step.max()!, smooth(gain, rate), "no jump, \(what)")
                XCTAssertLessThanOrEqual(rising.peak.max()!, amplitudeAt(gain) * 1.01, "no overshoot, \(what)")
                assertLevel(try player.play(0.05), gain, gain, what)
            }
        }
    }

    func testLiveVolumeZeroAndMuteReachSilenceAndComeBackSmoothlyAtEveryRate() throws {
        for rate in Self.rates {
            let engine = try makeEngine(rate: rate)
            try engine.setMasterVolumeLevel(0.7)
            let gain = engine.currentMasterSoftwareGain
            let player = try start(engine, rate: rate)
            _ = try player.play(0.03)
            let changes: [(String, () throws -> Void, () throws -> Void)] = [
                ("volume", { try engine.setMasterVolumeLevel(0) }, { try engine.setMasterVolumeLevel(0.7) }),
                ("mute", { try engine.setMasterMuted(true) }, { try engine.setMasterMuted(false) }),
                ("volume key", { engine.applySoftwareVolumeKey(level: 0) }, { engine.applySoftwareVolumeKey(level: 0.7) }),
            ]
            for (name, off, on) in changes {
                let what = "\(name) at \(rate)"
                try off()
                XCTAssertNil(engine.lastErrorDescription, what)
                XCTAssertLessThanOrEqual(try player.play(0.03).step.max()!, smooth(gain, rate), "down, \(what)")
                assertLevel(try player.play(0.05), 0, 0, what)
                try on()
                XCTAssertLessThanOrEqual(try player.play(0.03).step.max()!, smooth(gain, rate), "up, \(what)")
                assertLevel(try player.play(0.05), gain, gain, what)
            }
        }
    }

    /// Bypass and reference audition carry the volume alone (no balance, no output gain).
    func testBypassAndReferenceStartAtVolumeZeroAtEveryRate() throws {
        for rate in Self.rates {
            for reference in [false, true] {
                let what = "\(reference ? "reference" : "bypass") at \(rate)"
                let engine = try makeEngine(rate: rate)
                var playback = PlaybackControlConfiguration(balance: -1)
                playback.globalBypassed = !reference
                if reference { playback.auditionMode = .reference }
                try engine.replacePlaybackControlConfiguration(playback)
                try engine.setMasterVolumeLevel(0)
                let player = try start(engine, rate: rate)
                assertLevel(try player.play(0.05), 0, 0, what)
                try engine.setMasterVolumeLevel(0.7)
                _ = try player.play(0.03)
                let gain = engine.currentMasterSoftwareGain
                let reading = try player.play(0.05)
                XCTAssertEqual(reading.peak[0], amplitudeAt(gain), accuracy: amplitudeAt(gain) * 0.01, what)
            }
        }
    }

    // MARK: Full balance

    func testFullBalancePlaysOneSideAloneAtStartAndLiveAtEveryRate() throws {
        for rate in Self.rates {
            for balance in [-1.0, 1.0] {
                let what = "balance \(balance) at \(rate)"
                let gains = PlaybackControlConfiguration(balance: balance).balanceLinearGains
                XCTAssertEqual(min(gains.left, gains.right), 0, what)
                let engine = try makeEngine(rate: rate)
                try engine.setMasterVolumeLevel(1)
                try engine.replacePlaybackControlConfiguration(PlaybackControlConfiguration(balance: balance))
                let player = try start(engine, rate: rate)
                assertLevel(try player.play(0.05), Float(gains.left), Float(gains.right), what)

                try engine.replacePlaybackControlConfiguration(PlaybackControlConfiguration(balance: 0))
                XCTAssertLessThanOrEqual(try player.play(0.03).step.max()!, smooth(1, rate), what)
                assertLevel(try player.play(0.05), 1, 1, what)
                try engine.replacePlaybackControlConfiguration(PlaybackControlConfiguration(balance: balance))
                XCTAssertLessThanOrEqual(try player.play(0.03).step.max()!, smooth(1, rate), what)
                assertLevel(try player.play(0.05), Float(gains.left), Float(gains.right), what)
            }
        }
    }

    /// N-channel and Virtual Speakers carry the volume after the graph and the balance inside it. The balance goes onto the
    /// left and right output gains, which are negative for a speaker with inverted polarity: any off-centre balance was refused there.
    func testFullBalanceAndVolumeZeroBuildOnWideAndVirtualSpeakerGraphsAtEveryRate() throws {
        for rate in Self.rates {
            for balance in [-1.0, -0.4, 1.0] {
                let engine = try makeEngine(rate: rate)
                try engine.setMasterVolumeLevel(0)
                try engine.replacePlaybackControlConfiguration(PlaybackControlConfiguration(balance: balance))
                let gains = PlaybackControlConfiguration(balance: balance).balanceLinearGains
                let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
                let left = try XCTUnwrap(shape.frontLeft), right = try XCTUnwrap(shape.frontRight)

                for inverted in [false, true] {
                    let what = "5.1, balance \(balance), inverted \(inverted), at \(rate)"
                    var configuration = UnifiedGraphTranslator.multichannelConfiguration(sampleRate: rate, programChannels: 6)
                    configuration.orderPolicy = .canonical
                    configuration.lanes[left].polarityInverted = inverted
                    configuration.programDSP = try engine.makeUnifiedProgramDSP(sampleRate: rate, shape: shape, virtualSpeakers: false)
                    let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
                    let input = [[Float]](repeating: [Float](repeating: 0.25, count: 512), count: 6)
                    let out = try (0..<8).map { _ in try host.processOffline(input: input, frames: 512) }.last!
                    XCTAssertEqual(out[left][511], 0.25 * Float(gains.left) * (inverted ? -1 : 1), accuracy: 1e-4, what)
                    XCTAssertEqual(out[right][511], 0.25 * Float(gains.right), accuracy: 1e-4, what)
                }

                var profile = HeadphoneDeviceProfileConfiguration()
                profile.programLayout = .fiveOne
                let base = try UnifiedGraphTranslator.binauralBaseSpec(
                    asset: BinauralProfileAsset.validationStereo(sampleRate: rate), layout: .fiveOne, profile: profile,
                    outputChannels: 2, sampleRate: rate, headTracking: false, programGain: 1).get()
                let program = try engine.makeUnifiedProgramDSP(sampleRate: rate, shape: shape, virtualSpeakers: true)
                let spec = try UnifiedGraphTranslator.binauralApplyProgram(base: base, programDSP: program, programGain: 1).get()
                let host = try UnifiedGraphHost(spec: spec)
                let input = (0..<6).map { lane in [Float](repeating: lane == left || lane == right ? 0.1 : 0, count: 512) }
                let ears = try (0..<8).map { _ in try host.processOffline(input: input, frames: 512) }.last!
                let what = "Virtual Speakers, balance \(balance), at \(rate)"
                XCTAssertTrue(ears.allSatisfy { $0.allSatisfy(\.isFinite) }, what)
                XCTAssertEqual(ears[0].allSatisfy { $0 == 0 }, gains.left == 0, "left ear, \(what)")
                XCTAssertEqual(ears[1].allSatisfy { $0 == 0 }, gains.right == 0, "right ear, \(what)")
            }
        }
    }

    // MARK: Everything that takes a log of the volume

    /// The pause gate's threshold moves with the volume in dB. At 0, and at low volumes whose shifted threshold fell under the
    /// stage's -120 dBFS floor, the start was refused as well; the threshold now rests on that floor.
    func testThePauseGateStartsAtZeroAndVeryLowVolumesAtEveryRate() throws {
        for rate in Self.rates {
            let engine = try makeEngine(rate: rate)
            var dynamics = DynamicsConfiguration()
            dynamics.pauseGate.enabled = true
            try engine.replaceDynamicsConfiguration(dynamics)
            func threshold(_ gain: Float) throws -> Float {
                var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
                snapshot.masterGainLinear = gain
                let configuration = try UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: rate).get()
                return try XCTUnwrap(configuration.stereoStages.pauseGate)[0]
            }
            let set = try threshold(1)
            XCTAssertEqual(try threshold(0), -120)
            XCTAssertEqual(try threshold(1e-6), -120)
            for gain: Float in [0.9, 0.5, 0.1] where set + 20 * log10f(gain) >= -120 {
                XCTAssertEqual(try threshold(gain), set + 20 * log10f(gain), "unchanged where it was accepted, \(gain) at \(rate)")
            }

            try engine.setMasterVolumeLevel(0)
            let player = try start(engine, rate: rate)
            assertLevel(try player.play(0.05), 0, 0, "pause gate at \(rate)")
            try engine.setMasterVolumeLevel(0.7)
            _ = try player.play(0.1)
            let gain = engine.currentMasterSoftwareGain
            assertLevel(try player.play(0.1), gain, gain, "pause gate back at \(rate)")
        }
    }

    /// Loudness contour (System Volume, Integrated and Calibrated Level), leveler, limiter, gain rider and automatic headroom at volume 0: finite, silent,
    /// and playing once the volume is back.
    func testLoudnessAndProtectionStayFiniteAtVolumeZeroAtEveryRate() throws {
        for rate in Self.rates {
            for source in [LoudnessLevelSource.systemVolume, .integrated, .calibrated] {
                let what = "\(source), at \(rate)"
                let engine = try makeEngine(rate: rate)
                var dynamics = DynamicsConfiguration()
                dynamics.loudnessContour.enabled = true
                dynamics.loudnessContour.levelSource = source
                dynamics.dialogueRelativeLeveler.enabled = true
                dynamics.limiter.enabled = true
                dynamics.gainRider.enabled = true
                dynamics.automaticHeadroom.enabled = true
                if source == .calibrated {
                    engine.seatLevel.isEnabled = true
                    engine.setSeatLevelCalibration(SeatLevelCalibration(
                        splDB: 75, stimulusLUFS: -23, deviceVolumeDB: 0, microphoneUID: "mic", microphoneName: "Mic",
                        absoluteSource: .acousticCalibrator, amplifierVolumeFixed: true, date: Date(timeIntervalSince1970: 1_800_000_000)))
                }
                try engine.replaceDynamicsConfiguration(dynamics)
                try engine.setMasterVolumeLevel(0)
                let player = try start(engine, rate: rate)
                assertLevel(try player.play(0.1), 0, 0, what)
                XCTAssertTrue(player.host.spec.stages.allSatisfy { $0.params.allSatisfy(\.isFinite) }, what)
                try engine.setMasterVolumeLevel(0.7)
                let back = try player.play(0.2)
                XCTAssertTrue(back.finite, what)
                XCTAssertGreaterThan(back.peak.min()!, amplitudeAt(engine.currentMasterSoftwareGain) * 0.1, what)
                XCTAssertLessThan(back.peak.max()!, 1, what)
            }
        }
    }

    /// The Signal path page and the headroom model read a zero gain as a silent lane, not as a -600 dB peak.
    func testHeadroomAndSignalPathReadASilentLaneAtVolumeZero() throws {
        for rate in Self.rates {
            let engine = try makeEngine(rate: rate)
            try engine.setMasterVolumeLevel(0)
            let spec = try start(engine, rate: rate).host.spec
            for lane in HeadroomModel(spec: spec, laneCount: 2, strict: true, trimsDB: [:]).analyse() {
                XCTAssertEqual(lane.peakGainDB, -200)
                XCTAssertEqual(lane.neededDB, 0)
                XCTAssertTrue(lane.isComplete)
            }
            let output = try XCTUnwrap(try SignalPathModel.build(spec: spec, lane: 0, outputFormat: nil).rows.last)
            XCTAssertNil(output.cumulativeHeadroomDB, "a silent lane has no headroom figure")
        }
    }

    /// Quiet Zone injects after the volume: with an authorised injection a lane at volume 0 is not silent, and its peak is the injection's.
    func testHeadroomStillCountsAnAuthorisedInjectionAtVolumeZero() throws {
        for rate in Self.rates {
            let engine = try makeEngine(rate: rate)
            try engine.setMasterVolumeLevel(0)
            let spec = try start(engine, rate: rate).host.spec
            for authorised: Float in [0, 1] {
                var injected = spec
                injected.stages.append(UnifiedGraphStageSpec(
                    kind: N60_STAGE_ANC_INJECT.rawValue, stageId: 990, laneA: 0, params: [2, authorised, -6]))
                let lanes = HeadroomModel(spec: injected, laneCount: 2, strict: true, trimsDB: [:]).analyse()
                XCTAssertEqual(lanes[0].isSilent, authorised == 0)
                if authorised == 1 { XCTAssertEqual(lanes[0].peakGainDB, -6, accuracy: 0.01) }
                XCTAssertTrue(lanes[1].isSilent)
            }
        }
    }

    /// A silent output has no need to measure, so Apply keeps the trim it has for when the sound comes back.
    func testApplyKeepsTheTrimOfASilentOutput() throws {
        for rate in Self.rates {
            let engine = try makeEngine(rate: rate)
            try engine.setMasterVolumeLevel(1)
            try engine.replacePlaybackControlConfiguration(PlaybackControlConfiguration(balance: -1))
            let spec = try start(engine, rate: rate).host.spec
            var settings = OutputProtectionSettings()
            for index in 0..<2 {
                var lane = settings.lane(index)
                lane.trimDB = -4
                settings.set(lane, at: index)
            }
            let results = HeadroomModel(spec: spec, laneCount: 2, strict: true, trimsDB: [:]).analyse()
            XCTAssertEqual(results.map(\.isSilent), [false, true])
            let applied = HeadroomAssistant.applying(results, to: settings)
            XCTAssertEqual(applied.lane(1).trimDB, -4)
            XCTAssertEqual(applied.lane(0).trimDB, results[0].appliedTrimDB)
        }
    }

    /// The room-treatment gain budget is the centred chain's whatever the balance is: a silent side earns nothing extra.
    func testTheRoomTreatmentBudgetIgnoresTheBalanceAtEveryRate() async throws {
        for rate in Self.rates {
            let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
            let left = try XCTUnwrap(shape.frontLeft), right = try XCTUnwrap(shape.frontRight)
            func limits(_ balance: Double) async throws -> [Double] {
                let engine = try makeEngine(rate: rate)
                try engine.replacePlaybackControlConfiguration(PlaybackControlConfiguration(balance: balance))
                var configuration = UnifiedGraphTranslator.multichannelConfiguration(sampleRate: rate, programChannels: 6)
                configuration.orderPolicy = .canonical
                configuration.programDSP = try engine.makeUnifiedProgramDSP(sampleRate: rate, shape: shape, virtualSpeakers: false)
                let request = MIMOTreatmentRequest(
                    sampleRate: rate, sources: [MIMOTreatmentSourceSpec(), MIMOTreatmentSourceSpec()],
                    seats: [MIMOTreatmentSeatSpec()], plants: [[nil], [nil]])
                return try await MIMOGraphHeadroom.budgetedRequest(
                    request, configuration: configuration, sourceLanes: [left, right]).sources.map(\.gainLimitDB)
            }
            let centred = try await limits(0)
            XCTAssertLessThan(centred[0], 9, "the budget, not the source's own limit, rules here")
            for balance in [-1.0, 0.6, 1] {
                let moved = try await limits(balance)
                XCTAssertEqual(moved, centred, "balance \(balance) at \(rate)")
            }
        }
    }

    // MARK: What stays refused

    func testZeroStaysRefusedForInputHeadroomAndOutputGainAndBadValuesEverywhere() {
        typealias Gain = WritableKeyPath<N60DSPGraphSnapshot, Float>
        func reason(_ gain: Gain, _ value: Float, rate: Double) -> UnifiedGraphFallbackReason? {
            var snapshot = N60DSPGraphSnapshotMakeUnity(rate)
            snapshot[keyPath: gain] = value
            if case .failure(let r) = UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: rate) { return r }
            return nil
        }
        let setup: [Gain] = [\.inputGainLinear, \.headroomGainLinear, \.outputGainLinear]
        let level: [Gain] = [\.masterGainLinear, \.balanceGainLeftLinear, \.balanceGainRightLinear]
        for rate in Self.rates {
            for gain in setup { XCTAssertEqual(reason(gain, 0, rate: rate), .snapshotGain) }
            for gain in level { XCTAssertNil(reason(gain, 0, rate: rate)) }
            for gain in setup + level {
                for value: Float in [-0.5, .nan, .infinity, -.infinity, 10_001] {
                    XCTAssertEqual(reason(gain, value, rate: rate), .snapshotGain, "\(value)")
                }
            }
        }
        for value: Float in [-0.5, .nan, .infinity, 10_001] {
            XCTAssertThrowsError(try UnifiedGraphConfiguration(sampleRate: 48_000, lanes: [UnifiedGraphLane(outputGain: value)]).makeSpec())
        }
        XCTAssertThrowsError(try UnifiedGraphConfiguration(sampleRate: 48_000, lanes: [UnifiedGraphLane(preGain: 0)]).makeSpec())
    }

    /// Non-zero gains translate to the same numbers as before, bit for bit.
    func testNonZeroGainsTranslateUnchanged() throws {
        for rate in Self.rates {
            for (master, left, right) in [(Float(1), Float(1), Float(1)), (0.001, 0.8, 1), (0.37, 1, 1e-4)] {
                var snapshot = N60DSPGraphSnapshotMakeUnity(rate)
                snapshot.outputGainLinear = 0.9
                snapshot.masterGainLinear = master
                snapshot.balanceGainLeftLinear = left
                snapshot.balanceGainRightLinear = right
                let spec = try UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: rate).get().makeSpec()
                let gains = (0..<2).map { lane in spec.stages.first { $0.stageId == N60_LSTAGE_OUTPUT_GAIN + UInt32(lane) }?.params.first }
                XCTAssertEqual(gains, [0.9 * master * left, 0.9 * master * right])
            }
        }
    }
}
