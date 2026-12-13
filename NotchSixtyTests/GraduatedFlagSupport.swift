import XCTest
@testable import NotchSixty

/// E1: the nightly flags-off pass (`macos-full.yml`) and the PR flags-off check (`pr.yml`) run the suite with
/// `NOTCHSIXTY_GRADUATED_FLAGS_OFF=1`, which forces every graduated flag off (`FeatureFlags.graduatedOffEnvironmentKey`).
/// A test that needs a graduated flag on, and cannot switch it on itself because off wins over a test override, calls
/// `try requireGraduated(.flag)` first. It is skipped, with the flag named in the message, only in that pass.
/// The named flags document what the test depends on; they do not change the check.
func requireGraduated(_ flags: FeatureFlag..., because reason: String = "",
                      file: StaticString = #filePath, line: UInt = #line) throws {
    guard ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1" else { return }
    let names = flags.map(\.id).joined(separator: ", ")
    let why = reason.isEmpty ? "" : "; \(reason)"
    throw XCTSkip("needs \(names) on, and the flags-off pass forces graduated flags off\(why)", file: file, line: line)
}
