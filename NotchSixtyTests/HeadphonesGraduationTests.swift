import SwiftUI
import XCTest
@testable import NotchSixty

/// E13 S13: `e13.headphones-page` graduated. End to end through production wiring (the shipped controller, the engine,
/// the linked-device selector and the hosted page) with no flag override, plus the flags-off path. Graduated means
/// available: nothing here arms anything.
@MainActor
final class HeadphonesGraduationTests: XCTestCase {
    private let flags = FeatureFlags()

    override func setUp() {
        super.setUp()
        flags.resetOverrides()
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func skipWhenGraduatedFlagsAreForcedOff() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the nightly flags-off matrix forces graduated flags off; testFlagsOffPath covers that path")
    }

    func testFlagIsGraduatedInReleaseAndDebugAndALaunchArgumentTurnsItOff() {
        XCTAssertTrue(FeatureFlag.all.contains(.headphonesPage))
        XCTAssertTrue(FeatureFlag.headphonesPage.graduated)
        let release = FeatureFlags(policy: .launchArgumentOnly, arguments: ["App"], environment: [:])
        XCTAssertTrue(release.isEnabled(.headphonesPage))
        let off = FeatureFlags(policy: .launchArgumentOnly, arguments: ["App", "-NotchSixtyFeatures", "-e13.headphones-page"], environment: [:])
        XCTAssertFalse(off.isEnabled(.headphonesPage))
    }

    /// A user adds two headphones, links one to a DAC, the DAC becomes the output, the linked pair plays, the page
    /// shows at both sizes, and the choice survives a relaunch. No flag is set anywhere in this test.
    func testHeadphoneListLinkedDeviceAndPageWorkWithNoFlagOverride() throws {
        try skipWhenGraduatedFlagsAreForcedOff()
        XCTAssertTrue(flags.isEnabled(.headphonesPage), "default on")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("profiles.json")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let profiles = ProductProfileController(engine: engine, storageURL: url)

        var first: HeadphoneDeviceProfileConfiguration = HeadphoneDeviceProfileConfiguration()
        first.name = "Studio"
        first.headroomAttenuationDB = 6
        try profiles.replaceSelectedSystemHeadphoneDeviceProfile(first)
        XCTAssertEqual(profiles.selectedSystemHeadphoneList?.selected?.name, "Studio", "the saved profile is the first entry")

        var travelID: UUID?
        try profiles.editSelectedSystemHeadphoneList { list in
            let id = try list.add(name: "Travel", enabled: false, outputDeviceUID: nil)
            try list.link(id, toOutputUID: "usb-dac")
            travelID = id
        }
        XCTAssertEqual(engine.headphoneDeviceProfileConfiguration?.name, "Studio", "adding does not switch")

        let selector = LinkedHeadphoneSelector(profiles: profiles, flagEnabled: { true })
        XCTAssertEqual(selector.outputBecameSelected("usb-dac"), .selected(try XCTUnwrap(travelID)))
        XCTAssertEqual(engine.headphoneDeviceProfileConfiguration?.name, "Travel", "the engine plays the linked pair")
        XCTAssertEqual(selector.outputBecameSelected("other"), .notLinked)

        // Bypass is session only and never saved.
        let saved = profiles.selectedSystemHeadphoneList
        profiles.headphoneBypass.set(.crossfeed, on: true)
        XCTAssertFalse(profiles.headphoneBypass.bypassed.isEmpty)
        XCTAssertEqual(profiles.selectedSystemHeadphoneList, saved)
        profiles.headphoneBypass.set(.crossfeed, on: false)

        // Relaunch keeps the list and the selection.
        let reloaded = ProductProfileController(engine: AudioIOEngine(), storageURL: url)
        XCTAssertEqual(reloaded.selectedSystemHeadphoneList, profiles.selectedSystemHeadphoneList)

        // The page, built the way the shell builds it, fits at both sizes.
        let product = ProductController(audioEngine: engine)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ProductionHeadphoneWorkspace(engine: engine, profiles: product.profiles, calibration: product.multichannelCalibration),
                size: size)
            XCTAssertFalse(page.controls.isEmpty)
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) at \(size.width)")
            }
        }
    }

    /// `-NotchSixtyFeatures -e13.headphones-page`: no list, no bypass, no compare effect; today's single profile stays.
    func testFlagsOffPath() throws {
        flags.setEnabled(false, for: .headphonesPage)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: AudioIOEngine(), storageURL: root.appendingPathComponent("profiles.json"))
        var profile = HeadphoneDeviceProfileConfiguration()
        profile.name = "Pair"
        try profiles.replaceSelectedSystemHeadphoneDeviceProfile(profile)
        profiles.ensureSelectedSystemHeadphoneList()
        XCTAssertNil(profiles.selectedSystemHeadphoneList)
        XCTAssertEqual(profiles.selectedSystemHeadphoneDeviceProfile?.name, "Pair")
        XCTAssertFalse(ProfileHeadphoneCompare(profiles: profiles).hasEffect)
    }
}
