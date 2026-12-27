import XCTest
@testable import NotchSixty

/// E38 S25: the Dashboard banner hides per system after a finished setup or a dismissal, Speakers exposes both launch
/// actions, and the Simple setup says plainly what a two-channel output does with bass.
final class SystemSetupBannerTests: XCTestCase {
    private func store() -> SystemSetupBannerStore {
        let suite = "n60.test.banner.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return SystemSetupBannerStore(defaults: defaults)
    }

    private func availability(_ store: SystemSetupBannerStore, system: UUID?) -> SystemSetupEntryPolicy.Availability {
        SystemSetupEntryPolicy.availability(
            outputName: "Speakers", outputUID: "uid", state: nil, calibration: .notCalibrated,
            bannerHidden: store.isHidden(systemID: system))
    }

    func testBannerShowsUntilSetupFinishesOrIsDismissedAndOnlyForThatSystem() {
        let store = store()
        let a = UUID(), b = UUID()
        XCTAssertEqual(availability(store, system: a), .offer)
        store.markFinished(systemID: a)
        XCTAssertEqual(availability(store, system: a), .hidden, "a finished setup hides the banner")
        XCTAssertEqual(availability(store, system: b), .offer, "a different system shows it again")
        store.dismiss(systemID: b)
        XCTAssertEqual(availability(store, system: b), .hidden, "a dismissed banner stays hidden")
        XCTAssertEqual(availability(store, system: nil), .offer)
        store.dismiss(systemID: nil)
        XCTAssertEqual(availability(store, system: nil), .hidden)
    }

    /// Owner's report: a finished and saved Simple setup left the banner up. Saving selects a new saved system, so the
    /// mark has to be on that one.
    @MainActor
    func testSavingASimpleSetupHidesTheBannerForTheSystemSelectedAfterwards() throws {
        let store = store()
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        let model = rig.model
        model.bannerStore = store
        let before = rig.profiles.selectedSystemProfileID
        model.begin(preset: .simple)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.next()
        model.chooseSimpleSpeakers(withSub: false)
        model.next()
        model.skip()
        XCTAssertEqual(model.step, .save, model.message ?? "")
        XCTAssertEqual(availability(store, system: rig.profiles.selectedSystemProfileID), .offer, "not finished yet")
        model.save()
        XCTAssertNotNil(model.summary, model.message ?? "")
        let after = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        XCTAssertNotEqual(after, before, "saving selects a new saved system")
        XCTAssertEqual(availability(store, system: after), .hidden)
    }

    func testSpeakersPageOffersSimpleAndFullSetup() {
        var launched: [String] = []
        let both = SystemSetupLaunchActions(startSimple: { launched.append("simple") }, startFull: { launched.append("full") })
        XCTAssertEqual(both.items.map(\.title), ["Simple setup", "Full setup"])
        both.items.forEach { $0.action() }
        XCTAssertEqual(launched, ["simple", "full"])
        XCTAssertEqual(SystemSetupLaunchActions(startSimple: nil, startFull: {}).items.map(\.title), ["Full setup"])
    }

    func testTwoChannelOutputSaysMonoBassPlainly() {
        XCTAssertEqual(SystemSetupSimpleWording.subOptionLabel(channelCount: 2), "Stereo + mono bass")
        XCTAssertEqual(SystemSetupSimpleWording.subOptionLabel(channelCount: 4), "Stereo + sub")
        XCTAssertTrue(SystemSetupSimpleWording.crossoverCaption(channelCount: 2).contains("summed to mono"))
        XCTAssertTrue(SystemSetupSimpleWording.crossoverCaption(channelCount: 4).contains("subwoofer"))
        XCTAssertTrue(SystemSetupSimpleWording.monoBassExplanation.contains("both speakers"))
    }
}
