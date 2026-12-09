import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E14 S3 (`e14.upmixer`): the Upmixer page. Status for every state, the capability text for each class and layout, the
/// sidebar row and its flag, the controller through the production engine (strength reaches the stage parameter), and the
/// page at the two reference window sizes (AGENTS.md section 13).
@MainActor
final class UpmixerPageTests: XCTestCase {
    private let flags = FeatureFlags()
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("upmixer-page-\(UUID().uuidString)")
    }

    override func tearDown() {
        flags.resetOverrides()
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func arrangement(
        layout: OutputProgramLayout, channels: Int, bass: BassHandling = .fullRange, subs: Int = 0
    ) -> SystemArrangement {
        SystemSetupArrangementPlanner.arrangement(
            deviceUID: "upmix-dac", detectedChannelCount: 16, channelsInUse: channels,
            choices: .init(layout: layout, bass: bass, subwooferCount: subs, receiverBass: .undeclared))
    }

    private func reading(_ state: UnifiedGraphUpmixReading.State, passMix: Float = 0) -> UnifiedGraphUpmixReading {
        UnifiedGraphUpmixReading(
            state: state, strength: 0.5, passMix: passMix, latencyFrames: 1_024, laneCount: 6, passEngagements: 0)
    }

    // MARK: Status

    func testStatusForEveryState() {
        let usable = CapabilityAvailability.available(note: "ok")
        func make(_ availability: CapabilityAvailability? = usable, enabled: Bool = true, rendering: Bool = true,
                  reading: UnifiedGraphUpmixReading? = nil, refusal: String? = nil) -> UpmixPageStatus {
            UpmixPageStatus.make(
                availability: availability, enabled: enabled, layout: "5.1", rendering: rendering, reading: reading,
                refusal: refusal)
        }
        XCTAssertEqual(make(nil), .noSystem)
        XCTAssertEqual(
            make(.unavailable(reason: "No.", fix: "Fix it.")), .unavailable(reason: "No.", fix: "Fix it."))
        XCTAssertEqual(make(.unavailable(reason: "No.", fix: "Fix it.")).text, "No. Fix it.")
        XCTAssertEqual(make(enabled: false, rendering: false), .off(layout: "5.1"))
        XCTAssertEqual(make(rendering: false), .waitingForPlayback(layout: "5.1"))
        XCTAssertEqual(make(reading: nil), .notInGraph(layout: "5.1"))
        XCTAssertEqual(make(reading: reading(.upmixing)), .upmixing(layout: "5.1"))
        XCTAssertEqual(make(reading: reading(.toPassThrough)), .passingThrough)
        XCTAssertEqual(make(reading: reading(.passingThrough, passMix: 1)), .passingThrough)
        XCTAssertEqual(make(reading: reading(.toUpmix, passMix: 0.8)), .passingThrough)
        XCTAssertEqual(make(reading: reading(.toUpmix, passMix: 0.2)), .upmixing(layout: "5.1"))
        XCTAssertEqual(make(reading: nil, refusal: "Too small."), .bufferTooSmall(reason: "Too small."))
        XCTAssertEqual(make(enabled: false, rendering: false, refusal: "Too small."), .off(layout: "5.1"))
        for status in [UpmixPageStatus.noSystem, .off(layout: "5.1"), .waitingForPlayback(layout: "5.1"),
                       .notInGraph(layout: "5.1"), .bufferTooSmall(reason: "Too small."), .upmixing(layout: "5.1"),
                       .passingThrough] {
            XCTAssertFalse(status.text.isEmpty)
            XCTAssertFalse(status.symbol.isEmpty)
        }
        XCTAssertTrue(UpmixPageStatus.upmixing(layout: "7.1.4").text.contains("7.1.4"))
    }

    // MARK: Capability text

    func testCapabilityTextForEachClassAndLayout() {
        let stereo = arrangement(layout: .stereo, channels: 2)
        XCTAssertEqual(stereo.arrangementClass, .b)
        for layout in [OutputProgramLayout.fiveOne, .sevenOneFour] {
            let a = arrangement(layout: layout, channels: layout.roles.count)
            XCTAssertEqual(a.arrangementClass, .a)
            let off = SystemCapabilityMatrix.evaluate(.upmixer, arrangement: a, upmixer: .off)
            let on = SystemCapabilityMatrix.evaluate(.upmixer, arrangement: a, upmixer: .on)
            guard case .available(let offNote) = off, case .available(let onNote) = on else {
                return XCTFail("a wide class A layout is available")
            }
            XCTAssertTrue(offNote.contains("off"), offNote)
            XCTAssertTrue(offNote.contains(layout.displayName))
            XCTAssertTrue(onNote.hasPrefix("On"), onNote)
            XCTAssertNotEqual(offNote, onNote)
            if case .unavailable(let reason, _) = SystemCapabilityMatrix.evaluate(.upmixer, arrangement: a, upmixer: .unreleased) {
                XCTAssertTrue(reason.contains("not switched on"))
            } else { XCTFail("flag off is unavailable") }
        }
        // A class A stereo layout has no other speakers.
        let stereoA = SystemSetupArrangementPlanner.arrangement(
            deviceUID: "upmix-dac", detectedChannelCount: 16, channelsInUse: 3,
            choices: .init(layout: .stereo, bass: .dspToSubOutputs, subwooferCount: 1, receiverBass: .undeclared))
        XCTAssertEqual(stereoA.arrangementClass, .a)
        guard case .unavailable(let reason, let fix) = SystemCapabilityMatrix.evaluate(.upmixer, arrangement: stereoA) else {
            return XCTFail("stereo class A is unavailable")
        }
        XCTAssertTrue(reason.contains("stereo layout"))
        XCTAssertNotNil(fix)
        // Two-channel classes name the receiver or the output device.
        for a in [stereo, arrangement(layout: .fiveOne, channels: 2, bass: .downstreamReceiver, subs: 1)] {
            XCTAssertNotEqual(a.arrangementClass, .a)
            XCTAssertFalse(SystemCapabilityMatrix.evaluate(.upmixer, arrangement: a).isUsable)
        }
    }

    func testCapabilityRowsReadTheSavedSettingAndTheFlag() throws {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        try profiles.replaceSelectedSystemArrangement(arrangement(layout: .fiveOne, channels: 6))
        func note(_ setting: UpmixerSetting) -> String? {
            SystemCapabilityText.rows([.upmixer], profile: profiles.selectedSystemProfile, deviceChannelCount: 6, upmixer: setting)
                .first?.availability.text
        }
        XCTAssertTrue(note(.unreleased)?.contains("not switched on") == true)
        XCTAssertTrue(note(.off)?.contains("Available and off") == true)
        XCTAssertTrue(note(.on)?.hasPrefix("On") == true, note(.on) ?? "nil")
        // The Speakers-page card reads the engine's live setting: the row gains the link only while usable.
        try engine.setUpmixEnabled(true)
        XCTAssertTrue(engine.playbackControlConfiguration.upmixEnabled)
    }

    // MARK: Sidebar

    func testSidebarRowSitsBetweenDynamicsAndMetersOnlyWithTheFlag() {
        func rows(_ flag: Bool, design: Bool = false) -> [ProductionSection] {
            ProductionSection.sidebarGroups(designLanguage: design, upmixer: flag).first { $0.title == "Playback" }?.sections ?? []
        }
        for design in [false, true] {
            XCTAssertFalse(rows(false, design: design).contains(.upmixer))
            let on = rows(true, design: design)
            let upmixer = on.firstIndex(of: .upmixer)
            XCTAssertEqual(upmixer, on.firstIndex(of: .dynamics).map { $0 + 1 })
            XCTAssertEqual(upmixer.map { on[$0 + 1] }, .meters)
        }
        XCTAssertEqual(ProductionSection.upmixer.title, "Upmixer")
        XCTAssertTrue(InterfaceMode.simple.shows(.upmixer), "a setting, not an expert tool")
    }

    // MARK: Speakers on the plan

    func testSpeakerRolesForEveryLayout() {
        for layout in OutputProgramLayout.allCases {
            let speakers = UpmixSpeakerPlan.roles(for: layout)
            XCTAssertEqual(speakers.map(\.role), layout.roles)
            XCTAssertEqual(speakers.filter { $0.share == .front }.count, 2)
            XCTAssertEqual(speakers.filter { $0.share == .centre }.count, layout.roles.contains(.frontCenter) ? 1 : 0)
            XCTAssertEqual(speakers.filter { $0.share == .none }.map(\.role), layout.containsLFE ? [.lowFrequencyEffects] : [])
            XCTAssertEqual(speakers.filter(\.isHeight).count, layout.heightChannelCount)
            let ambience = speakers.filter { $0.share == .ambience }.count
            XCTAssertEqual(ambience, layout.roles.count - 2 - (layout.roles.contains(.frontCenter) ? 1 : 0) - (layout.containsLFE ? 1 : 0))
            for speaker in speakers { XCTAssertTrue((0...1).contains(speaker.x) && (0...1).contains(speaker.y)) }
            XCTAssertEqual(Set(speakers.map(\.id)).count, speakers.count)
        }
    }

    // MARK: Controller through the production engine

    private func makeController(layout: OutputProgramLayout = .fiveOne, channels: Int = 6)
        throws -> (AudioIOEngine, ProductProfileController, UpmixController) {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("p-\(UUID().uuidString).json"))
        try profiles.replaceSelectedSystemArrangement(arrangement(layout: layout, channels: channels))
        return (engine, profiles, UpmixController(engine: engine, profiles: profiles))
    }

    func testStrengthAndSwitchReachTheStageParameters() throws {
        let (engine, profiles, controller) = try makeController(layout: .sevenOneFour, channels: 12)
        XCTAssertFalse(controller.enabled)
        XCTAssertEqual(controller.strength, PlaybackControlConfiguration.defaultUpmixStrength)
        XCTAssertEqual(controller.status, .off(layout: "7.1.4"))
        controller.setEnabled(true)
        controller.setStrength(0.8)
        XCTAssertNil(controller.lastError)
        XCTAssertTrue(engine.playbackControlConfiguration.upmixEnabled)
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.sevenOneFour.roles))
        let plan = try XCTUnwrap(UnifiedGraphUpmix.plan(
            flagEnabled: true, playback: engine.playbackControlConfiguration, shape: shape, virtualSpeakers: false, measuring: false))
        XCTAssertEqual(plan.params[0], 0.8, "strength is parameter 0 of the stage")
        XCTAssertEqual(controller.status, .waitingForPlayback(layout: "7.1.4"), "nothing renders in a unit test")
        // Out of range clamps; a non-number goes to the default.
        controller.setStrength(7)
        XCTAssertEqual(engine.playbackControlConfiguration.upmixStrength, 1)
        controller.setStrength(.nan)
        XCTAssertEqual(engine.playbackControlConfiguration.upmixStrength, PlaybackControlConfiguration.defaultUpmixStrength)
        controller.setEnabled(false)
        XCTAssertNil(UnifiedGraphUpmix.plan(
            flagEnabled: true, playback: engine.playbackControlConfiguration, shape: shape, virtualSpeakers: false, measuring: false))
        XCTAssertThrowsError(try engine.setUpmixStrength(1.5)) {
            XCTAssertEqual($0 as? PlaybackControlConfigurationError, .invalidUpmixStrength(1.5))
        }
        _ = profiles
    }

    func testUnavailableSystemCannotBeEdited() throws {
        let (_, _, controller) = try makeController(layout: .stereo, channels: 2)
        XCTAssertFalse(controller.canEdit)
        guard case .unavailable = controller.status else { return XCTFail("a stereo system has nothing to upmix to") }
        XCTAssertTrue(controller.speakers.count == 2)
    }

    // MARK: Fake engine

    @MainActor
    private final class FakeUpmixEngine: UpmixEngine {
        var upmixEnabled = false
        var upmixStrength = 0.5
        var upmixGraphIsRendering = true
        var outputChannelCount = 6
        var reading: UnifiedGraphUpmixReading?
        var upmixRefusalReason: String?
        var failing = false
        func setUpmixEnabled(_ enabled: Bool) throws {
            if failing { throw LiveNChannelTransportError.configurationChangeRequiresRestart }
            upmixEnabled = enabled
        }
        func setUpmixStrength(_ value: Double) throws { upmixStrength = value }
        func upmixReading() -> UnifiedGraphUpmixReading? { reading }
    }

    func testControllerStatusFollowsTheEnginesReadbackAndShowsRefusals() throws {
        let fake = FakeUpmixEngine()
        let profiles = ProductProfileController(
            engine: AudioIOEngine(), storageURL: root.appendingPathComponent("fake.json"))
        try profiles.replaceSelectedSystemArrangement(arrangement(layout: .fiveOne, channels: 6))
        let controller = UpmixController(engine: fake, profiles: profiles)
        XCTAssertEqual(controller.status, .off(layout: "5.1"))
        controller.setEnabled(true)
        XCTAssertEqual(controller.status, .notInGraph(layout: "5.1"))
        fake.reading = reading(.upmixing)
        XCTAssertEqual(controller.status, .upmixing(layout: "5.1"))
        fake.reading = reading(.passingThrough, passMix: 1)
        XCTAssertEqual(controller.status, .passingThrough)
        fake.reading = nil
        let reason = try XCTUnwrap(UnifiedGraphUpmix.bufferRefusal(bufferFrames: 64, sampleRate: 384_000))
        fake.upmixRefusalReason = reason
        XCTAssertEqual(controller.status, .bufferTooSmall(reason: reason), "G7: the page names the buffer floor")
        XCTAssertEqual(controller.status.text, reason)
        fake.upmixGraphIsRendering = false
        XCTAssertEqual(controller.status, .waitingForPlayback(layout: "5.1"))
        fake.failing = true
        controller.setEnabled(false)
        XCTAssertNotNil(controller.lastError)
        XCTAssertTrue(fake.upmixEnabled, "a refused change leaves the setting")
    }

    func testTypedPercentParsing() {
        XCTAssertEqual(UpmixerCard.strength(fromPercentText: "35"), 0.35)
        XCTAssertEqual(UpmixerCard.strength(fromPercentText: " 120 "), 1)
        XCTAssertEqual(UpmixerCard.strength(fromPercentText: "-5"), 0)
        XCTAssertNil(UpmixerCard.strength(fromPercentText: "abc"))
        XCTAssertEqual(UpmixerCard.percentText(0.5), "50")
    }

    // MARK: Page and screen fit

    func testPageHasLabelledControlsAndFitsBothReferenceSizes() throws {
        for (layout, channels) in [(OutputProgramLayout.nineOneSix, 16), (.fiveOne, 6)] {
            let engine = AudioIOEngine()
            let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("page-\(layout.rawValue).json"))
            try profiles.replaceSelectedSystemArrangement(arrangement(layout: layout, channels: channels))
            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                let page = HostedPage(ProductionUpmixerView(engine: engine, profiles: profiles), size: size)
                // The harness reaches switches by kind and text fields by placeholder; the slider is drawn by the design
                // slider and is not an NSSlider here (as on the Speakers page), so the strength entry stands for it.
                XCTAssertNotNil(page.controls(of: .toggle).first, "the on/off switch; found: \(page.controls.map { $0.kind.rawValue + ":" + $0.searchText })")
                XCTAssertNotNil(page.field("Percent"), "typed entry")
                for control in page.controls where control.view.frame.width > 0 {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.identifier) left of the page")
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.identifier) past the page width at \(layout)")
                }
            }
        }
    }
}
