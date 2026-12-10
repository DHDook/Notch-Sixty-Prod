import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S9 (I4; Q16, Q17, Q18, G23, G24, G25): crossover phase modes on the N-channel graph's bass management. Each mode
/// publishes its `BASS_MGMT` trailer and latency at the eight standard rates, over-budget modes are refused, Video mode and
/// the low-latency profile play minimum phase and keep the choice, the ANC fingerprint follows the played mode, old
/// profiles decode, flag off is today's graph bit for bit, and the picker rows fit at both screen sizes.
@MainActor
final class CrossoverPhaseBassTests: XCTestCase {
    static let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    override func setUp() async throws {
        try await super.setUp()
        // The flags-off run (FC1) forces graduated flags off and off wins over `setEnabled(true)`, so the flag-on behaviour
        // cannot be exercised there; only the flag-off test applies (E1 red nightly, 9 Dec 2026).
        if ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
           !name.contains("testFlagOffIsTodaysGraphBitForBit") {
            throw XCTSkip("needs e38.crossover-phase-modes on, which the flags-off run forces off")
        }
        FeatureFlags().setEnabled(true, for: .crossoverPhaseModes)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: FeatureFlags.key(for: .crossoverPhaseModes))
        super.tearDown()
    }

    // MARK: Rig (a running 5.1 + 1 sub N-channel session, as FadedRestoreTests)

    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    private var bassOn: BassManagementConfiguration {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        return bass
    }

    private struct Rig {
        let engine: AudioIOEngine
        let session: CoreAudioNChannelTransportSession
        let host: UnifiedGraphHost
        let profiles: ProductProfileController
        let root: URL
        let rate: Double
    }

    private func rig(rate: Double) throws -> Rig {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: 7, programPhysicalChannels: [5, 4, 3, N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED, 1, 0],
            subwooferPhysicalChannels: [6], subwooferCount: 1, bassManagementEnabled: true,
            speakerCalibrations: [:], subwooferCalibrations: [nil])
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bassOn)
        let descriptions = Self.labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bassOn))
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        let engine = AudioIOEngine()
        try engine.replaceBassManagementConfiguration(bassOn)
        try engine.installTestingNChannelSession(session)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S9-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        let host = try XCTUnwrap(session.unifiedGraphReadback, "rate \(rate)")
        return Rig(engine: engine, session: session, host: host, profiles: profiles, root: root, rate: rate)
    }

    private func tearDown(_ rig: Rig) {
        rig.engine.removeTestingNChannelSession()
        try? FileManager.default.removeItem(at: rig.root)
    }

    private func bassStage(_ spec: UnifiedGraphSpec) throws -> UnifiedGraphStageSpec {
        try XCTUnwrap(spec.stages.first { $0.kind == N60_STAGE_BASS_MGMT.rawValue })
    }

    private func key(_ mode: CrossoverPhaseMode, rate: Double, bass: BassManagementConfiguration) -> BassPhaseDesignKey {
        CrossoverPhaseFigures.Inputs(crossoverHz: bass.frequencyHz, slope: bass.topology, sampleRate: rate).key(mode)
    }

    private func apply(_ rig: Rig, _ edit: (inout BassManagementConfiguration) -> Void) throws {
        var bass = rig.engine.bassManagementConfiguration
        edit(&bass)
        try rig.engine.replaceBassManagementConfiguration(bass)
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
    }

    /// Republishes the running graph as a rate change's rebuild or the low-latency toggle would (the same translator path).
    private func republish(_ rig: Rig) throws {
        try rig.engine.republishLiveGraph(rig.engine.currentLiveGraphInputs)
        XCTAssertTrue(rig.host.waitForDeferredBuilds())
    }

    private func waitUntil(_ label: String, timeout: TimeInterval = 60, _ condition: () throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition() {
            if Date() > deadline { XCTFail("timed out: \(label)"); return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: Each mode publishes its trailer and latency

    func testEachModePublishesItsTrailerAndLatencyAtTheStandardRates() throws {
        for rate in Self.standardRates {
            let rig = try rig(rate: rate)
            defer { tearDown(rig) }
            try apply(rig) { $0.phaseLatencyBudget = .musicOnly }
            let base = try UnifiedGraphLatency.describe(rig.host.spec)
            let baseParams = try bassStage(rig.host.spec).params
            for mode in [CrossoverPhaseMode.linear, .compensated] {
                let label = "\(mode) at \(rate)"
                let outcome = BassPhaseDesignCache.shared.design(key(mode, rate: rate, bass: rig.engine.bassManagementConfiguration))
                let phase = try XCTUnwrap(outcome.phase, label)
                XCTAssertTrue(outcome.fits(.musicOnly, sampleRate: rate), label)
                // G25: L is capped by the largest budget when the trailer is built.
                XCTAssertLessThanOrEqual(phase.addedFrames, CrossoverLatencyBudget.musicOnly.frames(sampleRate: rate), label)
                XCTAssertLessThanOrEqual(phase.latencyFrames, Int(N60_BASS_PHASE_MAX_LATENCY_FRAMES), label)
                try apply(rig) { $0.phaseMode = mode }
                let params = try bassStage(rig.host.spec).params
                XCTAssertEqual(Array(params.suffix(phase.trailer.count)), phase.trailer, label)
                XCTAssertEqual(params.count, baseParams.count + 5 + phase.trailer.count, "\(label): extension word, spec, trailer")
                let latency = try UnifiedGraphLatency.describe(rig.host.spec)
                XCTAssertEqual(latency.maxFrames, base.maxFrames + phase.addedFrames, label)
                XCTAssertEqual(zip(latency.laneFrames, base.laneFrames).map { $0 - $1 },
                               Array(repeating: phase.addedFrames, count: base.laneFrames.count), "\(label): every lane aligned")
            }
            try apply(rig) { $0.phaseMode = nil }
            XCTAssertEqual(try bassStage(rig.host.spec).params, baseParams, "minimum again at \(rate)")
        }
    }

    // MARK: A choice not designed yet plays minimum, then the running graph is republished; other rates are prepared

    func testAPendingDesignRepublishesAndARateChangeFindsItReady() async throws {
        let cache = BassPhaseDesignCache.shared
        let rig48 = try rig(rate: 48_000)
        var bass = rig48.engine.bassManagementConfiguration
        bass.frequencyHz = 83  // a key no other test designs
        try rig48.engine.replaceBassManagementConfiguration(bass)
        XCTAssertTrue(rig48.host.waitForDeferredBuilds())
        let minimumParams = try bassStage(rig48.host.spec).params
        let key48 = key(.linear, rate: 48_000, bass: bass)
        XCTAssertNil(cache.cached(key48))
        bass.phaseMode = .linear
        try rig48.engine.replaceBassManagementConfiguration(bass)
        XCTAssertTrue(rig48.host.waitForDeferredBuilds())
        if cache.cached(key48) == nil {
            XCTAssertEqual(try bassStage(rig48.host.spec).params, minimumParams, "minimum plays while the design is made")
        }
        await waitUntil("48 kHz design") { cache.cached(key48) != nil }
        let phase48 = try XCTUnwrap(cache.cached(key48)?.phase)
        await waitUntil("republished with the trailer") {
            rig48.host.waitForDeferredBuilds() && (try? bassStage(rig48.host.spec).params.suffix(phase48.trailer.count))
                .map(Array.init) == phase48.trailer
        }
        // Every rate the device offers is prepared after the current one, so a rate change finds its design ready.
        for rate in Self.standardRates {
            await waitUntil("design at \(rate)") { cache.cached(key(.linear, rate: rate, bass: bass)) != nil }
        }
        tearDown(rig48)

        let rig96 = try rig(rate: 96_000)
        defer { tearDown(rig96) }
        var minimum96 = bass
        minimum96.phaseMode = nil
        try rig96.engine.replaceBassManagementConfiguration(minimum96)
        XCTAssertTrue(rig96.host.waitForDeferredBuilds())
        let base = try UnifiedGraphLatency.describe(rig96.host.spec)
        try rig96.engine.replaceBassManagementConfiguration(bass)
        XCTAssertTrue(rig96.host.waitForDeferredBuilds())
        let phase96 = try XCTUnwrap(cache.cached(key(.linear, rate: 96_000, bass: bass))?.phase)
        XCTAssertNotEqual(phase96.latencyFrames, phase48.latencyFrames, "taps are designed for the new rate")
        let params = try bassStage(rig96.host.spec).params
        XCTAssertEqual(Array(params.suffix(phase96.trailer.count)), phase96.trailer, "ready at once after the rate change")
        let latency = try UnifiedGraphLatency.describe(rig96.host.spec)
        XCTAssertEqual(zip(latency.laneFrames, base.laneFrames).map { $0 - $1 },
                       Array(repeating: phase96.addedFrames, count: base.laneFrames.count), "every lane aligned")
    }

    // MARK: Over budget

    func testAModeOverTheBudgetIsNotPublishedAndThePickerDisablesIt() async throws {
        for rate in Self.standardRates {
            let rig = try rig(rate: rate)
            defer { tearDown(rig) }
            try apply(rig) { $0.frequencyHz = 40 }  // linear's automatic group delay (G24) is five periods: 125 ms
            let minimumParams = try bassStage(rig.host.spec).params
            let k = key(.linear, rate: rate, bass: rig.engine.bassManagementConfiguration)
            let outcome = BassPhaseDesignCache.shared.design(k)
            XCTAssertFalse(outcome.fits(.standard, sampleRate: rate), "40 Hz linear is over 100 ms at \(rate)")
            XCTAssertTrue(outcome.fits(.musicOnly, sampleRate: rate), "and within 250 ms at \(rate)")
            try apply(rig) { $0.phaseMode = .linear }
            XCTAssertEqual(try bassStage(rig.host.spec).params, minimumParams, "over the standard budget plays minimum at \(rate)")
            try apply(rig) { $0.phaseLatencyBudget = .musicOnly }
            let phase = try XCTUnwrap(outcome.phase)
            XCTAssertEqual(Array(try bassStage(rig.host.spec).params.suffix(phase.trailer.count)), phase.trailer,
                           "Music only plays it at \(rate)")
        }
        let figures = CrossoverPhaseFigures()
        await figures.refresh(.init(crossoverHz: 40, slope: .linkwitzRiley24, sampleRate: 48_000))
        XCTAssertFalse(figures.allows(.linear, budget: .standard))
        XCTAssertTrue(figures.allows(.linear, budget: .musicOnly))
        XCTAssertTrue(figures.allows(.minimum, budget: .standard))
        XCTAssertTrue(figures.label(.linear, budget: .standard).contains("needs"), figures.label(.linear, budget: .standard))
        // 20 Hz linear needs more than any budget.
        let deep = BassPhaseDesignCache.shared.design(
            CrossoverPhaseFigures.Inputs(crossoverHz: 20, slope: .linkwitzRiley24, sampleRate: 48_000).key(.linear))
        XCTAssertFalse(deep.fits(.musicOnly, sampleRate: 48_000))
        XCTAssertEqual(CrossoverPhaseFigures.figure(deep, budget: .musicOnly, sampleRate: 48_000), "needs more than 250 ms")
    }

    // MARK: Video mode and the low-latency profile

    func testVideoModeAndLowLatencyPlayMinimumAndKeepTheChoice() throws {
        for rate in Self.standardRates {
            let rig = try rig(rate: rate)
            defer { tearDown(rig) }
            let minimumParams = try bassStage(rig.host.spec).params
            let phase = try XCTUnwrap(BassPhaseDesignCache.shared.design(
                key(.linear, rate: rate, bass: rig.engine.bassManagementConfiguration)).phase)
            try apply(rig) { $0.phaseMode = .linear }
            XCTAssertEqual(Array(try bassStage(rig.host.spec).params.suffix(phase.trailer.count)), phase.trailer)

            try apply(rig) { $0.videoMode = true }
            XCTAssertEqual(try bassStage(rig.host.spec).params, minimumParams, "Video mode plays minimum at \(rate)")
            XCTAssertEqual(CrossoverPhaseChoice(rig.engine.bassManagementConfiguration).mode, .linear, "the choice is kept")
            try apply(rig) { $0.videoMode = nil }
            XCTAssertEqual(Array(try bassStage(rig.host.spec).params.suffix(phase.trailer.count)), phase.trailer)

            rig.engine.recovery.setLowLatencyOutputProfileActive(true)
            try republish(rig)
            XCTAssertEqual(try bassStage(rig.host.spec).params, minimumParams, "low latency plays minimum at \(rate)")
            XCTAssertEqual(rig.engine.bassManagementConfiguration.phaseMode, .linear)
            rig.engine.recovery.setLowLatencyOutputProfileActive(false)
            try republish(rig)
            XCTAssertEqual(Array(try bassStage(rig.host.spec).params.suffix(phase.trailer.count)), phase.trailer)
        }
        XCTAssertEqual(CrossoverPhaseFigures.status(
            choice: CrossoverPhaseChoice(mode: .linear, videoMode: true), outcome: nil, sampleRate: 48_000, lowLatency: false),
            "Video mode plays minimum phase. Linear phase returns when Video mode is off.")
        var video = bassOn
        video.phaseMode = .compensated
        video.videoMode = true
        video.phaseLatencyBudget = .musicOnly
        XCTAssertEqual(CrossoverPhaseResolver.budget(video), .standard, "Music only applies only while Video mode is off")
    }

    // MARK: Flag off is today's graph

    func testFlagOffIsTodaysGraphBitForBit() throws {
        FeatureFlags().setEnabled(false, for: .crossoverPhaseModes)
        for rate in Self.standardRates {
            let rig = try rig(rate: rate)
            defer { tearDown(rig) }
            try republish(rig)
            let before = rig.host.spec
            BassPhaseDesignCache.shared.design(key(.linear, rate: rate, bass: rig.engine.bassManagementConfiguration))
            try apply(rig) { $0.phaseMode = .linear; $0.phaseLatencyBudget = .musicOnly }
            XCTAssertEqual(rig.host.spec, before, "flag off at \(rate)")
        }
    }

    // MARK: Fingerprint and stored profiles

    func testTheANCFingerprintFollowsThePlayedMode() {
        func print(_ edit: (inout BassManagementConfiguration) -> Void) -> AncBassPathFingerprint {
            var bass = bassOn
            edit(&bass)
            return AncBassPathState.fingerprint(path: .appSplitter(bass), arrangement: nil, splitter: bass)
        }
        let minimum = print { _ in }
        XCTAssertEqual(print { $0.phaseMode = .minimum }, minimum, "an explicit minimum is the earlier stamp")
        XCTAssertNotEqual(print { $0.phaseMode = .linear }, minimum)
        XCTAssertNotEqual(print { $0.phaseMode = .compensated }, print { $0.phaseMode = .linear })
        XCTAssertEqual(print { $0.phaseMode = .linear; $0.videoMode = true; $0.phaseLatencyBudget = .musicOnly },
                       print { $0.phaseMode = .linear }, "Video mode and the budget are not part of the stamp")
        XCTAssertEqual(print { $0.phaseCompensation = .full }, minimum, "compensation counts only in compensated mode")
        var sub = bassOn
        sub.phaseMode = .linear
        XCTAssertFalse(SubAwareAncReadiness.bassFilterSupportedByGraph(sub), "ANC's sub path stays on minimum phase")
        FeatureFlags().setEnabled(false, for: .crossoverPhaseModes)
        XCTAssertTrue(SubAwareAncReadiness.bassFilterSupportedByGraph(sub), "flag off: a stored mode changes nothing")
        XCTAssertEqual(print { $0.phaseMode = .linear }, minimum, "flag off: the earlier stamp")
    }

    func testOldProfilesDecodeAndDefaultsEncodeAsBefore() throws {
        let json = try JSONEncoder().encode(bassOn)
        let text = try XCTUnwrap(String(data: json, encoding: .utf8))
        for key in ["phaseMode", "phaseCompensation", "phaseLatencyBudget", "videoMode"] {
            XCTAssertFalse(text.contains(key), "\(key) absent when never chosen")
        }
        let decoded = try JSONDecoder().decode(BassManagementConfiguration.self, from: json)
        XCTAssertNil(decoded.phaseMode)
        XCTAssertEqual(CrossoverPhaseChoice(decoded), CrossoverPhaseChoice())
        var chosen = bassOn
        CrossoverPhaseChoice(mode: .compensated, budget: .musicOnly, videoMode: true).write(to: &chosen)
        let round = try JSONDecoder().decode(BassManagementConfiguration.self, from: JSONEncoder().encode(chosen))
        XCTAssertEqual(CrossoverPhaseChoice(round), CrossoverPhaseChoice(mode: .compensated, budget: .musicOnly, videoMode: true))
        var back = round
        CrossoverPhaseChoice().write(to: &back)
        XCTAssertEqual(back, bassOn, "choosing the defaults again stores nothing")
    }

    // MARK: Design cache

    func testTheLiveDesignSurvivesEvictionAndRequestsRunNewestFirst() async {
        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var rates: [Double] = []
            func add(_ rate: Double) { lock.lock(); rates.append(rate); lock.unlock() }
            var all: [Double] { lock.lock(); defer { lock.unlock() }; return rates }
        }
        let log = Log()
        let cache = BassPhaseDesignCache { key in
            log.add(key.sampleRate)
            return .designed(UnifiedGraphBassPhase(
                mode: key.mode, latencyFrames: Int(key.sampleRate), mainTaps: [1], bassTaps: [1]))
        }
        func k(_ rate: Double) -> BassPhaseDesignKey {
            CrossoverPhaseFigures.Inputs(crossoverHz: 80, slope: .linkwitzRiley24, sampleRate: rate).key(.linear)
        }
        cache.design(k(1))
        cache.pin(k(1))
        for rate in 2...(BassPhaseDesignCache.capacity + 10) { cache.design(k(Double(rate))) }
        XCTAssertNotNil(cache.cached(k(1)), "the pinned key is kept")
        XCTAssertNil(cache.cached(k(2)), "the least recently used is dropped")
        let flood = (1_000...(1_000 + BassPhaseDesignCache.queueLimit + 8)).map { k(Double($0)) }
        cache.prepare(flood)
        let fresh = k(5_000)
        cache.prepare([fresh])
        await waitUntil("queue drained") { !cache.isPending(fresh) && !flood.contains { cache.isPending($0) } }
        let designed = log.all.filter { $0 >= 1_000 }
        XCTAssertLessThanOrEqual(designed.count, BassPhaseDesignCache.queueLimit + 2, "requests beyond the limit are dropped")
        XCTAssertFalse(designed.contains(flood.last!.sampleRate), "the oldest requests beyond the queue limit are dropped")
        XCTAssertTrue(designed.prefix(2).contains(fresh.sampleRate), "the newest request runs next")
        XCTAssertNotNil(cache.cached(k(1)), "the pinned key is still kept")
    }

    // MARK: Speakers page

    func testAPhaseOnlyEditOnTheSpeakersPageWritesTheBassAndShowsTheNotice() throws {
        let rig = try rig(rate: 48_000)
        defer { tearDown(rig) }
        let page = SpeakersArrangementEditorModel(engine: rig.engine, profiles: rig.profiles)
        page.crossoverPhaseEnabled = true
        XCTAssertEqual(page.crossoverPhaseContext?.sampleRate, 48_000)
        let arrangement = page.arrangement
        page.topologyPreset.phase.mode = .linear
        XCTAssertNil(page.message)
        XCTAssertEqual(rig.engine.bassManagementConfiguration.phaseMode, .linear)
        XCTAssertEqual(rig.profiles.captureSystemState().bassManagement.phaseMode, .linear)
        XCTAssertEqual(page.arrangement, arrangement, "a phase-only edit leaves the arrangement alone")
        XCTAssertNil(page.crossoverPhaseContext?.notice, "no timing room correction, no notice")
        page.topologyPreset.phase.videoMode = true
        XCTAssertEqual(rig.engine.bassManagementConfiguration.videoMode, true)
        page.crossoverPhaseEnabled = false
        XCTAssertNil(page.crossoverPhaseContext, "flag off hides the picker")
    }

    func testStatusLines() {
        XCTAssertEqual(CrossoverPhaseFigures.status(choice: CrossoverPhaseChoice(), outcome: nil, sampleRate: 48_000, lowLatency: true),
                       "Minimum phase adds no delay.")
        XCTAssertTrue(CrossoverPhaseFigures.status(
            choice: CrossoverPhaseChoice(mode: .linear), outcome: nil, sampleRate: 48_000, lowLatency: true)
            .hasPrefix("The low-latency profile plays minimum phase."))
        let phase = UnifiedGraphBassPhase(mode: .linear, latencyFrames: 2_744, mainTaps: [1], bassTaps: [1])
        XCTAssertEqual(CrossoverPhaseFigures.status(
            choice: CrossoverPhaseChoice(mode: .linear), outcome: .designed(phase), sampleRate: 48_000, lowLatency: false),
            "Linear phase adds 63 ms at 48 kHz, included in the lip-sync delay.")
        XCTAssertEqual(CrossoverPhaseFigures.figure(.exceedsLargestBudget, budget: .musicOnly, sampleRate: 48_000),
                       "needs more than 250 ms")
        XCTAssertTrue(CrossoverPhaseFigures.status(
            choice: CrossoverPhaseChoice(mode: .linear), outcome: .designed(phase), sampleRate: 48_000, lowLatency: false,
            unsupportedPath: true).hasPrefix("This output plays minimum phase"))
    }

    // MARK: Screen fit (AGENTS.md section 13)

    private func assertFits<V: View>(_ view: V, _ name: String) {
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for width in [size.width, 640] {
                let page = HostedPage(view.frame(width: width), size: CGSize(width: width, height: size.height))
                var views = 0
                func walk(_ v: NSView) {
                    let frame = v.convert(v.bounds, to: page.hosting)
                    if !(v is NSScroller), frame.width > 0 {
                        views += 1
                        XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(name): \(type(of: v)) left of the page at \(width)")
                        XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(name): \(type(of: v)) past the page at \(width)")
                    }
                    v.subviews.forEach(walk)
                }
                walk(page.hosting)
                XCTAssertGreaterThanOrEqual(views, 1, "\(name) laid out at \(width)")
                XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5, "\(name) wider than \(width)")
            }
        }
    }

    func testThePickerRowsFitAtBothSizes() {
        let choice = Binding.constant(CrossoverPhaseChoice(mode: .compensated, budget: .musicOnly))
        assertFits(CrossoverPhasePicker(
            choice: choice, crossoverHz: 80, slope: .linkwitzRiley24, sampleRate: 384_000, lowLatency: false,
            notice: CrossoverPhaseNotice.message), "picker")
        let model = FakeSpeakers()
        assertFits(SystemSetupSpeakersStep(model: model), "Speakers step")
        model.phase = nil
        assertFits(SystemSetupSpeakersStep(model: model), "Speakers step, flag off")
    }
}

/// A Speakers step model with bass on subwoofer outputs and the phase picker shown.
@MainActor
private final class FakeSpeakers: ObservableObject, SpeakerArrangementEditing {
    @Published var topologyPreset = SystemSetupTopologyPreset(topology: .twoPointOne)
    var speakerChoices = SystemSetupSpeakerChoices(layout: .stereo, bass: .dspToSubOutputs, subwooferCount: 1)
    var arrangement: SystemArrangement? { nil }
    var capabilityRows: [(feature: SystemFeature, availability: CapabilityAvailability)] { [] }
    var phase: CrossoverPhaseContext? = CrossoverPhaseContext(
        sampleRate: 192_000, lowLatency: false, notice: CrossoverPhaseNotice.message)
    var crossoverPhaseContext: CrossoverPhaseContext? { phase }
    func chooseLayout(_ layout: OutputProgramLayout) {}
    func chooseBass(_ bass: BassHandling) {}
    func chooseReceiverBass(_ receiverBass: ReceiverBass) {}
    func chooseSubwooferCount(_ count: Int) {}
    func useSpeakersCrossoverSuggestion() {}
}
