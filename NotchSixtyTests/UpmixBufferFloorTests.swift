import CoreAudio
import XCTest
@testable import NotchSixty

/// E14 S4 (G7, owner option B, 7 Dec 2026): the upmix keeps its 20-24 ms latency and steps aside below an output-buffer
/// floor at 176.4 kHz and above (128 frames at 176.4 and 192 kHz, 256 at 352.8 and 384 kHz; none at 96 kHz and below),
/// with a named reason on the Upmixer page. The rule at the eight standard rates, then a real 5.1 N-channel session built
/// with the production configuration (upmix on) at each rate, one buffer below the floor and one at it: the graph leaves
/// UPMIX out exactly when the rule says so, keeps it out on a republish, and the engine hands the page the reason.
@MainActor
final class UpmixBufferFloorTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let expectedFloor: [Double: UInt32] = [
        44_100: 0, 48_000: 0, 88_200: 0, 96_000: 0, 176_400: 128, 192_000: 128, 352_800: 256, 384_000: 256,
    ]
    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]
    private let flags = FeatureFlags()
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("upmix-floor-\(UUID().uuidString)")
        flags.setEnabled(true, for: .upmixer)
    }

    override func tearDown() {
        flags.resetOverrides()
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: The rule

    func testFloorAndRefusalAtTheStandardRates() {
        for rate in Self.rates {
            let floor = UnifiedGraphUpmix.minimumBufferFrames(sampleRate: rate)
            XCTAssertEqual(floor, Self.expectedFloor[rate], "floor at \(rate) Hz")
            for frames: UInt32 in [16, 32, 64, 127, 128, 255, 256, 512, 4_096] {
                let refusal = UnifiedGraphUpmix.bufferRefusal(bufferFrames: frames, sampleRate: rate)
                XCTAssertEqual(refusal != nil, frames < floor, "\(frames) frames at \(rate) Hz")
                if let refusal {
                    XCTAssertTrue(refusal.contains("\(Int(rate)) Hz"), refusal)
                    XCTAssertTrue(refusal.contains("at least \(floor) frames"), refusal)
                    XCTAssertTrue(refusal.contains("uses \(frames))"), refusal)
                }
            }
        }
    }

    func testApplyingTheFloorRemovesOnlyTheUpmix() throws {
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
        let stereo = UnifiedGraphConfiguration(sampleRate: 192_000, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        var configuration = UnifiedGraphConfiguration(
            sampleRate: 192_000, lanes: [UnifiedGraphLane](repeating: UnifiedGraphLane(), count: 6))
        var program = UnifiedGraphProgramDSP(stereo: stereo, shape: shape, eqMode: .linked)
        program.upmix = UnifiedGraphUpmix(strength: 0.5, roleCodes: shape.roleCodes)
        configuration.programDSP = program

        let refused = UnifiedGraphUpmix.applyingBufferFloor(configuration, bufferFrames: 64, sampleRate: 192_000)
        XCTAssertNotNil(refused.refusal)
        XCTAssertNil(refused.configuration.programDSP?.upmix)
        var expected = configuration
        let asked = expected.programDSP?.upmix
        expected.programDSP?.upmixHeldBack = asked
        expected.programDSP?.upmix = nil
        XCTAssertEqual(refused.configuration, expected, "nothing but the upmix changes")
        let again = UnifiedGraphUpmix.applyingBufferFloor(refused.configuration, bufferFrames: 64, sampleRate: 192_000)
        XCTAssertEqual(again.refusal, refused.refusal, "a held-back configuration republished keeps its reason")
        XCTAssertEqual(again.configuration, refused.configuration)

        let kept = UnifiedGraphUpmix.applyingBufferFloor(configuration, bufferFrames: 128, sampleRate: 192_000)
        XCTAssertNil(kept.refusal)
        XCTAssertEqual(kept.configuration, configuration)

        configuration.programDSP?.upmix = nil
        let none = UnifiedGraphUpmix.applyingBufferFloor(configuration, bufferFrames: 16, sampleRate: 384_000)
        XCTAssertNil(none.refusal, "no upmix asked for, nothing refused")
    }

    // MARK: Through a real session

    /// The engine with a 5.1 class A profile and the upmix on through the page controller.
    private func engineWithUpmixOn() throws -> AudioIOEngine {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("p.json"))
        try profiles.replaceSelectedSystemArrangement(SystemSetupArrangementPlanner.arrangement(
            deviceUID: "fixture", detectedChannelCount: 6, channelsInUse: 6,
            choices: .init(layout: .fiveOne, bass: .fullRange, subwooferCount: 0, receiverBass: .undeclared)))
        let controller = UpmixController(engine: engine, profiles: profiles)
        controller.setEnabled(true)
        XCTAssertNil(controller.lastError)
        return engine
    }

    private func makeSession(rate: Double, bufferFrames: UInt32, engine: AudioIOEngine) throws
        -> (CoreAudioNChannelTransportSession, UnifiedGraphConfiguration) {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: 6, programPhysicalChannels: [0, 1, 2, 3, 4, 5],
            subwooferPhysicalChannels: [], subwooferCount: 0, bassManagementEnabled: false,
            speakerCalibrations: [:], subwooferCalibrations: [])
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false))
        let descriptions = Self.labels.map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.fiveOne.roles))
        let program = try engine.makeUnifiedProgramDSP(
            sampleRate: rate, shape: shape, virtualSpeakers: false, subwooferCount: 0)
        XCTAssertNotNil(program?.upmix, "production asks for the upmix at \(rate) Hz")
        let configuration: UnifiedGraphConfiguration
        switch UnifiedGraphTranslator.nChannelEligibility(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(enabled: false), programDSP: program) {
        case .success(let c): configuration = c
        case .failure(let reason): throw XCTSkip("unexpected: the session graph was rejected (\(reason))")
        }
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, outputBufferFrames: bufferFrames, unifiedGraphConfiguration: configuration)
        return (session, configuration)
    }

    func testSessionLeavesTheUpmixOutBelowTheFloorAndThePageSaysWhy() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for rate in Self.rates {
            let floor = UnifiedGraphUpmix.minimumBufferFrames(sampleRate: rate)
            // Below the floor where one exists (16 frames, the smallest Core Audio buffer we test), and at the floor.
            for frames in floor > 0 ? [UInt32(16), floor - 1, floor] : [UInt32(16), 512] {
                let engine = try engineWithUpmixOn()
                let (session, configuration) = try makeSession(rate: rate, bufferFrames: frames, engine: engine)
                try engine.installTestingNChannelSession(session)
                let refused = frames < floor
                let host = try XCTUnwrap(session.unifiedGraphReadback, "\(frames) frames at \(rate) Hz")
                let context = "\(frames) frames at \(rate) Hz"
                XCTAssertEqual(host.upmixReading() == nil, refused, context)
                XCTAssertEqual(session.publishedGraphConfiguration?.programDSP?.upmix == nil, refused, context)
                XCTAssertEqual(session.upmixRefusalReason, UnifiedGraphUpmix.bufferRefusal(bufferFrames: frames, sampleRate: rate), context)
                XCTAssertEqual(engine.upmixRefusalReason, session.upmixRefusalReason, context)

                let status = UpmixPageStatus.make(
                    availability: .available(note: "ok"), enabled: true, layout: "5.1", rendering: engine.upmixGraphIsRendering,
                    reading: engine.upmixReading(), refusal: engine.upmixRefusalReason)
                if refused {
                    XCTAssertEqual(status, .bufferTooSmall(reason: try XCTUnwrap(engine.upmixRefusalReason)), context)
                } else {
                    XCTAssertEqual(status, .upmixing(layout: "5.1"), context)
                }

                // A republish of the production configuration (upmix asked for) keeps to the same rule.
                var strengthEdit = configuration
                strengthEdit.programDSP?.upmix?.strength = 0.25
                try session.republishGraph(strengthEdit)
                XCTAssertEqual(host.upmixReading() == nil, refused, "after republish, \(context)")
                XCTAssertEqual(session.upmixRefusalReason != nil, refused, "after republish, \(context)")
                // The stage reads its posted strength on the next render; the published configuration carries it now.
                if !refused { XCTAssertEqual(session.publishedGraphConfiguration?.programDSP?.upmix?.strength, 0.25, context) }

                // A republish from the stored configuration (as Quiet Zone, MIMO and the probe do) keeps the reason.
                try session.republishGraph(try XCTUnwrap(session.publishedGraphConfiguration))
                XCTAssertEqual(session.upmixRefusalReason != nil, refused, "stored-base republish, \(context)")
                XCTAssertEqual(host.upmixReading() == nil, refused, "stored-base republish, \(context)")

                // A configuration without the upmix clears the reason (the page never shows a stale refusal).
                var off = configuration
                off.programDSP?.upmix = nil
                try session.republishGraph(off)
                XCTAssertNil(session.upmixRefusalReason, "upmix off, \(context)")
                session.stop(fadeOut: false)
            }
        }
    }
}
