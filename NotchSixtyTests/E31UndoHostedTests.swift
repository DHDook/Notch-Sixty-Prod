import AppKit
import AudioToolbox
import SwiftUI
import XCTest
@testable import NotchSixty

/// E31 S7 part 3 (G2, G4, G15, G16): undo on the hosted pages. Each test shows the real page in a window, changes something
/// the way its cards do, and sends the menu's own Undo and Redo actions to that window.
@MainActor
final class E31UndoHostedTests: XCTestCase {
    private let flags = FeatureFlags()

    /// The flag's own default is what is tested (S7 part 4): no override.
    override func setUp() async throws { try requireGraduated(.signalPath) }
    override func tearDown() async throws {
        DriverPathForTests.release()
        flags.resetOverrides()
    }

    // MARK: Fixtures

    private func host<V: View>(_ view: V, height: CGFloat = 2_400) -> HostedPage {
        let page = HostedPage(view, size: CGSize(width: 1_280, height: height))
        // The app's event loop ends the undo manager's group after every event. A test's nested run loop never does (a bare
        // `UndoManager` behaves the same here), which would join every edit into one step; `EditHistory` groups its own steps.
        page.window.undoManager?.groupsByEvent = false
        return page
    }

    /// What Cmd-Z and Shift-Cmd-Z do: the Edit menu's action, sent to the window that shows the page.
    private func undo(_ page: HostedPage, file: StaticString = #filePath, line: UInt = #line) {
        send("undo:", page, file: file, line: line)
    }

    private func redo(_ page: HostedPage, file: StaticString = #filePath, line: UInt = #line) {
        send("redo:", page, file: file, line: line)
    }

    private func send(_ action: String, _ page: HostedPage, file: StaticString, line: UInt) {
        XCTAssertTrue(NSApp.sendAction(Selector((action)), to: page.window, from: nil), "\(action) not handled", file: file, line: line)
        page.settle()
    }

    private func shows(_ text: String, on page: HostedPage) -> Int {
        page.selectableTexts.filter { $0.text.contains(text) }.count
    }

    /// Lets asynchronous edits and undos finish, then lets the page catch up.
    private func wait(_ page: HostedPage, until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() {
            try await Task.sleep(for: .milliseconds(50))
            page.hosting.layoutSubtreeIfNeeded()
        }
        page.settle()
    }

    // MARK: Speakers: the graph that plays (G2)

    func testUndoOnTheSpeakersPagePutsBackTheGraphThatWasPlayingAtEveryRate() async throws {
        try requireGraduated(.clockSync)
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in SignalPathFixtures.rates {
            let run = try ClockSyncEndToEndTests.start(rate: rate)
            let engine = run.engine
            defer { engine.removeTestingNChannelSession() }
            let rig = try OfflineSetupRig(rate: rate)
            defer { rig.tearDown() }
            let profiles = ProductProfileController(engine: engine, storageURL: rig.root.appendingPathComponent("hosted.json"))
            try profiles.applySelectedLayersNow()
            let graph = try XCTUnwrap(run.session.unifiedGraphReadback)
            let page = host(ProductionSpeakersView(engine: engine, profiles: profiles), height: 4_000)
            XCTAssertNotNil(page.window.undoManager)
            XCTAssertTrue(graph.waitForDeferredBuilds())
            let start = graph.currentSpec

            func edit(_ change: (inout RoutedWay) -> Void) throws {
                var routing = try XCTUnwrap(engine.speakerRoutingConfiguration)
                change(&routing.speakers[1].ways[1])
                // The path every production edit uses: it stores the routing with the system as well (E39 S6d).
                try profiles.replaceSelectedSystemSpeakerRouting(routing)
                page.settle()
                XCTAssertTrue(graph.waitForDeferredBuilds())
            }
            try edit { $0.trimDB = -4 }
            let trimmed = graph.currentSpec
            XCTAssertNotEqual(trimmed, start, "\(rate)")
            try edit { $0.limiter?.ceilingDB = -9 }
            let limited = graph.currentSpec
            XCTAssertNotEqual(limited, trimmed, "\(rate)")
            XCTAssertEqual(page.window.undoManager?.undoActionName, "Speaker Protection")

            // With groups an undo is one setup change (E39 S6h), which finishes after the menu action returns.
            func committed(_ send: () -> Void) async {
                let revision = profiles.setupChangeStatus.revision
                send()
                guard FeatureFlags().isEnabled(.multiDAC) else { return }
                for _ in 0..<500 where profiles.setupChangeStatus.revision == revision {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertNil(profiles.setupChangeStatus.failure, "\(rate)")
                page.settle()
            }

            await committed { undo(page) }
            XCTAssertTrue(graph.waitForDeferredBuilds())
            XCTAssertEqual(graph.currentSpec, trimmed, "\(rate)")
            await committed { undo(page) }
            XCTAssertTrue(graph.waitForDeferredBuilds())
            XCTAssertEqual(graph.currentSpec, start, "\(rate)")
            XCTAssertEqual(page.window.undoManager?.canUndo, false)
            await committed { redo(page) }
            await committed { redo(page) }
            XCTAssertTrue(graph.waitForDeferredBuilds())
            XCTAssertEqual(graph.currentSpec, limited, "\(rate)")
        }
    }

    // MARK: Routing editor (G4, G15)

    private func way(_ channel: UInt32) -> RoutedWay {
        var way = RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: channel))
        way.name = "Way \(channel)"
        return way
    }

    private func routing(_ names: [String]) -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(
            enabled: false,
            speakers: names.enumerated().map { index, name in
                RoutedSpeaker(name: name, source: RoutingSource(kind: .program, index: index), ways: [way(UInt32(index))])
            })
    }

    /// The routing editor is on the page in the layout with every card (the other layout folds it away until it is used).
    func testTheRoutingEditorShowsTheRoutingAnUndoPutBack() throws {
        flags.setEnabled(false, for: .systemPages)
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        XCTAssertNil(rig.engine.speakerRoutingConfiguration)
        let page = host(ProductionSpeakersView(engine: rig.engine, profiles: rig.profiles), height: 4_000)
        // Every way in the editor has one trim field.
        func ways() -> Int { page.controls(of: .textField).filter { $0.label == "Trim dB" }.count }
        XCTAssertEqual(ways(), 0)

        try rig.engine.replaceSpeakerRoutingConfiguration(routing(["Alpha"]))
        page.settle()
        XCTAssertEqual(ways(), 1, page.outline)
        try rig.engine.replaceSpeakerRoutingConfiguration(routing(["Alpha", "Bravo"]))
        page.settle()
        XCTAssertEqual(ways(), 2)

        undo(page)
        XCTAssertEqual(ways(), 1)
        undo(page)
        XCTAssertNil(rig.engine.speakerRoutingConfiguration)
        XCTAssertEqual(ways(), 0, "there is no routing now, so the editor shows none")
        redo(page)
        XCTAssertEqual(ways(), 1)
    }

    /// Where the page shows a refusal; the notification is posted here as `EditHistory` posts it (a real refused step is in
    /// `testAnUndoTheMicrophoneRefusesKeepsTheModeAndIsShownOnTheOpenTab`).
    func testARefusedUndoIsShownOnceOnTheSpeakersPageInBothLayouts() throws {
        for ownedLayout in [true, false] {
            flags.setEnabled(ownedLayout, for: .systemPages)
            let rig = try OfflineSetupRig(rate: 48_000)
            defer { rig.tearDown() }
            let page = host(ProductionSpeakersView(engine: rig.engine, profiles: rig.profiles), height: 4_000)
            announceRefusal()
            page.settle()
            XCTAssertEqual(shows(Self.refusal, on: page), 1, "owned layout \(ownedLayout): \(page.selectableTexts.map(\.text))")
            // The next edit takes the message away.
            try rig.engine.replaceSpeakerRoutingConfiguration(routing(["Alpha"]))
            page.settle()
            XCTAssertEqual(shows(Self.refusal, on: page), 0)
        }
    }

    private static let refusal = "Could not undo Speaker Protection"

    /// The message `EditHistory` posts when a page refuses a step (its own tests cover when it does).
    private func announceRefusal() {
        NotificationCenter.default.post(
            name: .editHistoryRefused, object: nil, userInfo: ["reason": "\(Self.refusal): test. The current value is kept."])
    }

    // MARK: Active Acoustics and Playback Adaptation (G15, G16)

    private struct InputCatalog: InputDeviceCataloging {
        func inputDevices() throws -> [AudioInputDevice] {
            [AudioInputDevice(
                deviceID: 22, uid: "mic", name: "Mic", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)])]
        }
    }

    private struct Permission: MicrophonePermissionRequesting, Sendable {
        func currentStatus() -> MicrophonePermissionStatus { .authorized }
        func requestAccess() async -> MicrophonePermissionStatus { .authorized }
    }

    private struct MicrophoneBusy: LocalizedError { var errorDescription: String? { "The microphone is in use." } }

    /// The microphone monitor, faked at its transport boundary: it counts starts and stops and can refuse to start.
    private final class Microphone {
        var starts = 0
        var stops = 0
        var busy = false
    }

    private final class FakeMonitor: AmbientMonitorTransporting {
        let sampleRate = 48_000.0
        let microphone: Microphone
        init(_ microphone: Microphone) { self.microphone = microphone }
        func start() throws {
            if microphone.busy { throw MicrophoneBusy() }
            microphone.starts += 1
        }
        func stop() { microphone.stops += 1 }
        func readAvailableFrames(maximumFrames: Int) throws -> [Float] { [] }
        func discardBufferedFrames() {}
    }

    private struct Acoustics {
        let engine: AudioIOEngine
        let calibration: RoomCorrectionCalibrationController
        let projects: RoomCorrectionProjectController
        let ambient: AmbientCompensationController
        let quietZone: ActiveQuietZoneController
        let microphone: Microphone

        @MainActor func adaptationPage() -> ProductionPlaybackAdaptationView {
            ProductionPlaybackAdaptationView(
                engine: engine, ambient: ambient, quietZone: quietZone, microphone: calibration, projects: projects)
        }

        @MainActor func activePage(_ tab: ActiveAcousticsTab) -> ProductionActiveAcousticsWorkspace {
            ProductionActiveAcousticsWorkspace(
                engine: engine, ambient: ambient, quietZone: quietZone,
                adaptiveQuietZone: AdaptiveQuietZoneShadow(quietZone: quietZone, ambient: ambient),
                feedForwardSurvey: QuietZoneFeedForwardSurveyController(quietZone: quietZone, calibration: calibration),
                feedForwardShadow: QuietZoneFeedForwardShadow(), feedForwardArming: nil, mimoTreatment: nil,
                microphone: calibration, projects: projects, initialTab: tab)
        }
    }

    private func acoustics() -> Acoustics {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        _ = profiles.saveCurrentSystemProfile(named: "Desk")
        let calibration = RoomCorrectionCalibrationController(
            engine: engine, inputCatalog: InputCatalog(), permissionClient: Permission())
        calibration.prepareForUse()
        calibration.selectInput(uid: "mic")
        let projects = RoomCorrectionProjectController(
            profiles: profiles, store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("rc", isDirectory: true)))
        let microphone = Microphone()
        let ambient = AmbientCompensationController(
            engine: engine, profiles: profiles, microphone: calibration, projects: projects,
            transportFactory: { _, _ in FakeMonitor(microphone) })
        return Acoustics(
            engine: engine, calibration: calibration, projects: projects, ambient: ambient,
            quietZone: ActiveQuietZoneController(engine: engine, profiles: profiles, ambient: ambient), microphone: microphone)
    }

    private func assertNothingArmed(_ rig: Acoustics, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(rig.quietZone.arm.isArmed, file: file, line: line)
        XCTAssertFalse(rig.quietZone.configuration.enabled, file: file, line: line)
    }

    func testUndoOfThePlaybackAdaptationModeStopsAndStartsTheMicrophone() throws {
        for onItsOwnPage in [true, false] {
            let rig = acoustics()
            let page = onItsOwnPage ? host(rig.adaptationPage()) : host(rig.activePage(.ambientAnalysis))
            XCTAssertEqual(rig.ambient.playbackAdaptationMode, .off)
            XCTAssertTrue(page.selectSegment(ActiveAcousticsPlaybackAdaptationMode.musicFocus.displayName), page.outline)
            XCTAssertEqual(rig.ambient.playbackAdaptationMode, .musicFocus)
            XCTAssertEqual(rig.microphone.starts, 1)
            XCTAssertEqual(page.window.undoManager?.undoActionName, "Playback Adaptation")

            undo(page)
            XCTAssertEqual(rig.ambient.playbackAdaptationMode, .off)
            XCTAssertEqual(rig.microphone.stops, 1, "off releases the microphone")
            XCTAssertEqual(rig.ambient.monitorStatus, .stopped)
            XCTAssertEqual(rig.ambient.appliedTarget, .unity)

            redo(page)
            XCTAssertEqual(rig.ambient.playbackAdaptationMode, .musicFocus)
            XCTAssertEqual(rig.microphone.starts, 2, "and redo listens again")
            assertNothingArmed(rig)
            try rig.ambient.setPlaybackAdaptationMode(.off)
        }
    }

    /// Undo back to a listening mode while another app holds the microphone: refused, Off stays, and the page says so.
    func testAnUndoTheMicrophoneRefusesKeepsTheModeAndIsShownOnTheOpenTab() throws {
        for tab in [nil, ActiveAcousticsTab.ambientAnalysis, .quietZone, .roomTreatment] {
            let rig = acoustics()
            try rig.ambient.setPlaybackAdaptationMode(.musicFocus)
            let page = tab.map { host(rig.activePage($0)) } ?? host(rig.adaptationPage())
            try rig.ambient.setPlaybackAdaptationMode(.off)
            page.settle()
            rig.microphone.busy = true
            undo(page)
            XCTAssertEqual(rig.ambient.playbackAdaptationMode, .off, "\(String(describing: tab))")
            XCTAssertEqual(shows("Could not undo Playback Adaptation", on: page), 1,
                           "\(String(describing: tab)): \(page.selectableTexts.map(\.text))")
            XCTAssertEqual(page.window.undoManager?.canUndo, false)
            assertNothingArmed(rig)
        }
    }

    func testUndoOfQuietZoneSettingsOnItsTabNeverArms() throws {
        let rig = acoustics()
        let page = host(rig.activePage(.quietZone))
        let start = rig.quietZone.configuration
        var edited = start
        edited.maximumAggregateSourcePeakDBFS -= 3
        try rig.quietZone.replaceConfiguration(edited)
        page.settle()
        XCTAssertEqual(page.window.undoManager?.undoActionName, "Quiet Zone Settings")
        undo(page)
        XCTAssertEqual(rig.quietZone.configuration, start)
        redo(page)
        XCTAssertEqual(rig.quietZone.configuration, edited)
        assertNothingArmed(rig)
    }

    // MARK: Headphones and Room Correction (G2)

    /// Headphones undo covers the unsaved draft (G3), so what plays must not move with it.
    func testUndoOnTheHeadphonesPageChangesTheDraftAndNotTheGraph() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = host(ProductionHeadphoneWorkspace(engine: rig.engine, profiles: rig.profiles, calibration: rig.calibration))
        page.settle()
        let saved = rig.profiles.selectedSystemProfile?.state.headphoneDeviceProfile
        func states() -> [String] { page.controls(of: .toggle).map(\.value) }
        let start = states()
        XCTAssertTrue(page.flip(page.controls(of: .toggle).first), page.outline)
        XCTAssertNotEqual(states(), start)
        XCTAssertEqual(page.window.undoManager?.canUndo, true)
        undo(page)
        XCTAssertEqual(states(), start)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.headphoneDeviceProfile, saved)
    }

    // MARK: Plug-in rack (G2)

    func testSeveralRackEditsUndoOneByOneOnThePluginPage() async throws {
        let identity = AudioUnitComponentIdentity(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_LowPassFilter,
            componentManufacturer: kAudioUnitManufacturer_Apple)
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let product = ProductController(audioEngine: rig.engine)
        let format = try product.audioEngine.audioUnitRackProcessingFormatForMutation()
        product.audioUnitHost.scan(format: format)
        guard product.audioUnitHost.descriptor(for: identity) != nil else {
            throw XCTSkip("Apple Low Pass Audio Unit is not registered on this runner.")
        }
        _ = try await product.mutateAudioUnitRack(.install(component: identity, slot: 0, initiallyBypassed: false))
        let rack = product.audioUnitHost
        let start = rack.rackConfiguration
        let page = host(ProductionPluginWorkspace(product: product))
        try await wait(page) { !page.controls(of: .toggle).isEmpty }

        // The page's own "Bypass rack" switch, twice.
        XCTAssertTrue(page.flip(page.controls(of: .toggle).first), page.outline)
        try await wait(page) { rack.rackConfiguration != start }
        let bypassed = rack.rackConfiguration
        XCTAssertTrue(AudioUnitRackBypass.isBypassed(bypassed))
        XCTAssertTrue(page.flip(page.controls(of: .toggle).first))
        try await wait(page) { rack.rackConfiguration != bypassed }
        XCTAssertEqual(rack.rackConfiguration, start)

        undo(page)
        try await wait(page) { rack.rackConfiguration != start }
        XCTAssertEqual(rack.rackConfiguration, bypassed)
        XCTAssertEqual(page.window.undoManager?.canUndo, true, "the first edit is still there")
        undo(page)
        try await wait(page) { rack.rackConfiguration != bypassed }
        XCTAssertEqual(rack.rackConfiguration, start)
        redo(page)
        try await wait(page) { rack.rackConfiguration != start }
        XCTAssertEqual(rack.rackConfiguration, bypassed)
    }

    func testARefusedUndoIsShownOnTheOtherPages() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let product = ProductController(audioEngine: rig.engine)
        let pages: [(String, HostedPage)] = [
            ("Room Correction", host(ProductionRoomCorrectionWorkspace(
                engine: rig.engine, calibration: product.calibration, projects: product.roomCorrectionProjects, profiles: rig.profiles))),
            ("Plug-ins", host(ProductionPluginWorkspace(product: product))),
        ]
        announceRefusal()
        for (name, page) in pages {
            page.settle()
            XCTAssertEqual(shows(Self.refusal, on: page), 1, "\(name): \(page.selectableTexts.map(\.text))")
        }
    }

    /// G35: the Dynamics page as the window builds it. The page's own switch makes the step; a Bluetooth headset at 32 kHz then
    /// becomes the output, where the dynamic EQ frequency the step carries is above Nyquist, so its undo is refused.
    func testAnUndoTheRateRefusesIsShownOnTheDynamicsPage() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let engine = rig.engine
        let product = ProductController(audioEngine: engine)
        var high = engine.dynamicsConfiguration
        high.dynamicEQ.bands = [DynamicEQBandConfiguration(frequencyHz: 18_000)]
        try engine.replaceDynamicsConfiguration(high)
        let page = host(ProductionDynamicsPage(
            engine: engine, reference: product.reference, profiles: rig.profiles, openEqualizer: {}), height: 1_000)
        page.settle()
        for index in page.controls(of: .toggle).indices where engine.dynamicsConfiguration == high {
            page.flip(page.controls(of: .toggle)[index])
        }
        let edited = engine.dynamicsConfiguration
        XCTAssertNotEqual(edited, high, page.outline)
        XCTAssertEqual(page.window.undoManager?.canUndo, true)

        let headset = AudioOutputDevice(
            deviceID: 9_751, uid: "e31-headset", name: "Headset", nominalSampleRate: 32_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 32_000, maximum: 32_000)], outputChannelCount: 2)
        let session = try CoreAudioTransportSession(testingSelectedOutput: headset, sampleRate: 32_000)
        defer { session.stop(fadeOut: false) }
        engine.transport.setSession(session)
        undo(page)
        XCTAssertEqual(engine.dynamicsConfiguration, edited, "the current value is kept")
        XCTAssertEqual(shows("Could not undo", on: page), 1, "\(page.selectableTexts.map(\.text))")
        XCTAssertEqual(page.window.undoManager?.canUndo, false)

        // The next change takes the message away.
        engine.transport.setSession(nil)
        var next = edited
        next.dynamicEQ.bands = []
        try engine.replaceDynamicsConfiguration(next)
        page.settle()
        XCTAssertEqual(shows("Could not undo", on: page), 0)
    }
}
