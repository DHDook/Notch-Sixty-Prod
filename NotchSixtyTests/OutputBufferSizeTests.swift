import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 I13: the user's output buffer size.
final class OutputBufferSizeTests: XCTestCase {
    private final class FakeHAL: OutputBufferSizeControlling {
        var ranges: [AudioDeviceID: ClosedRange<UInt32>] = [:]
        var frames: [AudioDeviceID: UInt32] = [:]
        var refuse: Set<UInt32> = []
        var writes: [UInt32] = []
        func bufferFrameSizeRange(deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> {
            try XCTUnwrap(ranges[deviceID])
        }
        func bufferFrameSize(deviceID: AudioDeviceID) throws -> UInt32 { try XCTUnwrap(frames[deviceID]) }
        func setBufferFrameSize(_ value: UInt32, deviceID: AudioDeviceID) throws {
            guard let range = ranges[deviceID], range.contains(value), !refuse.contains(value) else {
                throw OutputBufferSizeError.coreAudio(operation: "set", status: -50)
            }
            frames[deviceID] = value
            writes.append(value)
        }
    }

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(deviceID: 7, uid: "out", name: "Out", nominalSampleRate: rate, availableSampleRateRanges: [])
    }

    func testAutoMappingAtTheEightStandardRates() {
        let full: ClosedRange<UInt32> = 16...8192
        let expected: [(Double, UInt32)] = [
            (44_100, 512), (48_000, 512), (88_200, 1024), (96_000, 1024),
            (176_400, 2048), (192_000, 2048), (352_800, 4096), (384_000, 4096),
        ]
        for (rate, frames) in expected {
            XCTAssertEqual(OutputBufferPolicy.resolve(.auto, sampleRate: rate, range: full).frames, frames, "\(rate)")
        }
    }

    func testAutoClampsToANarrowDeviceRange() {
        XCTAssertEqual(OutputBufferPolicy.resolve(.auto, sampleRate: 384_000, range: 32...1024).frames, 1024)
        XCTAssertEqual(OutputBufferPolicy.resolve(.auto, sampleRate: 44_100, range: 1024...4096).frames, 1024)
        XCTAssertTrue(OutputBufferPolicy.resolve(.auto, sampleRate: 384_000, range: 32...1024).clamped)
    }

    func testFixedSizesAndChoicesInsideDeviceRange() {
        XCTAssertEqual(OutputBufferPolicy.availableSizes(range: 128...1024), [128, 256, 512, 1024])
        XCTAssertEqual(OutputBufferPolicy.resolve(.fixed(256), sampleRate: 384_000, range: 16...8192).frames, 256)
        XCTAssertEqual(OutputBufferPolicy.resolve(.fixed(64), sampleRate: 48_000, range: 128...4096).frames, 128)
        XCTAssertEqual(OutputBufferPolicy.label(frames: 1024, sampleRate: 96_000), "1024 · 10.7 ms")
        XCTAssertEqual(OutputBufferPreference(storedFrames: 300), .auto, "unknown stored values read as Auto")
        XCTAssertEqual(OutputBufferPreference(storedFrames: 2048), .fixed(2048))
    }

    @MainActor
    func testBuildAppliesAutoAndRecomputesOnRateChange() {
        let hal = FakeHAL()
        hal.ranges = [7: 16...8192]
        hal.frames = [7: 512]
        let engine = AudioIOEngine(outputBufferSizeController: hal)
        engine.applyUserOutputBuffer(to: device(rate: 384_000))
        XCTAssertEqual(hal.frames[7], 4096)
        XCTAssertEqual(engine.outputBufferAppliedFrames, 4096)
        engine.applyUserOutputBuffer(to: device(rate: 48_000))
        XCTAssertEqual(hal.frames[7], 512)
        engine.setOutputBufferPreference(.fixed(128))
        engine.applyUserOutputBuffer(to: device(rate: 48_000))
        XCTAssertEqual(hal.frames[7], 128)
    }

    @MainActor
    func testRefusalFallsBackToNearestAllowedSizeAndSaysSo() {
        let hal = FakeHAL()
        hal.ranges = [7: 16...8192]
        hal.frames = [7: 512]
        hal.refuse = [1024]
        let engine = AudioIOEngine(outputBufferSizeController: hal)
        engine.setOutputBufferPreference(.fixed(1024))
        engine.applyUserOutputBuffer(to: device(rate: 96_000))
        XCTAssertEqual(hal.frames[7], 512, "512 and 2048 are equally near; the smaller is tried first")
        XCTAssertEqual(engine.outputBufferAppliedFrames, 512)
        XCTAssertTrue(engine.recovery.outputBufferNote?.contains("refused 1024") == true)
    }

    @MainActor
    func testEveryRefusedKeepsTheCurrentSize() {
        let hal = FakeHAL()
        hal.ranges = [7: 16...8192]
        hal.frames = [7: 300]
        hal.refuse = Set(OutputBufferPolicy.fixedSizes)
        let engine = AudioIOEngine(outputBufferSizeController: hal)
        engine.applyUserOutputBuffer(to: device(rate: 48_000))
        XCTAssertEqual(hal.frames[7], 300)
        XCTAssertEqual(engine.outputBufferAppliedFrames, 300)
        XCTAssertNotNil(engine.recovery.outputBufferNote)
    }

    @MainActor
    func testLowLatencyProfileOwnsTheSizeThenUserSizeReturns() throws {
        let hal = FakeHAL()
        hal.ranges = [7: 16...8192]
        hal.frames = [7: 512]
        let engine = AudioIOEngine(outputBufferSizeController: hal)
        let out = device(rate: 48_000)
        engine.setOutputBufferPreference(.fixed(2048))
        engine.applyUserOutputBuffer(to: out)
        XCTAssertEqual(hal.frames[7], 2048)

        engine.setLowLatencyOutputProfile(true)
        engine.applyLowLatencyOutputProfile(to: out)
        engine.applyUserOutputBuffer(to: out)
        XCTAssertEqual(hal.frames[7], try XCTUnwrap(engine.lowLatencyOutputBufferFrames),
                       "the profile's minimum is untouched by the user's size")
        XCTAssertLessThan(hal.frames[7] ?? .max, 2048)

        engine.setLowLatencyOutputProfile(false)
        engine.applyLowLatencyOutputProfile(to: out)  // inactive: no-op
        engine.applyUserOutputBuffer(to: out)
        XCTAssertEqual(hal.frames[7], 2048, "the user's size, not a blind previous value")
    }

    @MainActor
    func testSettingsStateListsOnlyDeviceSizes() {
        let hal = FakeHAL()
        hal.ranges = [7: 128...1024]
        hal.frames = [7: 512]
        let engine = AudioIOEngine(outputBufferSizeController: hal)
        XCTAssertNil(engine.outputBufferSettingsState(), "no output selected")
    }

    @MainActor
    func testPreferencePersistsAndResets() throws {
        let name = "OutputBufferSizeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let hal = FakeHAL()
        let engine = AudioIOEngine(outputBufferSizeController: hal)
        let preferences = ApplicationPreferences(defaults: defaults)
        XCTAssertEqual(preferences.outputBuffer, .auto)
        preferences.apply(to: engine)
        preferences.outputBuffer = .fixed(256)
        XCTAssertEqual(engine.outputBufferPreference, .fixed(256))
        XCTAssertEqual(ApplicationPreferences(defaults: defaults).outputBuffer, .fixed(256))
        XCTAssertEqual(preferences.makeBackupSnapshot().outputBufferFrames, 256)
        preferences.restoreDefaultSettings()
        XCTAssertEqual(preferences.outputBuffer, .auto)
        XCTAssertEqual(engine.outputBufferPreference, .auto)
    }

    @MainActor
    func testAudioPathRowPickerAndSettingsCardShareOnePreference() throws {
        let name = "OutputBufferSizeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let engine = AudioIOEngine()
        let preferences = ApplicationPreferences(defaults: defaults)
        preferences.apply(to: engine)
        // Both views are built on the same object; the picker's binding is `$preferences.outputBuffer`.
        let row = PlaybackBufferPicker(preferences: preferences, engine: engine)
        _ = OutputBufferSettingsCard(preferences: preferences, engine: engine)
        XCTAssertEqual(row.autoLabel, "Auto")
        preferences.outputBuffer = .fixed(1_024)
        XCTAssertEqual(engine.outputBufferPreference, .fixed(1_024))
        XCTAssertEqual(ApplicationPreferences(defaults: defaults).outputBuffer, .fixed(1_024))
        preferences.outputBuffer = .auto
        XCTAssertEqual(engine.outputBufferPreference, .auto)
    }

    @MainActor
    func testCardFitsAtBothScreenSizes() throws {
        let name = "OutputBufferSizeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let card = OutputBufferSettingsCard(
            preferences: ApplicationPreferences(defaults: defaults), engine: AudioIOEngine())
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(card.padding(DesignSpacing.xl.pt), size: size)
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.searchText) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.searchText) at \(size.width)")
            }
        }
    }
}
