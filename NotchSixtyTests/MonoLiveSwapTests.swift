import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 S27 part 3 (G161, G162): the Mono switch through production wiring while audio renders. An engine with a hardware-free
/// stereo session publishes Mono on, Mono off and the release of the parked IMAGE stage, and another thread renders the
/// session's graph the whole time, as the output callback does. Where each swap lands is up to the scheduler; the bounds below
/// hold for every sample rendered, wherever that is. Eight standard rates.
@MainActor
final class MonoLiveSwapTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private var sessions: [CoreAudioTransportSession] = []
    private var binauralSessions: [CoreAudioBinauralHeadphoneTransportSession] = []
    private var renderers: [LiveRenderer] = []
    private var savedDelay: Duration = .milliseconds(500)

    override func setUp() async throws {
        savedDelay = AudioIOEngine.monoStageReleaseDelay
        AudioIOEngine.monoStageReleaseDelay = .seconds(600)  // each test releases the stage itself, once the glide has rendered
    }

    override func tearDown() async throws {
        renderers.forEach { $0.stop() }
        renderers.removeAll()
        sessions.forEach { $0.stop(fadeOut: false) }
        sessions.removeAll()
        binauralSessions.forEach { $0.stop(fadeOut: false) }
        binauralSessions.removeAll()
        AudioIOEngine.monoStageReleaseDelay = savedDelay
    }

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_461, uid: "mono-live-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    private func engine(rate: Double) throws -> (AudioIOEngine, UnifiedGraphHost) {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "mono-live-out")
        let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
        sessions.append(session)
        XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)), "\(rate)")
        session.markIOStartedForTesting()
        engine.transport.setSession(session)
        return (engine, try XCTUnwrap(session.unifiedGraphHostForTesting))
    }

    /// The Virtual Speakers session over a real bridge and graph. Its responses pass each channel to its own ear unchanged, so
    /// the output equals the input and the same bounds apply.
    private func binauralEngine(rate: Double) throws -> (AudioIOEngine, UnifiedGraphHost) {
        let taps = 4
        var responses = [Float](repeating: 0, count: 2 * 2 * taps)
        responses[0] = 1
        responses[3 * taps] = 1
        let base = try UnifiedGraphTranslator.layoutSpec(
            layoutIdentifier: UInt32(N60_LAYOUT_STEREO.rawValue), sampleRate: rate,
            binaural: UnifiedGraphTranslator.BinauralProfile(
                taps: UInt32(taps), orientations: 1, yawStartDeg: 0, yawStepDeg: 0, wrap: 0, equalEarChannel: -1, responses: responses),
            protection: false)
        let spec = try UnifiedGraphTranslator.binauralApplyProgram(base: base, programDSP: nil, programGain: 1).get()
        let layout = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo)
        var descriptor = N60BinauralProfileDescriptor()
        descriptor.sampleRate = rate
        descriptor.programLayout = layout
        descriptor.kind = N60BinauralProfileKindHRTF
        descriptor.lfeMode = N60BinauralLFEModeEqualEar
        descriptor.tapCount = UInt32(taps)
        descriptor.sources.0 = N60BinauralDefaultPositionForRole(layout.channels.0)
        descriptor.sources.1 = N60BinauralDefaultPositionForRole(layout.channels.1)
        let channels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(N60ProgramInputMapCompile(channels, 2, layout, &inputMap))
        let silence = [Float](repeating: 0, count: 2 * taps)
        let bridge = try XCTUnwrap(N60BinauralHeadphoneBridgeCreate(
            65_536, inputMap, descriptor, silence, silence, N60HeadphoneDSPSnapshotMakeUnity(rate),
            N60ProtectionSnapshotMakeBypassed(rate), 1, 1, 1))
        let host = try CoreAudioBinauralHeadphoneTransportSession.makeUnifiedGraph(
            spec: spec, bridge: bridge, sampleRate: rate, laneCount: 2, outputBufferFrames: 512).get()
        let session = CoreAudioBinauralHeadphoneTransportSession(
            testingSelectedOutput: device(rate: rate), programLayout: .stereo, bridge: bridge, graph: host, baseSpec: base)
        binauralSessions.append(session)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "mono-live-out")
        engine.transport.setBinauralHeadphoneSession(session)
        return (engine, host)
    }

    private func hasImage(_ host: UnifiedGraphHost) -> Bool {
        host.spec.stages.contains { $0.kind == N60_STAGE_IMAGE.rawValue }
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(condition(), "timed out: \(what)")
    }

    private func rebuilds(_ graph: OpaquePointer) -> UInt64 {
        var status = n60_rebuild_status()
        status.structSize = UInt32(MemoryLayout<n60_rebuild_status>.size)
        XCTAssertEqual(n60_graph_get_rebuild_status(graph, &status), N60_STATUS_OK)
        return status.completed
    }

    /// Runs Mono on, off and release under a render thread. Returns the largest |output - input| over the whole sequence and
    /// over the release alone (from after the glide has parked to 100 ms after the swap).
    private func sequence(rate: Double, sameProgramme: Bool, binaural: Bool = false) async throws -> (all: Float, release: Float) {
        let (engine, host) = binaural ? try binauralEngine(rate: rate) : try engine(rate: rate)
        let graph = OpaquePointer(try XCTUnwrap(host.rawGraph))
        let renderer = LiveRenderer(graph: graph, rate: rate, sameProgramme: sameProgramme)
        renderers.append(renderer)
        renderer.start()
        let tenth = Int(rate * 0.1)
        func render(_ frames: Int, _ what: String) async throws {
            let target = renderer.framesRendered + frames
            try await wait("\(what) at \(rate)") { renderer.framesRendered >= target }
        }
        try await render(tenth, "settling")
        _ = renderer.takeWorst()

        var completed = rebuilds(graph)
        try engine.setMonoOutput(true)
        try await wait("Mono on at \(rate)") { hasImage(host) && rebuilds(graph) > completed }
        try await render(tenth, "Mono on")
        try engine.setMonoOutput(false)
        try await render(tenth, "the glide back")
        XCTAssertTrue(hasImage(host), "held while the glide runs at \(rate)")
        let before = renderer.takeWorst()

        completed = rebuilds(graph)
        AudioIOEngine.monoStageReleaseDelay = .zero
        engine.scheduleMonoStageRelease(for: engine.playbackControlConfiguration)
        try await wait("the release at \(rate)") { !hasImage(host) && rebuilds(graph) > completed }
        AudioIOEngine.monoStageReleaseDelay = .seconds(600)  // read when the release task starts, so restored only now
        try await render(tenth, "after the release")
        XCTAssertFalse(engine.playbackControlConfiguration.monoStageHeld)
        XCTAssertEqual(rebuilds(graph), completed + 1, "one swap for the release at \(rate)")
        let release = renderer.takeWorst()
        renderer.stop()
        XCTAssertNil(renderer.failure, "\(rate)")
        return (max(before, release), release)
    }

    func testReleasingTheParkedStageWhileAudioRendersNeverMovesASample() async throws {
        for rate in Self.rates {
            let worst = try await sequence(rate: rate, sameProgramme: false).release
            XCTAssertLessThan(worst, 1e-6, "stereo passes untouched across the live swap at \(rate)")
        }
    }

    /// Left equals right, so the mono sum equals the input and nothing in the sequence may change the level. An equal-power
    /// rebuild fade would swell by 3 dB as Mono goes on and again at the release (G162).
    func testMonoOnOffAndReleaseNeverSwellACentredProgramme() async throws {
        for rate in Self.rates {
            let worst = try await sequence(rate: rate, sameProgramme: true).all
            XCTAssertLessThan(worst, 1e-4, "no swell at \(rate)")
        }
    }

    func testVirtualSpeakersUseTheLinearFadeForMonoToo() async throws {
        for rate in Self.rates {
            let worst = try await sequence(rate: rate, sameProgramme: true, binaural: true).all
            XCTAssertLessThan(worst, 1e-4, "no swell at \(rate)")
        }
    }

    // MARK: E38 S27 part 4 (G163): every other stage edit

    /// A Dynamics or playback edit that puts a stage in or takes it out. The settings leave a -8 dBFS centred tone alone (or
    /// change its level steadily), so anything outside the two settled levels comes from the swap.
    @MainActor private struct StageEdit {
        let name: String
        let apply: @MainActor (AudioIOEngine, Bool) throws -> Void

        static func dynamics(_ name: String, _ change: @escaping @MainActor (inout DynamicsConfiguration, Bool) -> Void) -> StageEdit {
            StageEdit(name: name) { engine, on in
                var configuration = engine.dynamicsConfiguration
                change(&configuration, on)
                try engine.replaceDynamicsConfiguration(configuration)
            }
        }
    }

    private static let stageEdits: [StageEdit] = [
        .dynamics("Stereo Widener") { $0.stereoWidener.enabled = $1 },
        .dynamics("DC filter") { $0.dcOffsetFilter.enabled = $1 },
        .dynamics("Infrasonic filter") { $0.infrasonicFilter.enabled = $1 },
        .dynamics("Mains notch") { $0.mainsNotch.enabled = $1 },
        .dynamics("Loudness Match") { $0.loudnessMatch.enabled = $1 },
        .dynamics("Loudness contour") { $0.loudnessContour.enabled = $1 },
        .dynamics("De-harsh") { $0.deHarsh.enabled = $1 },
        .dynamics("Dialogue leveler") { $0.dialogueRelativeLeveler.enabled = $1 },
        .dynamics("Dynamic EQ") {
            $0.dynamicEQ.bands = [DynamicEQBandConfiguration()]
            $0.dynamicEQ.enabled = $1
        },
        .dynamics("De-esser") { $0.deEsser.enabled = $1 },
        .dynamics("Multiband") {
            $0.multibandCompressor.lowThresholdDB = 0
            $0.multibandCompressor.midThresholdDB = 0
            $0.multibandCompressor.highThresholdDB = 0
            $0.multibandCompressor.enabled = $1
        },
        .dynamics("Compressor") {
            $0.compressor.thresholdDB = 0
            $0.compressor.enabled = $1
        },
        .dynamics("Expander") { $0.expander.enabled = $1 },
        .dynamics("Soft clipper") { $0.softClipper.enabled = $1 },
        .dynamics("Gain rider") { $0.gainRider.enabled = $1 },
        .dynamics("Automatic headroom") { $0.automaticHeadroom.enabled = $1 },
        .dynamics("Pause gate") { $0.pauseGate.enabled = $1 },
        .dynamics("Limiter") { $0.limiter.enabled = $1 },
        .dynamics("Denoiser") { $0.spectralDenoiser.enabled = $1 },
        StageEdit(name: "Speaker crossfeed") { try $0.setSpeakerCrossfeedEnabled($1) },
    ]

    /// Stages that need the equal-power fade kept: the look-ahead limiter and the denoiser delay the programme, and the
    /// multiband compressor's band split turns parts of the spectrum over.
    private static let unlikeEdits: Set<String> = ["Multiband", "Limiter", "Denoiser"]
    /// Edits the host posts to the running stereo graph instead of rebuilding it (nothing fades).
    private static let postedEdits: Set<String> = ["Dynamic EQ", "Automatic headroom"]

    /// Runs `edits` on and off, each on an engine of its own under a render thread.
    private func levels(
        rate: Double, binaural: Bool, tone: Double = 1_000, _ edits: [StageEdit],
        _ check: (_ what: String, _ edit: StageEdit, _ level: (swell: Double, dip: Double, rebuilt: Bool)) -> Void
    ) async throws {
        for edit in edits {
            let (engine, host) = binaural ? try binauralEngine(rate: rate) : try engine(rate: rate)
            let graph = OpaquePointer(try XCTUnwrap(host.rawGraph))
            let renderer = LiveRenderer(graph: graph, rate: rate, sameProgramme: true, tone: tone)
            renderers.append(renderer)
            renderer.start()
            for on in [true, false] {
                let level = try await swell(rate: rate, graph: graph, host: host, renderer: renderer) { try edit.apply(engine, on) }
                check("\(edit.name) \(on ? "on" : "off") at \(rate), \(tone) Hz, \(binaural ? "Virtual Speakers" : "stereo")", edit, level)
            }
            renderer.stop()
            XCTAssertNil(renderer.failure, edit.name)
        }
    }

    /// The level bound: 0.25 dB, or 1 dB below 150 Hz where the infrasonic filter and the mains notch shift phase a little, and for Loudness Match, whose
    /// own gain is still moving when it is switched. The
    /// equal-power fade this replaces swelled every one of these by up to 3.01 dB.
    private func assertSteady(_ what: String, _ level: (swell: Double, dip: Double, rebuilt: Bool), tone: Double = 1_000) {
        let bound = tone < 150 || what.hasPrefix("Loudness Match") ? 1.0 : 0.25
        XCTAssertLessThan(level.swell, bound, what)
        XCTAssertGreaterThan(level.dip, -bound, what)
    }

    func testStageEditsNeverSwellAProgrammeBothGraphsCarry() async throws {
        let edits = Self.stageEdits.filter { !Self.unlikeEdits.contains($0.name) }
        for rate in Self.rates {
            try await levels(rate: rate, binaural: false, edits) { what, edit, level in
                XCTAssertEqual(level.rebuilt, !Self.postedEdits.contains(edit.name), what)
                assertSteady(what, level)
            }
        }
    }

    func testStageEditsNeverSwellOnVirtualSpeakers() async throws {
        let edits = Self.stageEdits.filter { !Self.unlikeEdits.contains($0.name) && $0.name != "Speaker crossfeed" }
        for rate in Self.rates {
            try await levels(rate: rate, binaural: true, edits) { what, edit, level in
                if !Self.postedEdits.contains(edit.name) { XCTAssertTrue(level.rebuilt, what) }
                assertSteady(what, level)
            }
        }
    }

    /// Phase: the same edits at a low and a high tone, where a stage that turned the programme over would dip.
    func testStageEditsStaySteadyAtLowAndHighTones() async throws {
        let edits = Self.stageEdits.filter { !Self.unlikeEdits.contains($0.name) }
        for tone in [100.0, 3_500] {
            try await levels(rate: 48_000, binaural: false, tone: tone, edits) { what, _, level in assertSteady(what, level, tone: tone) }
        }
    }

    /// The infrasonic filter at its steepest: steady where the programme is, above the bass. Near its corner the filter turns
    /// the phase, so the two graphs partly cancel for the 20 ms whichever law fades them (linear 3 dB further).
    func testTheSteepestInfrasonicFilterStaysSteadyAboveTheBass() async throws {
        let steepest = StageEdit.dynamics("Infrasonic 30 Hz, 96 dB/oct") {
            $0.infrasonicFilter.cutoffHz = 30
            $0.infrasonicFilter.slope = .db96
            $0.infrasonicFilter.enabled = $1
        }
        for rate in Self.rates {
            try await levels(rate: rate, binaural: false, [steepest]) { what, _, level in
                XCTAssertTrue(level.rebuilt, what)
                assertSteady(what, level)
            }
        }
    }

    /// The limiter delays by its look-ahead (3 ms at 48 kHz, whole cycles of 1 kHz, so the two graphs add up and the law shows
    /// in the level) and the multiband compressor's split inverts parts of the spectrum: both keep the equal-power fade.
    func testEditsThatDelayOrInvertKeepTheEqualPowerFade() async throws {
        let edits = Self.stageEdits.filter { ["Multiband", "Limiter"].contains($0.name) }
        for binaural in [false, true] {
            try await levels(rate: 48_000, binaural: binaural, edits) { what, _, level in XCTAssertGreaterThan(level.swell, 2.5, what) }
        }
    }

    /// EQ and lookahead edits on Virtual Speakers, as on the stereo session.
    func testVirtualSpeakersEQAndLookaheadEditsNeverSwell() async throws {
        try requireGraduated(.dynamicsExtras)
        let eq = StageEdit(name: "EQ band") { engine, on in
            var configuration = engine.stereoEQConfiguration
            configuration.linkedBands = on ? [EQBand(type: .peaking, frequencyHz: 9_000, gainDB: 3, q: 2)] : []
            try engine.replaceStereoEQConfiguration(configuration)
        }
        let lookahead = StageEdit.dynamics("Compressor lookahead") { $0.compressor.lookaheadMs = $1 ? 5 : nil }
        for rate in Self.rates {
            try await levels(rate: rate, binaural: true, [eq]) { what, _, level in
                XCTAssertTrue(level.rebuilt, what)
                assertSteady(what, level)
            }
            let (engine, host) = try binauralEngine(rate: rate)
            var configuration = engine.dynamicsConfiguration
            configuration.compressor.thresholdDB = 0
            configuration.compressor.enabled = true
            try engine.replaceDynamicsConfiguration(configuration)
            let graph = OpaquePointer(try XCTUnwrap(host.rawGraph))
            let renderer = LiveRenderer(graph: graph, rate: rate, sameProgramme: true)
            renderers.append(renderer)
            renderer.start()
            for on in [true, false] {
                let level = try await swell(rate: rate, graph: graph, host: host, renderer: renderer) { try lookahead.apply(engine, on) }
                XCTAssertTrue(level.rebuilt, "lookahead at \(rate)")
                assertSteady("lookahead \(on) at \(rate)", level)
            }
            renderer.stop()
        }
    }

    // MARK: E38 S27 part 4 (G164): the law through a retry and a merge

    /// Mono on builds off the main thread. `overtaken`: another stage edit lands before it swaps, and the two publish as one.
    /// Otherwise the build fails and the session publishes the edit again in step. The programme is centred, so either way
    /// nothing may move.
    private func monoThroughTheBuildQueue(rate: Double, binaural: Bool, overtaken: Bool) async throws -> Float {
        let (engine, host) = binaural ? try binauralEngine(rate: rate) : try engine(rate: rate)
        let graph = OpaquePointer(try XCTUnwrap(host.rawGraph))
        let renderer = LiveRenderer(graph: graph, rate: rate, sameProgramme: true)
        renderers.append(renderer)
        renderer.start()
        func render(_ seconds: Double) async throws {
            let target = renderer.framesRendered + Int(rate * seconds)
            try await wait("rendering at \(rate)") { renderer.framesRendered >= target }
        }
        try await render(0.2)
        _ = renderer.takeWorst()
        let completed = rebuilds(graph)
        host.offCallerBuildFloats = 0
        struct Injected: Error {}
        if overtaken {
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            try engine.setMonoOutput(true)
            var configuration = engine.dynamicsConfiguration
            configuration.compressor.thresholdDB = 0
            configuration.compressor.enabled = true
            try engine.replaceDynamicsConfiguration(configuration)
            XCTAssertFalse(hasImage(host), "Mono is still waiting at \(rate)")
            host.deferredSwapGateForTesting = nil
            gate.signal()
            gate.signal()
        } else {
            host.deferredBuildFailureForTesting = Injected()
            try engine.setMonoOutput(true)
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(rebuilds(graph), completed, "the build failed at \(rate)")
            // The Virtual Speakers retry runs only while the engine is running, which needs hardware; this is its call.
            if binaural { try engine.republishLiveGraph(engine.currentLiveGraphInputs, offCaller: false) }
        }
        XCTAssertTrue(host.waitForDeferredBuilds())
        try await wait("Mono on at \(rate)") { hasImage(host) && rebuilds(graph) > completed }
        host.deferredBuildFailureForTesting = nil
        try await render(0.1)
        XCTAssertEqual(rebuilds(graph), completed + 1, "one swap at \(rate)")
        renderer.stop()
        XCTAssertNil(renderer.failure, "\(rate)")
        return renderer.takeWorst()
    }

    func testAFailedBuildIsRetriedWithItsOwnFade() async throws {
        for binaural in [false, true] {
            for rate in Self.rates {
                let worst = try await monoThroughTheBuildQueue(rate: rate, binaural: binaural, overtaken: false)
                XCTAssertLessThan(worst, 1e-4, "no swell at \(rate), \(binaural ? "Virtual Speakers" : "stereo")")
            }
        }
    }

    func testAMonoEditOvertakenByAnotherEditKeepsTheLinearFade() async throws {
        for binaural in [false, true] {
            for rate in Self.rates {
                let worst = try await monoThroughTheBuildQueue(rate: rate, binaural: binaural, overtaken: true)
                XCTAssertLessThan(worst, 1e-4, "no swell at \(rate), \(binaural ? "Virtual Speakers" : "stereo")")
            }
        }
    }

    /// The law of merged edits on the host: the weaker of the two, a repeat keeps its own, and a change back to the running
    /// programme needs neither.
    func testMergedEditsTakeTheWeakerLaw() throws {
        let (engine, host) = try engine(rate: 48_000)
        var configuration = engine.dynamicsConfiguration
        configuration.compressor.enabled = true
        try engine.replaceDynamicsConfiguration(configuration)
        let running = host.spec
        let slot = try XCTUnwrap(running.stages.firstIndex { $0.kind == N60_STAGE_COMPRESSOR.rawValue || $0.kind == N60_STAGE_CORE_DYNAMICS.rawValue })
        func image(_ mode: Float) -> UnifiedGraphSpec {
            var spec = running
            spec.stages.insert(UnifiedGraphStageSpec(
                kind: N60_STAGE_IMAGE.rawValue, stageId: 9_001, laneA: 0, laneB: 1, params: [mode, 0, 1, 200, 4_000, 0, 1, 1]), at: slot)
            return spec
        }
        func withoutCompressor(_ spec: UnifiedGraphSpec) -> UnifiedGraphSpec {
            var out = spec
            out.stages.removeAll { $0.stageId == running.stages[slot].stageId }
            return out
        }
        XCTAssertTrue(image(0).carriesSameProgramme(as: running))
        XCTAssertFalse(image(1).carriesSameProgramme(as: running), "a stereo mode changes the programme")
        XCTAssertTrue(withoutCompressor(image(1)).carriesSameProgramme(as: image(1)))
        var inverted = running
        let gain = try XCTUnwrap(inverted.stages.firstIndex { $0.kind == N60_STAGE_GAIN.rawValue })
        inverted.stages[gain].params[0] = -inverted.stages[gain].params[0]
        XCTAssertFalse(inverted.carriesSameProgramme(as: running), "a polarity flip changes the programme")

        host.offCallerBuildFloats = 0
        /// `first` waits to swap when `second` lands; the law `second` is planned with.
        func merged(_ first: UnifiedGraphSpec, linear: Bool, _ second: UnifiedGraphSpec) throws -> UnifiedGraphFadeLaw? {
            _ = try host.planPreparedPublish(first, linearFade: linear)
            let law = try host.planPreparedPublish(second)?.law
            _ = try host.apply(running)  // the edits are undone: nothing is unheard any more
            return law
        }
        XCTAssertEqual(try host.planPreparedPublish(image(1))?.law, .equalPower)
        _ = try host.apply(running)
        XCTAssertEqual(try host.planPreparedPublish(image(0))?.law, .linearAtEqualDelay)
        _ = try host.apply(running)
        XCTAssertEqual(try merged(image(1), linear: true, image(1)), .linear, "a retry")
        XCTAssertEqual(try merged(image(1), linear: true, withoutCompressor(image(1))), .linearAtEqualDelay, "Mono, then a stage")
        XCTAssertEqual(try merged(image(1), linear: false, withoutCompressor(image(1))), .equalPower, "an unlike edit, then a stage")
        XCTAssertEqual(try merged(image(1), linear: false, withoutCompressor(running)), .linearAtEqualDelay, "the unlike edit was undone")

        // A batch overtakes a build in flight: its linear law gives way to an unlike edit nobody heard, and only to that.
        func batched(over first: UnifiedGraphSpec, heavy: Bool) throws -> UnifiedGraphFadeLaw {
            _ = try host.planPreparedPublish(first)
            host.offCallerBuildFloats = heavy ? 0 : .max
            defer { host.offCallerBuildFloats = 0 }
            XCTAssertTrue(host.beginPublishBatch())
            _ = try host.apply(withoutCompressor(first))
            XCTAssertEqual(try host.endPublishBatch(), heavy ? .building : .published)
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(host.spec, withoutCompressor(first))
            let law = host.stampedFadeLaw
            _ = try host.apply(running)
            return law
        }
        for heavy in [false, true] {
            XCTAssertEqual(try batched(over: image(1), heavy: heavy), .equalPower)
            XCTAssertEqual(try batched(over: image(0), heavy: heavy), .linearAtEqualDelay)
        }
    }

    /// Applies one edit under the render thread: how far (dB) the tone's cycle peaks rise above, and fall below, both settled
    /// levels while the change passes.
    private func swell(
        rate: Double, graph: OpaquePointer, host: UnifiedGraphHost, renderer: LiveRenderer, _ edit: () throws -> Void
    ) async throws -> (swell: Double, dip: Double, rebuilt: Bool) {
        func render(_ seconds: Double) async throws {
            let target = renderer.framesRendered + Int(rate * seconds)
            try await wait("rendering at \(rate)") { renderer.framesRendered >= target }
        }
        try await render(0.2)
        _ = renderer.takeLevels()
        try await render(0.1)
        let before = renderer.takeLevels()
        let completed = rebuilds(graph), changes = host.graphChangeCount
        try edit()
        XCTAssertTrue(host.waitForDeferredBuilds())
        try await render(0.3)
        let rebuilt = rebuilds(graph) > completed
        XCTAssertEqual(rebuilt, host.graphChangeCount > changes, "a published rebuild reaches the render side")
        let during = renderer.takeLevels()
        try await render(0.1)
        let after = renderer.takeLevels()
        return (20 * log10(Double(during.high / max(before.high, after.high))),
                20 * log10(Double(during.low / min(before.low, after.low))), rebuilt)
    }

    func testOnlyAMonoEditTakesTheLinearFade() {
        let base = PlaybackControlConfiguration(balance: 0.2)
        XCTAssertFalse(base.differsOnlyInMono(from: base), "identical is not an edit")
        var mono = base
        mono.monoOutput = true
        mono.monoStageHeld = true
        XCTAssertTrue(mono.differsOnlyInMono(from: base))
        var released = base
        released.monoStageHeld = true
        XCTAssertTrue(base.differsOnlyInMono(from: released))
        mono.balance = 0
        XCTAssertFalse(mono.differsOnlyInMono(from: base), "a balance change alongside is an ordinary edit")
    }
}

/// A render thread standing in for the output callback: it processes 512-frame blocks of a periodic test signal and keeps the
/// largest distance between the output and the input the graph's latency ago.
private nonisolated final class LiveRenderer: @unchecked Sendable {
    private let graph: OpaquePointer
    private let left: [Float]
    private let right: [Float]
    private let latency: Int
    private let lock = NSLock()
    private let ended = DispatchSemaphore(value: 0)
    private var started = false
    private var stopping = false
    private var frames = 0
    private var worst: Float = 0
    private var status: String?
    /// The tone's peak over each cycle: the highest and lowest since the last read.
    private let cycle: Int
    private var high: Float = 0
    private var low = Float.greatestFiniteMagnitude

    init(graph: OpaquePointer, rate: Double, sameProgramme: Bool, tone hz: Double = 1_000) {
        self.graph = graph
        latency = Int(n60_graph_latency_frames(graph))
        // 10 ms holds a whole number of cycles of every tone and of samples at every standard rate.
        let period = Int(rate / 100)
        func tone(_ hz: Double, _ amplitude: Double, _ phase: Double) -> [Float] {
            (0..<period).map { Float(amplitude * sin(2 * Double.pi * hz * Double($0) / rate + phase)) }
        }
        cycle = Int((rate / hz).rounded(.up)) + 1
        left = tone(hz, 0.4, 0)
        right = sameProgramme ? left : tone(1_700, 0.25, 0.7)
    }

    var framesRendered: Int { lock.withLock { frames } }
    var failure: String? { lock.withLock { status } }
    func takeLevels() -> (high: Float, low: Float) {
        lock.withLock { defer { high = 0; low = .greatestFiniteMagnitude }; return (high, low) }
    }
    func takeWorst() -> Float { lock.withLock { defer { worst = 0 }; return worst } }

    func start() {
        lock.withLock { started = true }
        let thread = Thread { [self] in loop() }
        thread.stackSize = 512 * 1_024
        thread.qualityOfService = .userInteractive  // the test thread waits for it in `stop`
        thread.start()
    }

    /// Returns once the thread has left the graph.
    func stop() {
        let wait = lock.withLock { defer { started = false; stopping = true }; return started }
        if wait { ended.wait() }
    }

    private func loop() {
        let count = 512
        var inL = [Float](repeating: 0, count: count), inR = inL, outL = inL, outR = inL
        let period = left.count
        var position = 0
        var cyclePeak: Float = 0, cycleFrames = 0
        while !lock.withLock({ stopping }) {
            for i in 0..<count {
                inL[i] = left[(position + i) % period]
                inR[i] = right[(position + i) % period]
            }
            let result = inL.withUnsafeBufferPointer { l in inR.withUnsafeBufferPointer { r in
                outL.withUnsafeMutableBufferPointer { ol in outR.withUnsafeMutableBufferPointer { or in
                    var ins: [UnsafePointer<Float>?] = [l.baseAddress, r.baseAddress]
                    var outs: [UnsafeMutablePointer<Float>?] = [ol.baseAddress, or.baseAddress]
                    return n60_graph_process(graph, &ins, &outs, UInt32(count))
                } }
            } }
            var blockWorst: Float = 0, blockHigh: Float = 0, blockLow = Float.greatestFiniteMagnitude
            for i in 0..<count {
                cyclePeak = max(cyclePeak, abs(outL[i]))
                cycleFrames += 1
                if cycleFrames == cycle {
                    blockHigh = max(blockHigh, cyclePeak)
                    blockLow = min(blockLow, cyclePeak)
                    cyclePeak = 0
                    cycleFrames = 0
                }
            }
            for i in 0..<count where position + i >= latency {
                let source = (position + i - latency) % period
                blockWorst = max(blockWorst, abs(outL[i] - left[source]), abs(outR[i] - right[source]))
            }
            position += count
            lock.withLock {
                frames = position
                worst = max(worst, blockWorst)
                high = max(high, blockHigh)
                low = min(low, blockLow)
                if result != N60_STATUS_OK { status = "n60_graph_process returned \(result.rawValue)" }
            }
        }
        ended.signal()
    }
}
