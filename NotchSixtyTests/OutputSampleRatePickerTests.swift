import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 S27: the Dashboard's output sample-rate picker. A fake Core Audio controller stands in for the device.
final class FakeOutputSampleRateController: OutputSampleRateControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var rate: Double
    var offered: [Double]
    var refuse = false
    private(set) var setCalls: [Double] = []
    private var handlers: [@Sendable () -> Void] = []

    init(rate: Double, offered: [Double]) { self.rate = rate; self.offered = offered }

    func availableRates(deviceID: AudioDeviceID) throws -> [Double] { offered }
    func nominalRate(deviceID: AudioDeviceID) throws -> Double { lock.withLock { rate } }
    func setNominalRate(_ new: Double, deviceID: AudioDeviceID) throws {
        lock.withLock { setCalls.append(new) }
        if refuse { throw OutputSampleRateError.notApplied(requested: new, actual: lock.withLock { rate }) }
        lock.withLock { rate = new }
    }
    func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? {
        lock.withLock { handlers.append(handler) }
        return OutputSampleRateObservation {}
    }
    /// An external change, for example from Audio MIDI Setup.
    func externalChange(to new: Double) {
        lock.withLock { rate = new }
        for handler in lock.withLock({ handlers }) { handler() }
    }
}

@MainActor
final class OutputSampleRatePickerTests: XCTestCase {
    func testRangesExpandToTheStandardRatesInsideThemAndDiscreteValuesStay() {
        let ranges = [AudioSampleRateRange(minimum: 44_100, maximum: 192_000),
                      AudioSampleRateRange(minimum: 384_000, maximum: 384_000),
                      AudioSampleRateRange(minimum: 32_000, maximum: 32_000)]
        XCTAssertEqual(OutputSampleRateList.rates(from: ranges),
                       [32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 384_000])
        XCTAssertEqual(OutputSampleRateList.rates(from: [AudioSampleRateRange(minimum: 768_000, maximum: 768_000), AudioSampleRateRange(minimum: 96_000, maximum: 96_000)]), [96_000], "nothing above 384 kHz is offered")
        let wide = [AudioSampleRateRange(minimum: 8_000, maximum: 400_000)]
        XCTAssertEqual(OutputSampleRateList.rates(from: wide), OutputSampleRateList.standardRates)
        XCTAssertEqual(OutputSampleRateList.rates(from: [AudioSampleRateRange(minimum: 50_000, maximum: 80_000)]), [])
        XCTAssertEqual(OutputSampleRateList.label(44_100), "44.1 kHz")
        XCTAssertEqual(OutputSampleRateList.label(48_000), "48 kHz")
        XCTAssertEqual(OutputSampleRateList.label(352_800), "352.8 kHz")
    }

    private func settle(_ model: OutputSampleRatePickerModel, until done: () -> Bool) async {
        for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
        _ = model
    }

    func testChoosingARateSetsItOnTheDeviceAndRefreshes() async {
        let fake = FakeOutputSampleRateController(rate: 48_000, offered: OutputSampleRateList.standardRates)
        let model = OutputSampleRatePickerModel(controller: fake)
        model.bind(deviceID: 7)
        XCTAssertEqual(model.current, 48_000)
        XCTAssertEqual(model.rates, OutputSampleRateList.standardRates)
        model.choose(96_000)
        XCTAssertTrue(model.isSetting)
        await settle(model) { !model.isSetting }
        XCTAssertEqual(fake.setCalls, [96_000])
        XCTAssertEqual(model.current, 96_000)
        XCTAssertNil(model.error)
    }

    func testARefusedRateShowsTheErrorAndSnapsBackToTheActualRate() async {
        let fake = FakeOutputSampleRateController(rate: 48_000, offered: OutputSampleRateList.standardRates)
        fake.refuse = true
        let model = OutputSampleRatePickerModel(controller: fake)
        model.bind(deviceID: 7)
        model.choose(384_000)
        await settle(model) { !model.isSetting }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.current, 48_000, "snaps back to the rate the device is actually at")
    }

    func testAnExternalChangeIsFollowedAndNoRateIsEverPickedAlone() async {
        let fake = FakeOutputSampleRateController(rate: 44_100, offered: OutputSampleRateList.standardRates)
        let model = OutputSampleRatePickerModel(controller: fake)
        model.bind(deviceID: 7)
        fake.externalChange(to: 192_000)
        await settle(model) { model.current == 192_000 }
        XCTAssertEqual(model.current, 192_000)
        XCTAssertTrue(fake.setCalls.isEmpty, "the picker only reads until the user chooses")
        model.bind(deviceID: nil)
        XCTAssertNil(model.current)
        XCTAssertTrue(model.rates.isEmpty)
    }

    func testASetFinishingAfterTheOutputChangedIsDropped() async {
        let fake = FakeOutputSampleRateController(rate: 48_000, offered: OutputSampleRateList.standardRates)
        fake.refuse = true
        let model = OutputSampleRatePickerModel(controller: fake)
        model.bind(deviceID: 7)
        model.choose(96_000)
        model.bind(deviceID: 8)  // the output changed while the set was in flight
        XCTAssertFalse(model.isSetting)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(model.error, "the old device's refusal is not shown against the new one")
    }

    func testACurrentRateOutsideTheListIsStillShown() {
        let fake = FakeOutputSampleRateController(rate: 32_000, offered: [44_100, 48_000])
        let model = OutputSampleRatePickerModel(controller: fake)
        model.bind(deviceID: 7)
        XCTAssertEqual(model.displayedRates, [32_000, 44_100, 48_000])
    }

    func testDashboardWithASelectedOutputFitsAtBothSizes() throws {
        let device = AudioOutputDevice(deviceID: 1, uid: "dac-a", name: "DAC A", nominalSampleRate: 48_000,
                                       availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac-a")
        let product = ProductController(audioEngine: engine)
        let name = "OutputSampleRatePickerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ApplicationPreferences(defaults: defaults)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            // E38: the Audio Path row also holds the output buffer picker, so this checks it fits too.
            let page = HostedPage(
                ProductionStatusDashboardView(engine: engine, profiles: product.profiles, navigation: ProductionNavigation(), failsafeMessage: nil, resume: product.resume)
                    .environment(\.applicationPreferences, preferences),
                size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "no horizontal growth at \(size.width)")
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) extends past the page at \(size.width)")
            }
        }
    }
}
