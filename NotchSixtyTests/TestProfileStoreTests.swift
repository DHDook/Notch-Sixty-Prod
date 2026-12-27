import XCTest
@testable import NotchSixty

/// E40 S6 (G15): a store made without a folder inside a test host keeps to a folder of the test process's own, so tests
/// never read or write the user's profiles. The shipped app keeps the user's Application Support.
@MainActor
final class TestProfileStoreTests: XCTestCase {
    /// The user's real folder, worked out here rather than by the code under test.
    private var userSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL
    }

    private var testSupport: URL {
        ProductProcessEnvironment.applicationSupport(
            isHostingTests: true, processIdentifier: ProcessInfo.processInfo.processIdentifier).standardizedFileURL
    }

    private func assertPrivate(_ url: URL, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let path = url.standardizedFileURL.path
        XCTAssertTrue(path.hasPrefix(testSupport.path + "/"), "\(label): \(path)", file: file, line: line)
        XCTAssertFalse(path.hasPrefix(userSupport.path + "/"), "\(label): \(path)", file: file, line: line)
    }

    func testTheAppKeepsTheUsersFolderAndEachTestProcessGetsItsOwn() {
        XCTAssertTrue(ProductProcessEnvironment.isHostingTests)
        XCTAssertEqual(
            ProductProcessEnvironment.applicationSupport(isHostingTests: false, processIdentifier: 4_321), userSupport,
            "the shipped app's location is unchanged")
        let first = ProductProcessEnvironment.applicationSupport(isHostingTests: true, processIdentifier: 4_321)
        let second = ProductProcessEnvironment.applicationSupport(isHostingTests: true, processIdentifier: 4_322)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(ProductProcessEnvironment.applicationSupport.standardizedFileURL, testSupport)
    }

    /// The three ways a controller is made without a folder: none resolves to the user's `profiles-v1.json`, and what
    /// each loads and saves is in the test process's folder.
    func testAControllerMadeWithoutAFolderUsesTheTestProcessStore() throws {
        let userFile = userSupport.appendingPathComponent("Notch Sixty/profiles-v1.json")
        let controllers: [(String, ProductProfileController)] = [
            ("ProductProfileController", ProductProfileController(engine: AudioIOEngine())),
            ("ProductController(audioEngine:)", ProductController(audioEngine: AudioIOEngine()).profiles),
            ("ProductController()", ProductController().profiles)
        ]
        for (label, profiles) in controllers {
            XCTAssertNotEqual(profiles.storageURL.standardizedFileURL, userFile.standardizedFileURL, label)
            XCTAssertEqual(profiles.storageURL.lastPathComponent, "profiles-v1.json", label)
            assertPrivate(profiles.storageURL, label)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: controllers[0].1.storageURL.path), "seeded presets saved there")
    }

    func testEveryOtherDefaultStoreUsesTheTestProcessFolder() throws {
        assertPrivate(RoomCorrectionProjectStore().rootDirectory, "room correction")
        assertPrivate(MultichannelCalibrationCampaignStore().rootDirectory, "multichannel calibration")
        assertPrivate(HardwareAcceptanceCampaignStore().rootDirectory, "hardware acceptance")
        assertPrivate(SpeakerMeasurementLabSessionStore().rootDirectory, "speaker lab")
        assertPrivate(SpeakerOptimizerMeasurementSetStore().rootDirectory, "optimizer measurements")
        assertPrivate(SpeakerOptimizerCharacterizationSetStore().rootDirectory, "optimizer characterisation")
        assertPrivate(SpeakerOptimizerVerificationCampaignStore().rootDirectory, "optimizer verification")
        assertPrivate(HRTFAuditionPreferenceStore().rootURL, "HRTF auditions")
        assertPrivate(MeasurementLibrary.defaultRoot(), "measurements")
        assertPrivate(TargetLibrary().directory, "targets")
        assertPrivate(HeadphoneResponseStore().directory, "headphone responses")
        assertPrivate(HeadphoneModelMeasurementLibrary().rootURL, "headphone models")
        assertPrivate(Speaker3DMeasurementStore().rootURL, "3D measurements")
        assertPrivate(BinauralProfileAssetStore().rootURL, "binaural profiles")
        assertPrivate(try XCTUnwrap(RoomCorrectionABXLog.defaultDirectory()), "ABX logs")
        assertPrivate(SystemSetupSessionStore.defaultDirectory(), "system setup")
        assertPrivate(SessionEventStore.defaultURL(), "session events")
        assertPrivate(BlindTestHistoryStore.defaultURL(), "blind history")
        assertPrivate(ConfigurationSnapshotStore.defaultURL(), "snapshots")
        assertPrivate(AutomaticBackupStore.standard().directory, "automatic backups")
        assertPrivate(ProductRecoveryStore.defaultStorageURL(), "recovery")
        assertPrivate(SetupMuteRecordStore.defaultURL(), "setup mute")
        assertPrivate(ProductInstanceLock.defaultURL(), "instance lock")
    }
}
