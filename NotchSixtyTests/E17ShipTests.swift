import CoreAudio
import XCTest
@testable import NotchSixty

/// E17 S5: the end-to-end check for graduating `e17.export` and `e17.dither`. Each test builds a real `UnifiedGraphHost` (the
/// object `AudioIOEngine.headroomSpecSnapshot()` and `exportSpecSnapshot()` read through `unifiedGraphReadback`), attaches the
/// same `OutputDitherFollower` the transport sessions attach, and drives the Export model on the snapshot the engine would give.
@MainActor
final class E17ShipTests: XCTestCase {
    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, mask: UInt64 = 0, params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: 0, laneMask: mask, capacityFrames: 0, params: params)
    }

    private func peq(lanes: Int) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: 48_000, maxBlockFrames: 1_024, inputChannels: UInt32(lanes), outputChannels: UInt32(lanes), stages: [
            stage(N60_STAGE_GAIN, id: 1, params: [0.7]),
            stage(N60_STAGE_PEQ, id: 2, params: [0, 1_000, 6, 1, 1, 120, -4, 0.8, 2, 8_000, 3, 0.9, 0, 250, -3, 2.5])], denoiserPark: nil)
    }

    private func twoPointOne() -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: 48_000, maxBlockFrames: 1_024, inputChannels: 3, outputChannels: 3,
                         stages: [stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 2, -1, 120, 0, 0, 0, 0])], denoiserPark: nil)
    }

    private func binaural(_ layout: OutputProgramLayout) throws -> UnifiedGraphSpec {
        let asset = BinauralProfileAsset.validationStereo(sampleRate: 48_000)
        var profile = HeadphoneDeviceProfileConfiguration()
        profile.programLayout = layout
        return try UnifiedGraphTranslator.binauralSpec(
            asset: asset, layout: layout, profile: profile, outputChannels: 2, sampleRate: 48_000, headTracking: false, outputProtection: nil).get()
    }

    private func sixteenBit(channels: Int) -> OutputStreamFormat {
        OutputStreamFormat(firstChannel: 0, channelCount: channels, bitsPerChannel: 16, isSignedInteger: true, isFloat: false)
    }

    private func device() -> AudioOutputDevice {
        AudioOutputDevice(deviceID: 1, uid: "fake16", name: "Fake 16-bit DAC", nominalSampleRate: 48_000, availableSampleRateRanges: [])
    }

    /// Host plus follower as a transport session builds them, then the export snapshot as the engine reads it.
    private func exportFiles(spec: UnifiedGraphSpec, lanes: Int, context: ExportStaticContext = ExportStaticContext(),
                             target: FilterExportModel.Target) async throws -> ExportFileSet {
        let host = try UnifiedGraphHost(spec: spec)
        defer { host.release() }
        let follower = OutputDitherFollower.attach(
            to: host, device: device(), laneCount: lanes, enabled: FeatureFlags.isEnabledProcessWide(.autoDither),
            reader: { _ in [self.sixteenBit(channels: lanes)] })
        XCTAssertNotNil(follower, "graduated flag attaches the follower")
        let model = FilterExportModel(snapshot: (host.currentSpec, lanes), staticContext: context)
        XCTAssertNil(model.unavailableReason)
        XCTAssertTrue(model.canExport)
        var config = model.configuration
        config.target = target
        return try await FilterExportModel.produce(plan: try XCTUnwrap(model.plan), configuration: config).files
    }

    func testGraduatedFlagsDefaultOnAndStayRegistered() {
        for flag in [FeatureFlag.filterExport, .autoDither] {
            XCTAssertTrue(FeatureFlag.all.contains(flag))
            XCTAssertTrue(flag.graduated)
            XCTAssertTrue(flag.resolvedDefault)
        }
    }

    func testExportCommandWritesFilesForEachTargetOnStereoTwoOneAndFiveOne() async throws {
        for (name, spec, lanes) in [("stereo", peq(lanes: 2), 2), ("2.1", twoPointOne(), 3), ("5.1", peq(lanes: 6), 6)] {
            for target in FilterExportModel.Target.allCases {
                do {
                    let files = try await exportFiles(spec: spec, lanes: lanes, target: target)
                    XCTAssertFalse(files.paths.isEmpty, "\(name) \(target.rawValue)")
                    XCTAssertFalse(files.paths.contains { $0.localizedCaseInsensitiveContains("dither") }, "\(name) \(target.rawValue)")
                } catch {
                    // A target may refuse a layout with a reason (for example miniDSP has four outputs); it must never fail silently.
                    XCTAssertFalse(error.localizedDescription.isEmpty, "\(name) \(target.rawValue)")
                    XCTAssertTrue(target == .miniDSP || target == .camillaDSP || target == .biquadsAndFIR, "\(name) \(target.rawValue): \(error)")
                }
            }
        }
    }

    func testSevenOneBinauralMatrixWritesSixteenFiltersEvenWithDitherPublished() async throws {
        let context = ExportStaticContext(inputNames: OutputProgramLayout.sevenOne.roles.map(ExportStaticContext.shortName),
                                          layoutName: OutputProgramLayout.sevenOne.displayName,
                                          hrtf: ExportHRTFSet(name: "Validation HRTF", licence: "CC0", verdict: .allowed(note: "CC0")))
        let files = try await exportFiles(spec: try binaural(.sevenOne), lanes: 2, context: context, target: .wavSet)
        XCTAssertEqual(files.paths.filter { $0.hasSuffix(".wav") }.count, 16)
    }

    func testASixteenBitDeviceThroughSelectionPublishesADitherStageThatExportNeverSees() throws {
        let host = try UnifiedGraphHost(spec: peq(lanes: 2))
        defer { host.release() }
        XCTAssertFalse(host.spec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue })
        let follower = OutputDitherFollower.attach(
            to: host, device: device(), laneCount: 2, enabled: FeatureFlags.isEnabledProcessWide(.autoDither),
            reader: { _ in [self.sixteenBit(channels: 2)] })
        XCTAssertNotNil(follower)
        XCTAssertTrue(host.spec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue }, "published spec has DITHER")
        XCTAssertFalse(host.currentSpec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue }, "export and headroom see no DITHER")
    }
}
