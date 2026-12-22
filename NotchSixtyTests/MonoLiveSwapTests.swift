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

    init(graph: OpaquePointer, rate: Double, sameProgramme: Bool) {
        self.graph = graph
        latency = Int(n60_graph_latency_frames(graph))
        // 10 ms holds a whole number of cycles of every tone and of samples at every standard rate.
        let period = Int(rate / 100)
        func tone(_ hz: Double, _ amplitude: Double, _ phase: Double) -> [Float] {
            (0..<period).map { Float(amplitude * sin(2 * Double.pi * hz * Double($0) / rate + phase)) }
        }
        left = tone(1_000, 0.4, 0)
        right = sameProgramme ? left : tone(1_700, 0.25, 0.7)
    }

    var framesRendered: Int { lock.withLock { frames } }
    var failure: String? { lock.withLock { status } }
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
            var blockWorst: Float = 0
            for i in 0..<count where position + i >= latency {
                let source = (position + i - latency) % period
                blockWorst = max(blockWorst, abs(outL[i] - left[source]), abs(outR[i] - right[source]))
            }
            position += count
            lock.withLock {
                frames = position
                worst = max(worst, blockWorst)
                if result != N60_STATUS_OK { status = "n60_graph_process returned \(result.rawValue)" }
            }
        }
        ended.signal()
    }
}
