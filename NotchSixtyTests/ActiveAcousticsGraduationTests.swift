import AppKit
import SwiftUI
import XCTest
@preconcurrency @testable import NotchSixty

/// E12 S22: `e12.active-acoustics-page` is graduated (default on, available, never armed). The end-to-end cases use the
/// class A rig of `ClassAEndToEndTests` (the real `ActiveQuietZoneController`, `LiveTreatmentArm`, `AudioIOEngine` and
/// profile session behind the engine's test seam) with a fake microphone catalog and a fake feed-forward engine.
/// Cases that host the page skip under the nightly flags-off matrix (`NOTCHSIXTY_GRADUATED_FLAGS_OFF`); the flags-off
/// page is covered by `QuietZoneCardTests.testTheOldPageIsUnchangedWithTheFlagOff` (explicit off).
extension ClassAEndToEndTests {
    private var graduatedRates: [Double] { [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] }

    private func skipUnderFlagsOffMatrix() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
    }

    private func microphone(rate: Double) -> AudioInputDevice {
        AudioInputDevice(
            deviceID: 22, uid: "mic", name: "Mic", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: rate, maximum: rate)])
    }

    private func cardModel(_ parts: RigParts) -> QuietZoneCardModel {
        QuietZoneCardModel(parts.quietZone.cardInputs(
            engineRunning: parts.engine.lifecycleState == .running,
            microphonePermissionGranted: parts.calibration.permissionStatus == .authorized,
            microphoneName: parts.calibration.selectedInputDevice?.name,
            measuredModelName: parts.ambient.selectedModelPosition?.name))
    }

    private final class FakeFeedForwardEngine: FeedForwardLiveArmingEngine {
        var pauseCalls: [Bool] = []
        var disarmCalls = 0
        var kernel: FeedForwardLiveKernelFacts? = FeedForwardLiveKernelFacts(state: .idle, gain: 0)
        func armFeedForwardLive(gate: FeedForwardLiveArmGate.Inputs) -> UInt32? {
            kernel = .init(state: .armed, gain: 0)
            return UInt32(N60FeedForwardLiveArmOK)
        }
        func disarmFeedForwardLive() { disarmCalls += 1; kernel = .init(state: .idle, gain: 0) }
        func setFeedForwardLivePaused(_ paused: Bool) -> Bool { pauseCalls.append(paused); return true }
        func feedForwardLiveKernelFacts() -> FeedForwardLiveKernelFacts? { kernel }
    }

    func testActiveAcousticsFlagIsGraduatedAndNeverArms() {
        XCTAssertTrue(FeatureFlag.all.contains(.activeAcousticsPage))
        XCTAssertTrue(FeatureFlag.activeAcousticsPage.graduated)
        XCTAssertTrue(FeatureFlag.activeAcousticsPage.resolvedDefault)
        let defaults = UserDefaults(suiteName: "e12s22-\(UUID().uuidString)")!
        let on = FeatureFlags(known: FeatureFlag.all, defaults: defaults, policy: .launchArgumentOnly, arguments: [], environment: [:])
        XCTAssertTrue(on.isEnabled(.activeAcousticsPage), "available by default in a release build")
        let off = FeatureFlags(
            known: FeatureFlag.all, defaults: defaults, policy: .launchArgumentOnly,
            arguments: ["-NotchSixtyFeatures", "-\(FeatureFlag.activeAcousticsPage.id)"], environment: [:])
        XCTAssertFalse(off.isEnabled(.activeAcousticsPage), "a launch argument switches it off")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        XCTAssertFalse(ProductController(audioEngine: engine).activeQuietZone.arm.isArmed, "graduated means available, never armed")
    }

    /// Card to engine: the card reads the controller, its Arm switch calls `setEnabled(true)`, the engine authorises the
    /// armed target. Then the chosen microphone disappears: Quiet Zone disarms with the plain reason, the engine
    /// revokes, and it stays off when the same microphone returns (the user arms it again).
    func testCardToArmedQuietZoneWithAFakeMicrophoneThenDisarmOnMicrophoneLoss() throws {
        for rate in graduatedRates {
            let catalog = MutableInputCatalog([microphone(rate: rate)])
            let parts = try makeRigParts(rate: rate, cannedReport: true, catalog: catalog)
            let quietZone = parts.quietZone
            XCTAssertFalse(quietZone.arm.isArmed, "\(rate): opening the page arms nothing")
            XCTAssertEqual(parts.calibration.selectedInputDevice?.uid, "mic", "\(rate)")

            try quietZone.setEnabled(true)  // the card's Arm switch
            XCTAssertTrue(quietZone.arm.isArmed, "\(rate)")
            XCTAssertTrue(cardModel(parts).inputs.armed, "\(rate): the card shows it armed")
            try parts.engine.replaceActiveQuietZoneRuntimeTarget(ActiveQuietZoneRuntimeTarget(
                tones: [ActiveQuietZoneRuntimeTone(
                    frequencyHz: 60, leftOutput: ActiveQuietZoneComplex(real: 0.001, imaginary: 0), rightOutput: .zero)],
                transitionMilliseconds: 3_000, armGeneration: parts.engine.liveTreatmentGeneration))
            XCTAssertTrue(parts.session.quietZoneInjectAuthorised, "\(rate): the armed target reaches the engine")

            catalog.devices = []
            parts.ambient.checkMicrophonePresence()
            XCTAssertFalse(quietZone.arm.isArmed, "\(rate): a lost microphone disarms")
            XCTAssertFalse(parts.session.quietZoneInjectAuthorised, "\(rate): and the engine revokes")
            XCTAssertEqual(
                cardModel(parts).inputs.lastAutoDisarmMessage, LiveTreatmentDisarmReason.inputLost.message, "\(rate)")

            catalog.devices = [microphone(rate: rate)]
            parts.ambient.checkMicrophonePresence()
            XCTAssertNotNil(parts.calibration.selectedInputDevice, "\(rate): the same microphone is found again")
            XCTAssertFalse(quietZone.arm.isArmed, "\(rate): Quiet Zone stays off until the user arms it again")
        }
    }

    /// The page the user opens (flag default) shows the one card with exactly two switches, none of them on.
    func testTheGraduatedPageShowsTheOneCardWithItsTwoSwitchesAndArmsNothing() throws {
        try skipUnderFlagsOffMatrix()
        let rate = 48_000.0
        let parts = try makeRigParts(rate: rate, cannedReport: true, catalog: MutableInputCatalog([microphone(rate: rate)]))
        let product = ProductController(audioEngine: parts.engine)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(ProductionActiveAcousticsWorkspace(
                engine: parts.engine, ambient: parts.ambient, quietZone: parts.quietZone,
                adaptiveQuietZone: product.adaptiveQuietZone, feedForwardSurvey: product.feedForwardSurvey,
                feedForwardShadow: product.feedForwardShadow, feedForwardArming: product.feedForwardArming,
                mimoTreatment: product.mimoTreatment, microphone: parts.calibration,
                projects: product.roomCorrectionProjects, initialTab: .quietZone), size: size)
            XCTAssertEqual(page.controls.filter { $0.view is NSSwitch }.count, 2, page.outline)
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) passes \(size.width)")
            }
            XCTAssertFalse(parts.quietZone.arm.isArmed, "hosting the page arms nothing")
        }
    }

    /// G135: Quiet Zone hold-to-compare through an armed Quiet Zone with Feed-forward on. The compare pauses the live
    /// output; release resumes it; disarm, stop and the page's own release (tab change, leaving the page) release it.
    func testQuietZoneCompareThroughAnArmedQuietZoneWithFeedForwardOn() throws {
        for rate in graduatedRates {
            let parts = try makeRigParts(rate: rate, cannedReport: true, catalog: MutableInputCatalog([microphone(rate: rate)]))
            let quietZone = parts.quietZone
            let fake = FakeFeedForwardEngine()
            let feedForward = FeedForwardLiveArmingController(
                engine: fake,
                shadowFacts: { FeedForwardLiveShadowFacts(
                    stability: .passed(loopGain: 0.2), verifiedRemovalDecibels: 25, referenceRunning: true, pumpDelaySeconds: 0.02) })
            quietZone.attachFeedForwardArming(feedForward)

            try quietZone.setEnabled(true)
            XCTAssertTrue(feedForward.request(quietZone: quietZone.feedForwardLiveFacts()), "\(rate): \(feedForward.statusMessage ?? "")")
            XCTAssertNil(quietZone.compareUnavailableReason, "\(rate): armed, so compare is available with Feed-forward on")

            quietZone.setCompareHeld(true)
            XCTAssertTrue(quietZone.compareHeld, "\(rate)")
            XCTAssertEqual(fake.pauseCalls, [true], "\(rate): the live output is paused")
            XCTAssertTrue(quietZone.arm.isArmed, "\(rate): compare never disarms")
            XCTAssertTrue(feedForward.isRequested, "\(rate): Feed-forward stays on while paused")
            quietZone.setCompareHeld(false)
            XCTAssertFalse(quietZone.compareHeld, "\(rate)")
            XCTAssertEqual(fake.pauseCalls, [true, false], "\(rate): release resumes it")

            // The page's own release (tab change, leaving the page) goes through the same call.
            let product = ProductController(audioEngine: parts.engine)
            let workspace = ProductionActiveAcousticsWorkspace(
                engine: parts.engine, ambient: parts.ambient, quietZone: quietZone,
                adaptiveQuietZone: product.adaptiveQuietZone, feedForwardSurvey: product.feedForwardSurvey,
                feedForwardShadow: product.feedForwardShadow, feedForwardArming: feedForward,
                mimoTreatment: product.mimoTreatment, microphone: parts.calibration,
                projects: product.roomCorrectionProjects, initialTab: .quietZone)
            quietZone.setCompareHeld(true)
            workspace.releaseCompare()
            XCTAssertFalse(quietZone.compareHeld, "\(rate)")
            XCTAssertEqual(fake.pauseCalls.suffix(2), [true, false], "\(rate): the page release resumes")

            // Disarm while held releases the pause (and Feed-forward goes off with Quiet Zone).
            quietZone.setCompareHeld(true)
            try quietZone.setEnabled(false)
            XCTAssertFalse(quietZone.compareHeld, "\(rate): disarm releases compare")
            XCTAssertEqual(fake.pauseCalls.last, false, "\(rate): the pause is released on disarm")
            XCTAssertFalse(feedForward.isRequested, "\(rate)")
            XCTAssertGreaterThanOrEqual(fake.disarmCalls, 1, "\(rate)")

            // Stop while held releases it too (a fresh rig: a disarm ends the hosted session).
            let again = try makeRigParts(rate: rate, cannedReport: true, catalog: MutableInputCatalog([microphone(rate: rate)]))
            let fake2 = FakeFeedForwardEngine()
            let feedForward2 = FeedForwardLiveArmingController(
                engine: fake2,
                shadowFacts: { FeedForwardLiveShadowFacts(
                    stability: .passed(loopGain: 0.2), verifiedRemovalDecibels: 25, referenceRunning: true, pumpDelaySeconds: 0.02) })
            again.quietZone.attachFeedForwardArming(feedForward2)
            try again.quietZone.setEnabled(true)
            XCTAssertTrue(feedForward2.request(quietZone: again.quietZone.feedForwardLiveFacts()), "\(rate)")
            again.quietZone.setCompareHeld(true)
            again.quietZone.stop()
            XCTAssertFalse(again.quietZone.compareHeld, "\(rate): stop releases compare")
            XCTAssertEqual(fake2.pauseCalls.last, false, "\(rate)")
        }
    }
}
