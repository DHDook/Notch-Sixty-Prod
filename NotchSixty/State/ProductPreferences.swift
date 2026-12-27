import Foundation

extension ProductProcessEnvironment {
    /// The preferences every default store and `@AppStorage` uses (E40 G16): `.standard` in the app, so its domain and
    /// keys are unchanged, or, in an XCTest host, a suite of this process's own, emptied on first use. A test host
    /// shares the installed app's domain, and parallel test workers share it with each other (E1 S12, E23 G72), so
    /// nothing there may read or write `.standard`. A new store takes its default from here.
    ///
    /// A constant reference to a `UserDefaults`, which Foundation documents as thread-safe, so `nonisolated(unsafe)`
    /// only spells out the missing `Sendable` conformance.
    nonisolated(unsafe) static let preferences: UserDefaults = {
        let process = ProcessInfo.processInfo
        let store = preferences(isHostingTests: isHostingTests, processIdentifier: process.processIdentifier)
        // A reused process id starts with an empty suite.
        if isHostingTests {
            store.removePersistentDomain(forName: testPreferencesSuiteName(processIdentifier: process.processIdentifier))
        }
        return store
    }()

    /// The choice alone, without emptying anything.
    static func preferences(isHostingTests: Bool, processIdentifier: Int32) -> UserDefaults {
        guard isHostingTests else { return .standard }
        // Never fall back to `.standard` here: that is the user's own settings.
        guard let suite = UserDefaults(suiteName: testPreferencesSuiteName(processIdentifier: processIdentifier)) else {
            preconditionFailure("a test host needs a preferences suite of its own")
        }
        return suite
    }

    /// A suite named by a path keeps its plist at that path, here in the temporary directory, so test runs add no files
    /// to the preferences folder. Not inside the test host's store folder, which is deleted on its first use.
    static func testPreferencesSuiteName(processIdentifier: Int32) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-xctest-preferences", isDirectory: true)
            .appendingPathComponent(String(processIdentifier), isDirectory: false)
            .path
    }
}
