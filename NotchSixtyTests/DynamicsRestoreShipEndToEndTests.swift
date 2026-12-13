import XCTest
@testable import NotchSixty

/// E38 S20 (I7b ship): Transients & Contrast end to end through production wiring at the eight rates, with the separation engine
/// (`DYN_RESTORE_HPR`) the only engine and both flags graduated. A hardware-free stereo session is installed in the engine; the page's
/// parameter specs switch the module on and set Attacks and Contrast, `replaceDynamicsConfiguration` publishes it through the session's
/// production extras and translator, and the session's published graph is rendered offline with the Limiter absent. Video mode (G78)
/// removes the stage live (with the rebuild fade) and brings it back; the low-latency profile gives its reason and keeps the stage out
/// of a session start. The graduation defaults are checked last (available, never armed: the module stays off).
@MainActor
final class DynamicsRestoreShipEndToEndTests: XCTestCase {
    private let flags = FeatureFlags()
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private var sessions: [CoreAudioTransportSession] = []

    override func setUp() {
        super.setUp()
        flags.setEnabled(true, for: .dynamicsRestore)
        flags.setEnabled(true, for: .restoreSeparation)
    }

    override func tearDown() {
        for session in sessions { session.stop(fadeOut: false) }
        sessions.removeAll()
        flags.resetOverrides()
        super.tearDown()
    }

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_439, uid: "restore-ship-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    /// An engine with a running hardware-free stereo session, as the transport start leaves it.
    private func engine(rate: Double) throws -> (AudioIOEngine, CoreAudioTransportSession) {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "restore-ship-out")
        let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
        sessions.append(session)
        XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)), "\(rate)")
        session.markIOStartedForTesting()
        engine.transport.setSession(session)
        return (engine, session)
    }

    /// The session's published graph once it satisfies `done` (publishing may finish off the caller).
    private func published(_ session: CoreAudioTransportSession, _ done: (UnifiedGraphSpec) -> Bool) throws -> UnifiedGraphSpec {
        let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
        let deadline = Date().addingTimeInterval(10)
        while !done(host.spec), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return host.spec
    }

    private func hasRestore(_ spec: UnifiedGraphSpec) -> Bool { spec.stages.contains { $0.kind == N60_STAGE_DYN_RESTORE_HPR.rawValue } }

    /// The page: the module switched on and Attacks and Contrast set through the parameter specs the sliders use.
    private func switchOn(_ engine: AudioIOEngine, attacks: Double, contrast: Double) throws {
        var d = engine.dynamicsConfiguration
        d.dynamicsRestore.enabled = true
        DynamicsParameterSpec.restoreAttacks.apply(attacks, to: &d)
        DynamicsParameterSpec.restoreContrast.apply(contrast, to: &d)
        try engine.replaceDynamicsConfiguration(d)
    }

    /// A drum-like master: a steady bed with a 1 kHz hit every 250 ms (1 ms attack, 60 ms decay), peaking near `peak`.
    private func master(rate: Double, seconds: Double, peak: Float, bed: Float) -> [Float] {
        let n = Int(rate * seconds), period = Int(rate * 0.25)
        let attack = max(1, Int(rate * 0.001)), decay = rate * 0.06
        return (0..<n).map { i in
            let t = Double(i) / rate
            let k = i % period
            let env: Double = k < attack ? Double(k) / Double(attack) : exp(-Double(k - attack) / decay)
            let hit = Double(peak - bed) * env * sin(2 * .pi * 1_000 * t)
            let bedSignal = Double(bed) * sin(2 * .pi * 313 * t) * 0.7 + Double(bed) * 0.3 * sin(2 * .pi * 2_713 * t)
            return Float(hit + bedSignal)
        }
    }

    private func render(_ host: UnifiedGraphHost, _ x: [Float]) throws -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(x.count)
        var i = 0
        while i < x.count {
            let n = min(4_096, x.count - i)
            let block = Array(x[i..<(i + n)])
            let y = try host.processOffline(input: [block, block], frames: n)
            out.append(contentsOf: y[0])
            i += n
        }
        return out
    }

    private func rmsDB(_ x: ArraySlice<Float>) -> Double {
        let p = x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count))
        return 10 * log10(max(p, 1e-20))
    }

    func testPunchRisesTheCeilingHoldsTheLatencyIsReportedAndTheMeterMovesAtEveryRate() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for rate in rates {
            let (e, session) = try engine(rate: rate)
            try e.replaceDynamicsConfiguration(e.dynamicsConfiguration)
            let offSpec = try published(session) { !hasRestore($0) }
            try switchOn(e, attacks: 100, contrast: 0)
            let onSpec = try published(session, hasRestore)
            XCTAssertEqual(onSpec.stages.filter { $0.kind == N60_STAGE_DYN_RESTORE_HPR.rawValue }.count, 1, "\(rate)")
            let offHost = try UnifiedGraphHost(spec: offSpec)
            let latency = Int(try UnifiedGraphHost(spec: onSpec).latencyFrames) - Int(offHost.latencyFrames)
            XCTAssertEqual(latency, Int(n60_restore_hpr_latency_frames(rate)), "the reported latency at \(rate)")

            // No sample above max(C, |r|), r being the input delayed by the stage latency, with the Limiter absent.
            let hot = master(rate: rate, seconds: 1.5, peak: 0.95, bed: 0.15)
            let hotOn = try render(try UnifiedGraphHost(spec: onSpec), hot)
            XCTAssertEqual(hotOn.count, hot.count)
            var worst: Float = -1
            for i in latency..<hotOn.count { worst = max(worst, abs(hotOn[i]) - max(0.8913, abs(hot[i - latency]))) }
            XCTAssertLessThanOrEqual(worst, 1e-3, "ceiling at \(rate)")

            // Onset-to-sustain ratio (first 5 ms against 50 to 150 ms after the hit) rises against the module off.
            let period = Int(rate * 0.25)
            func ratio(_ y: [Float]) -> Double {
                var total = 0.0
                for h in 4...6 {
                    let s = h * period + latency
                    total += rmsDB(y[s..<(s + Int(rate * 0.005))]) - rmsDB(y[(s + Int(rate * 0.05))..<(s + Int(rate * 0.15))])
                }
                return total / 3
            }
            let quiet = master(rate: rate, seconds: 2.0, peak: 0.4, bed: 0.1)
            let offQuiet = try render(try UnifiedGraphHost(spec: offSpec), quiet)
            let host = try UnifiedGraphHost(spec: onSpec)
            let onQuiet = try render(host, quiet)
            XCTAssertGreaterThan(ratio(onQuiet) - ratio(offQuiet), 1.0, "punch rise at \(rate)")

            // The meter moves and reads the separation engine.
            let reading = try XCTUnwrap(host.restoreReading())
            XCTAssertEqual(reading.engineKind, 1)
            XCTAssertGreaterThan(reading.liftMaxDB.max() ?? 0, 0.3, "meter at \(rate)")
            XCTAssertEqual(Int(reading.latencyFrames), latency, "\(rate)")
            e.transport.setSession(nil)
        }
    }

    func testContentABReferenceIncludesTheAverageLiftAndEQABIsUnchanged() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for rate in rates {
            let (e, session) = try engine(rate: rate)
            try e.replaceDynamicsConfiguration(e.dynamicsConfiguration)
            let x = master(rate: rate, seconds: 4.0, peak: 0.5, bed: 0.1)
            let off = try render(try UnifiedGraphHost(spec: try published(session) { !hasRestore($0) }), x)
            try switchOn(e, attacks: 100, contrast: 50)
            let host = try UnifiedGraphHost(spec: try published(session, hasRestore))
            let on = try render(host, x)
            let tail = 3 * Int(rate)
            let measured = rmsDB(on[(on.count - tail)...]) - rmsDB(off[(off.count - tail)...])
            let lift = Double(try XCTUnwrap(host.restoreReading()).averageLiftDB)
            XCTAssertEqual(lift, measured, accuracy: 0.5, "readback against the rendered change at \(rate)")

            // The readback sits upstream of the stage, so the side with the module on adds its lift to its reference.
            let a = ContentABComparisonController.loudnessReference(shortTermLUFS: -18, restoreAverageLiftDB: lift)
            let b = ContentABComparisonController.loudnessReference(shortTermLUFS: -18, restoreAverageLiftDB: nil)
            XCTAssertEqual(a - b, lift, accuracy: 1e-9)
            let plan = try XCTUnwrap(ContentABLoudnessMatchPlan.make(aLUFS: a, bLUFS: b))
            if lift > 0.05 {
                XCTAssertEqual(plan.attenuationA_DB, -lift, accuracy: 1e-9, "the lifted side is trimmed by its lift at \(rate)")
                XCTAssertEqual(plan.attenuationB_DB, 0, accuracy: 1e-9)
            }
            XCTAssertEqual(ContentABComparisonController.loudnessReference(shortTermLUFS: -18, restoreAverageLiftDB: nil), -18)
            XCTAssertEqual(ContentABLoudnessMatchPlan.make(aLUFS: b, bLUFS: b)?.attenuationA_DB, 0)
            XCTAssertEqual(
                ContentABComparisonController.loudnessReference(shortTermLUFS: -20, restoreAverageLiftDB: lift)
                    - ContentABComparisonController.loudnessReference(shortTermLUFS: -23, restoreAverageLiftDB: lift),
                3, accuracy: 1e-9)
            e.transport.setSession(nil)
        }
    }

    /// G78: Video mode switched on mid-session removes the stage from the running stereo graph (a rebuild, always faded: G76) and
    /// gives the card its reason; switched off, the stage comes back. The session's extras follow each toggle.
    func testVideoModeToggledMidSessionRemovesAndRestoresTheStageG78() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        XCTAssertGreaterThan(UnifiedGraphHost.rebuildFadeMs, 0, "a rebuild is always faded")
        for rate in rates {
            let (e, session) = try engine(rate: rate)
            try switchOn(e, attacks: 50, contrast: 50)
            let on = try published(session, hasRestore)
            XCTAssertTrue(hasRestore(on), "\(rate)")
            XCTAssertNotNil(session.dynamicsExtras?.restore)

            var bass = e.bassManagementConfiguration
            bass.videoMode = true
            try e.replaceBassManagementConfiguration(bass)
            let video = try published(session) { !hasRestore($0) }
            XCTAssertFalse(hasRestore(video), "Video mode removes the stage at \(rate)")
            XCTAssertNil(session.dynamicsExtras?.restore, "\(rate)")
            XCTAssertEqual(e.restoreUnavailableReason(sampleRate: rate), .videoMode)
            XCTAssertEqual(
                Int(try UnifiedGraphHost(spec: on).latencyFrames) - Int(try UnifiedGraphHost(spec: video).latencyFrames),
                Int(n60_restore_hpr_latency_frames(rate)), "the lip-sync total drops by the stage latency at \(rate)")

            bass.videoMode = false
            try e.replaceBassManagementConfiguration(bass)
            XCTAssertTrue(hasRestore(try published(session, hasRestore)), "Video mode off brings the stage back at \(rate)")
            XCTAssertNotNil(session.dynamicsExtras?.restore)
            XCTAssertNil(e.restoreUnavailableReason(sampleRate: rate))
            e.transport.setSession(nil)
        }
    }

    /// G78: the low-latency profile rebuilds the transport, and the rebuilt session's extras are made with the profile on, so the
    /// stage stays out and the card gives the reason; switched off, the next build carries the stage again.
    func testTheLowLatencyProfileToggleKeepsTheStageOutOfTheRebuiltSessionG78() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let rate = 48_000.0
        let (e, _) = try engine(rate: rate)
        try switchOn(e, attacks: 50, contrast: 50)
        e.transport.setSession(nil)
        let startExtras = {
            DynamicsGraphExtras.make(
                e.dynamicsConfiguration, sampleRate: rate, flagOn: FeatureFlags().isEnabled(.dynamicsExtras),
                restoreContext: e.restoreEngineContext(bass: e.bassManagementConfiguration, laneCount: AudioIOEngine.stereoRestoreLaneCount))
        }
        XCTAssertNotNil(startExtras()?.restore)
        e.setLowLatencyOutputProfile(true)
        defer { e.setLowLatencyOutputProfile(false) }
        XCTAssertEqual(e.restoreUnavailableReason(sampleRate: rate), .lowLatency)
        XCTAssertNil(startExtras()?.restore, "the rebuilt session publishes no stage")
        XCTAssertEqual(e.restoreBudgetFrames(dynamics: e.dynamicsConfiguration, bass: e.bassManagementConfiguration,
                                             sampleRate: rate, laneCount: e.restoreLaneCount), 0)
        e.setLowLatencyOutputProfile(false)
        XCTAssertNil(e.restoreUnavailableReason(sampleRate: rate))
        XCTAssertNotNil(startExtras()?.restore)
    }

    /// Graduation: both flags default on and stay in `FeatureFlag.all`; the module itself is off until the user switches it on, so a
    /// default engine publishes no stage.
    func testBothFlagsAreGraduatedAndTheModuleStaysOffByDefault() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        flags.resetOverrides()
        for flag in [FeatureFlag.dynamicsRestore, .restoreSeparation] {
            XCTAssertTrue(flag.graduated, flag.id)
            XCTAssertTrue(FeatureFlag.all.contains(flag), flag.id)
            XCTAssertTrue(FeatureFlags().isEnabled(flag), flag.id)
        }
        XCTAssertFalse(DynamicsConfiguration().dynamicsRestore.enabled)
        let (e, session) = try engine(rate: 48_000)
        try e.replaceDynamicsConfiguration(e.dynamicsConfiguration)
        XCTAssertFalse(hasRestore(try published(session) { !hasRestore($0) }))
        XCTAssertNil(session.dynamicsExtras?.restore)
        e.transport.setSession(nil)
    }
}
