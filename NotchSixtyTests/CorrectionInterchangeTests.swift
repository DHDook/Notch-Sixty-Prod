import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E17 S8 (`e17.export`): correction export as CamillaDSP and biquad lists plus FIR files, Equalizer APO configuration
/// import with `Channel:` sections, and the speaker impulse-response file importer (G2). Behavioural: the written biquads
/// are evaluated and compared with what the live engine renders for the same spec.
@MainActor
final class CorrectionInterchangeTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, mask: UInt64 = 0,
                       capacity: UInt32 = 0, params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: 0, laneMask: mask, capacityFrames: capacity, params: params)
    }

    private func peqSpec(rate: Double) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: 2, outputChannels: 2, stages: [
            stage(N60_STAGE_GAIN, id: 1, params: [0.7]),
            stage(N60_STAGE_PEQ, id: 2, params: [0, 1_000, 6, 1, 1, 120, -4, 0.8, 2, 8_000, 3, 0.9, 0, 250, -3, 2.5])], denoiserPark: nil)
    }

    private func twoPointOne(rate: Double) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: 3, outputChannels: 3,
                         stages: [stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 2, -1, 120, 0, 0, 0, 0])], denoiserPark: nil)
    }

    private func build(_ spec: UnifiedGraphSpec, kind: CorrectionInterchangeWriter.Kind, rate: Double? = nil) throws -> CorrectionInterchangeWriter.Result {
        let plan = FilterExportPlan(spec: spec)
        let set = try ExportImpulseRenderer.render(plan: plan)
        return try CorrectionInterchangeWriter.build(
            set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(kind: kind, rate: rate ?? spec.sampleRate))
    }

    /// Magnitude in dB of a one-line section list "b0 b1 b2 a1 a2" product at `f`.
    private func response(biquadText: String, rate: Double, f: Double) -> Double {
        var re = 1.0, im = 0.0
        var gainDB = 0.0
        for line in biquadText.split(separator: "\n").map(String.init) {
            if line.hasPrefix("# Gain: ") { gainDB = Double(line.dropFirst(8).split(separator: " ")[0]) ?? 0; continue }
            if line.hasPrefix("#") { continue }
            let c = line.split(separator: " ").compactMap { Double($0) }
            guard c.count == 5 else { continue }
            let w = 2 * Double.pi * f / rate
            let nr = c[0] + c[1] * cos(w) + c[2] * cos(2 * w), ni = -(c[1] * sin(w) + c[2] * sin(2 * w))
            let dr = 1 + c[3] * cos(w) + c[4] * cos(2 * w), di = -(c[3] * sin(w) + c[4] * sin(2 * w))
            let d = dr * dr + di * di
            let qr = (nr * dr + ni * di) / d, qi = (ni * dr - nr * di) / d
            (re, im) = (re * qr - im * qi, re * qi + im * qr)
        }
        return 20 * log10(hypot(re, im)) + gainDB
    }

    private func dftDB(_ h: [Float], rate: Double, f: Double) -> Double {
        let w = 2 * Double.pi * f / rate
        var re = 0.0, im = 0.0
        for (n, v) in h.enumerated() { re += Double(v) * cos(w * Double(n)); im -= Double(v) * sin(w * Double(n)) }
        return 20 * log10(hypot(re, im))
    }

    // MARK: Biquad list and CamillaDSP

    func testBiquadListMatchesTheLiveRenderAtEveryRate() throws {
        for rate in Self.rates {
            let s = peqSpec(rate: rate)
            let plan = FilterExportPlan(spec: s)
            let set = try ExportImpulseRenderer.render(plan: plan)
            let headroom = ExportHeadroom.measure(set)
            let result = try CorrectionInterchangeWriter.build(set: set, plan: plan, headroom: headroom, options: .init(kind: .biquadsAndFIR, rate: rate))
            XCTAssertEqual(result.parametricChannels, ["L", "R"])
            XCTAssertTrue(result.firChannels.isEmpty)
            let text = try XCTUnwrap(result.files.text("biquads/L.txt"))
            for f in [60.0, 250, 1_000, 3_000, 8_000] where f < 0.4 * rate {
                let written = response(biquadText: text, rate: rate, f: f)
                let rendered = dftDB(set.impulses[0][0], rate: rate, f: f) + headroom.gainDB
                XCTAssertEqual(written, rendered, accuracy: 0.05, "\(rate) Hz at \(f) Hz")
            }
            XCTAssertNotNil(result.files.text(CorrectionInterchangeWriter.summaryFile))
        }
    }

    func testCamillaWritesFiltersMixerAndFIRForTheSub() throws {
        for rate in [44_100.0, 96_000, 384_000] {
            let result = try build(twoPointOne(rate: rate), kind: .camillaDSP)
            XCTAssertEqual(result.firChannels, ["L", "R", "SUB"])
            let yml = try XCTUnwrap(result.files.text(CorrectionInterchangeWriter.camillaFile))
            XCTAssertTrue(yml.contains("samplerate: \(Int(rate))"), yml)
            XCTAssertTrue(yml.contains("type: Mixer"), yml)
            XCTAssertTrue(yml.contains("filename: \"ir/SUB.wav\""), yml)
            XCTAssertTrue(yml.contains("type: Conv"), yml)
            XCTAssertNotNil(result.files.files["ir/SUB.wav"])
        }
    }

    func testCamillaParametricLaneHasBiquadsGainAndDelayAndPolarity() throws {
        let s = UnifiedGraphSpec(sampleRate: 48_000, maxBlockFrames: 1_024, inputChannels: 2, outputChannels: 2, stages: [
            stage(N60_STAGE_GAIN, id: 1, laneA: 1, params: [-1]),
            stage(N60_STAGE_DELAY, id: 2, laneA: 0, capacity: 1_024, params: [480])], denoiserPark: nil)
        let yml = try XCTUnwrap(try build(s, kind: .camillaDSP).files.text(CorrectionInterchangeWriter.camillaFile))
        XCTAssertTrue(yml.contains("delay: 480"), yml)
        XCTAssertTrue(yml.contains("inverted: true"), yml)
        let peq = try XCTUnwrap(try build(peqSpec(rate: 48_000), kind: .camillaDSP).files.text(CorrectionInterchangeWriter.camillaFile))
        XCTAssertTrue(peq.contains("type: Peaking"), peq)
        XCTAssertTrue(peq.contains("type: Highshelf"), peq)
        XCTAssertFalse(yml.contains("type: Mixer"), yml)
    }

    func testDifferentlyFilteredInputsAreRefusedWithAPointerToTheWAVSet() throws {
        var a = [Float](repeating: 0, count: 4_096), b = a
        a[0] = 1; b[3] = 0.5
        let set = ExportImpulseSet(sampleRate: 48_000, inputCount: 2, outputCount: 1, frames: 4_096, impulses: [[a], [b]],
                                   trimmedLatencyFrames: 0, silentPaths: [], warnings: [], ranOnMainThread: false)
        let plan = FilterExportPlan(spec: UnifiedGraphSpec(sampleRate: 48_000, maxBlockFrames: 1_024, inputChannels: 2, outputChannels: 1,
                                                           stages: [stage(N60_STAGE_GAIN, id: 1, params: [1])], denoiserPark: nil))
        for kind in [CorrectionInterchangeWriter.Kind.camillaDSP, .biquadsAndFIR] {
            XCTAssertThrowsError(try CorrectionInterchangeWriter.build(
                set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(kind: kind, rate: 48_000))) { error in
                guard case CorrectionInterchangeWriter.ExportError.refused(let reasons) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(reasons.first?.contains("WAV set") ?? false)
            }
        }
    }

    func testFIRFilesCarryTheChosenRateAndBothTargetsWriteToDisk() async throws {
        let model = FilterExportModel(snapshot: (twoPointOne(rate: 48_000), 3))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("correction-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var config = model.configuration
        config.apoRate = 96_000
        for target in [FilterExportModel.Target.camillaDSP, .biquadsAndFIR] {
            config.target = target
            let output = try await FilterExportModel.produce(plan: try XCTUnwrap(model.plan), configuration: config)
            let dir = folder.appendingPathComponent(target == .camillaDSP ? "c" : "b")
            try output.files.write(to: dir)
            let wav = try Data(contentsOf: dir.appendingPathComponent(target == .camillaDSP ? "ir/SUB.wav" : "fir/SUB.wav"))
            XCTAssertEqual(try SpeakerIRFileImporter.decode(wav).sampleRate, 96_000)
        }
    }

    // MARK: Equalizer APO configuration import

    func testChannelSectionsImportAsIndependentLanes() throws {
        let text = """
        Preamp: -3 dB
        Channel: L
        Filter 1: ON PK Fc 100 Hz Gain 3 dB Q 1
        Channel: R
        Filter 1: ON PK Fc 2000 Hz Gain -2 dB Q 2
        Preamp: -1 dB
        Channel: C
        Filter 1: ON PK Fc 500 Hz Gain 1 dB Q 1
        Delay: 2 ms
        """
        let config = EqualizerAPOCodec.parseConfiguration(text)
        XCTAssertTrue(config.hasChannelSections)
        XCTAssertEqual(config.left.bands.map(\.frequencyHz), [100])
        XCTAssertEqual(config.right.bands.map(\.frequencyHz), [2_000])
        XCTAssertEqual(config.left.preampDB, -3)
        XCTAssertEqual(config.right.preampDB, -4)
        XCTAssertTrue(config.issues.contains { $0.contains("channel C") })
        XCTAssertTrue(config.issues.contains { $0.contains("Delay") || $0.contains("delay") })

        let imported = try PresetInterchange.importPreset(data: Data(text.utf8), fileName: "config.txt", baseStereo: StereoEQConfiguration())
        XCTAssertEqual(imported.stereoEQ.channelMode, .independent)
        XCTAssertEqual(imported.stereoEQ.leftBands.map(\.frequencyHz), [100])
        XCTAssertEqual(imported.stereoEQ.rightBands.map(\.frequencyHz), [2_000])
        XCTAssertEqual(imported.inputPreampDB, -4)
    }

    func testRewTextAndAllChannelsStillImportLinked() throws {
        let rew = "Preamp: -2.5 dB\nFilter 1: ON PK Fc 105 Hz Gain -2.5 dB Q 0.7\nFilter 2: ON HS Fc 8000 Hz Gain 2 dB\n"
        let imported = try PresetInterchange.importPreset(data: Data(rew.utf8), fileName: "rew.txt", baseStereo: StereoEQConfiguration())
        XCTAssertEqual(imported.stereoEQ.channelMode, .linked)
        XCTAssertEqual(imported.stereoEQ.linkedBands.count, 2)
        XCTAssertEqual(imported.inputPreampDB, -2.5)
        let all = EqualizerAPOCodec.parseConfiguration("Channel: ALL\nFilter 1: ON PK Fc 1000 Hz Gain 1 dB Q 1\n")
        XCTAssertTrue(all.lanesMatch)
        let conf = try PresetInterchange.importPreset(data: Data(rew.utf8), fileName: "config.conf", baseStereo: StereoEQConfiguration())
        XCTAssertEqual(conf.stereoEQ.linkedBands.count, 2)
    }

    // MARK: Speaker impulse-response files (G2)

    private func aiff(channels: [[Float]], rate: Double, bits: Int = 24, aifc: Bool = false) -> Data {
        var d = Data()
        func put32(_ v: Int) { d.append(contentsOf: [UInt8((v >> 24) & 255), UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255)]) }
        func put16(_ v: Int) { d.append(contentsOf: [UInt8((v >> 8) & 255), UInt8(v & 255)]) }
        let frames = channels[0].count, bytes = bits / 8
        var comm = Data()
        func c16(_ v: Int) { comm.append(contentsOf: [UInt8((v >> 8) & 255), UInt8(v & 255)]) }
        c16(channels.count); comm.append(contentsOf: [UInt8((frames >> 24) & 255), UInt8((frames >> 16) & 255), UInt8((frames >> 8) & 255), UInt8(frames & 255)])
        c16(bits)
        // 80-bit extended: exponent for rate, mantissa normalised.
        var e = 0, m = UInt64(rate)
        while m & (1 << 63) == 0 { m <<= 1; e += 1 }
        let exponent = 16_383 + 63 - e
        comm.append(contentsOf: [UInt8(exponent >> 8), UInt8(exponent & 255)])
        for k in (0..<8).reversed() { comm.append(UInt8((m >> UInt64(8 * k)) & 255)) }
        if aifc { comm.append(contentsOf: Array("NONE".utf8)); comm.append(0); comm.append(0) }
        var ssnd = Data([0, 0, 0, 0, 0, 0, 0, 0])
        for n in 0..<frames {
            for c in channels {
                let v = Int(Int32((Double(c[n]) * Double(1 << (bits - 1))).rounded()))
                for k in (0..<bytes).reversed() { ssnd.append(UInt8((v >> (8 * k)) & 255)) }
            }
        }
        d.append(contentsOf: Array("FORM".utf8)); put32(4 + 8 + comm.count + 8 + ssnd.count)
        d.append(contentsOf: Array((aifc ? "AIFC" : "AIFF").utf8))
        d.append(contentsOf: Array("COMM".utf8)); put32(comm.count); d.append(comm)
        d.append(contentsOf: Array("SSND".utf8)); put32(ssnd.count); d.append(ssnd)
        _ = put16
        return d
    }

    func testWAVAndAIFFImportCarryTheFileRateAtEveryRate() throws {
        var left = [Float](repeating: 0, count: 64), right = left
        left[5] = 0.5; left[9] = -0.25; right[7] = 0.75
        for rate in Self.rates {
            let wav = try WAVFileWriter.data(channels: [left, right], sampleRate: Int(rate), format: .float32)
            let a = try SpeakerIRFileImporter.importFile(wav, name: "room.wav")
            XCTAssertEqual(a.filter.sampleRate, rate)
            XCTAssertEqual(a.filter.leftTaps, left)
            XCTAssertEqual(a.filter.rightTaps, right)
            XCTAssertEqual(a.filter.declaredLatencyFrames, 5)
            XCTAssertEqual(a.filter.name, "room")

            let pcm = try WAVFileWriter.data(channels: [left], sampleRate: Int(rate), format: .pcm24)
            let mono = try SpeakerIRFileImporter.importFile(pcm, name: "m.wav")
            XCTAssertNil(mono.filter.rightTaps)
            XCTAssertEqual(mono.filter.leftTaps[5], 0.5, accuracy: 1e-5)

            for aifc in [false, true] {
                let file = try SpeakerIRFileImporter.importFile(aiff(channels: [left, right], rate: rate, aifc: aifc), name: "r.aif")
                XCTAssertEqual(file.filter.sampleRate, rate, "\(rate)")
                XCTAssertEqual(file.filter.leftTaps[9], -0.25, accuracy: 1e-6)
                XCTAssertEqual(file.filter.rightTaps?[7] ?? 0, 0.75, accuracy: 1e-6)
            }
        }
    }

    func testImportedRateReachesE7RateAdaptation() throws {
        var h = [Float](repeating: 0, count: 256)
        h[10] = 1
        let imported = try SpeakerIRFileImporter.importFile(try WAVFileWriter.data(channels: [h], sampleRate: 48_000), name: "x.wav").filter
        XCTAssertThrowsError(try SpeakerIRRateAdapter.shared.validated(imported, outputSampleRate: 96_000, enabled: false))
        let adapted = try SpeakerIRRateAdapter.shared.validated(imported, outputSampleRate: 96_000, enabled: true)
        XCTAssertEqual(adapted.sampleRate, 96_000)
        XCTAssertGreaterThan(adapted.leftTaps.count, imported.leftTaps.count)
    }

    func testNonAudioAndOversizedFilesAreRefused() {
        XCTAssertThrowsError(try SpeakerIRFileImporter.importFile(Data("hello world, not audio".utf8), name: "x.wav")) {
            XCTAssertEqual($0 as? SpeakerIRFileImporter.ImportError, .notAudioFile)
        }
        XCTAssertThrowsError(try SpeakerIRFileImporter.importFile(Data([1, 2, 3]), name: "x.wav"))
    }

    // MARK: Screen fit (AGENTS.md section 13)

    func testNewTargetsFitAtBothReferenceSizes() throws {
        let model = FilterExportModel(snapshot: (twoPointOne(rate: 48_000), 3))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for target in [FilterExportModel.Target.camillaDSP, .biquadsAndFIR] {
                model.target = target
                let page = HostedPage(FilterExportSheet(model: model), size: size)
                let controls = page.controls.filter { [.popup, .segmented, .toggle, .button].contains($0.kind) }
                XCTAssertGreaterThanOrEqual(controls.count, 1, page.outline)
                for control in controls {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label)")
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) \(control.title) at \(size)")
                }
            }
        }
    }
}
