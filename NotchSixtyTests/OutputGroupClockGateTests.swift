import XCTest
@testable import NotchSixty

/// E39 S7: Quiet Zone and live MIMO need every device of an output group on one clock (design note 7, Q4). The gate is
/// pure; the arm switch refuses with the named reason and a group change never arms or disarms anything.
@MainActor
final class OutputGroupClockGateTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func group(_ uids: [String]) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 2, channelsInUse: 2) },
            leaderUID: uids[0])
    }

    private func facts(_ uid: String, domain: UInt32, bypass: Bool = false) -> OutputGroupClockFacts {
        OutputGroupClockFacts(uid: uid, name: "Dev \(uid)", clockDomain: domain, satelliteBypass: bypass)
    }

    func testSingleDeviceAndNoGroupAreAllowed() {
        XCTAssertNil(OutputGroupClockGate.refusal(group: nil, facts: []))
        XCTAssertNil(OutputGroupClockGate.refusal(group: group(["a"]), facts: [facts("a", domain: 0)]))
    }

    func testSameNonZeroClockDomainIsShared() {
        XCTAssertNil(OutputGroupClockGate.refusal(
            group: group(["a", "b", "c"]), facts: [facts("a", domain: 7), facts("b", domain: 7), facts("c", domain: 7)]))
    }

    func testDifferentOrUnknownDomainIsIndependentAndNamesTheDevice() throws {
        let different = try XCTUnwrap(OutputGroupClockGate.refusal(
            group: group(["a", "b"]), facts: [facts("a", domain: 7), facts("b", domain: 9)]))
        XCTAssertTrue(different.contains("Dev b"))
        XCTAssertTrue(different.contains("Dev a"))
        // Zero is unknown, never shared, even on both devices.
        XCTAssertNotNil(OutputGroupClockGate.refusal(
            group: group(["a", "b"]), facts: [facts("a", domain: 0), facts("b", domain: 0)]))
    }

    func testSatelliteBypassCountsAsSharedForThatMemberOnly() throws {
        XCTAssertNil(OutputGroupClockGate.refusal(
            group: group(["a", "b"]), facts: [facts("a", domain: 0), facts("b", domain: 0, bypass: true)]))
        let reason = try XCTUnwrap(OutputGroupClockGate.refusal(
            group: group(["a", "b", "c"]),
            facts: [facts("a", domain: 0), facts("b", domain: 0, bypass: true), facts("c", domain: 0)]))
        XCTAssertTrue(reason.contains("Dev c"))
        XCTAssertFalse(reason.contains("Dev b"))
    }

    func testMissingMemberIsIndependent() {
        XCTAssertNotNil(OutputGroupClockGate.refusal(group: group(["a", "b"]), facts: [facts("a", domain: 7)]))
    }

    func testArmRefusesAtEveryRateAndKeepsDisarmed() throws {
        for rate in Self.rates {
            for feature in [LiveTreatmentFeature.quietZone, .mimoRoomTreatment] {
                let arm = LiveTreatmentArm(feature: feature)
                var env = LiveTreatmentEnvironment(
                    outputDeviceUID: "a", sampleRate: rate, engineRunning: true, inputAvailable: true)
                env.outputGroupClockRefusal = "independent"
                XCTAssertThrowsError(try arm.arm(environment: env)) {
                    XCTAssertEqual($0 as? LiveTreatmentArmError, .independentGroupClocks("independent"))
                }
                XCTAssertFalse(arm.isArmed)
                env.outputGroupClockRefusal = nil
                try arm.arm(environment: env)
                XCTAssertTrue(arm.isArmed)
            }
        }
    }

    func testAGroupChangeNeverArmsOrDisarms() throws {
        let arm = LiveTreatmentArm(feature: .quietZone)
        var env = LiveTreatmentEnvironment(outputDeviceUID: "a", sampleRate: 48_000, engineRunning: true, inputAvailable: true)
        try arm.arm(environment: env)
        env.outputGroupClockRefusal = "independent"
        arm.observe(env)
        XCTAssertTrue(arm.isArmed, "the gate is checked at design and arm only; observing never disarms")
        let idle = LiveTreatmentArm(feature: .mimoRoomTreatment)
        idle.observe(env)
        XCTAssertFalse(idle.isArmed)
    }
}
