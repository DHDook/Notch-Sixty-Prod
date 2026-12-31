@testable import NotchSixty

/// E36 S13: separate drivers play only on the virtual driver path. A test of something else that plays an active crossover
/// selects the driver's input as the switch does, on a fake plug-in (no driver is installed or touched).
enum DriverPathForTests {
    static func engage() {
        DriverCaptureSelection.shared.set(DriverCaptureSelection.Request(
            plugIn: 77, appGroupID: "ABCDE12345.group.n60vd", access: VirtualDeviceDriverTests.FakePlugIn()))
    }

    static func release() {
        DriverCaptureSelection.shared.set(nil)
    }
}
