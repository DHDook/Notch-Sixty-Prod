import Foundation
import Synchronization

/// A preferences suite name for a test (E1 G19): a path in the temporary directory, so `UserDefaults(suiteName:)` keeps
/// its property list there and not in `~/Library/Preferences`. The same `name` gives the same suite for as long as the
/// test process runs, so a test can reopen it; `TestProcessIsolation` removes them all when the bundle ends.
func testSuiteName(_ name: String) -> String {
    let path = TestSuiteNames.folder.appendingPathComponent(name, isDirectory: false).path
    TestSuiteNames.used.withLock { _ = $0.insert(path) }
    return path
}

enum TestSuiteNames {
    static let used = Mutex<Set<String>>([])

    /// This process's own folder, emptied on first use in case the process id is a reused one.
    static let folder: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-xctest-suites", isDirectory: true)
            .appendingPathComponent(String(ProcessInfo.processInfo.processIdentifier), isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        return url
    }()

    static func removeAll() {
        for path in used.withLock({ $0 }) {
            UserDefaults.standard.removePersistentDomain(forName: path)
            CFPreferencesAppSynchronize(path as CFString)
        }
        try? FileManager.default.removeItem(at: folder)
    }
}
