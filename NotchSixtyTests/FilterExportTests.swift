import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E17 S2: the WAV set writer, the Equalizer APO writer, rate conversion, the model and the sheet's screen fit.
@MainActor
final class FilterExportTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, laneB: UInt32 = 0, mask: UInt64 = 0,
                       capacity: UInt32 = 0, params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: laneB, laneMask: mask, capacityFrames: capacity, params: params)
    }

    private func spec(rate: Double, lanes: Int = 2, stages: [UnifiedGraphStageSpec]) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: UInt32(lanes), outputChannels: UInt32(lanes), stages: stages, denoiserPark: nil)
    }

    private func peqSpec(rate: Double) -> UnifiedGraphSpec {
        spec(rate: rate, stages: [
            stage(N60_STAGE_GAIN, id: 1, params: [0.7]),
            stage(N60_STAGE_PEQ, id: 2, params: [0, 1_000, 6, 1, 1, 120, -4, 0.8, 2, 8_000, 3, 0.9, 0, 250, -3, 2.5])])
    }

    private func twoPointOne(rate: Double) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: 3, outputChannels: 3,
                         stages: [stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 2, -1, 120, 0, 0, 0, 0])], denoiserPark: nil)
    }

    /// A parametric-only text channel block (lines after `Channel: name` up to the next blank line).
    private func block(_ text: String, channel: String) -> [String] {
        var out: [String] = []
        var inside = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line == "Channel: \(channel)" { inside = true; continue }
            if inside { if line.isEmpty { break }; out.append(line) }
        }
        return out
    }

    // MARK: APO parametric

    func testPEQLinesReimportToTheSameBands() throws {
        let plan = FilterExportPlan(spec: peqSpec(rate: 48_000))
        let set = try ExportImpulseRenderer.render(plan: plan)
        let result = try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: 48_000))
        XCTAssertEqual(result.parametricChannels, ["L", "R"])
        let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
        let parsed = EqualizerAPOCodec.parse(block(text, channel: "L").joined(separator: "\n"))
        XCTAssertEqual(parsed.bands.count, 4)
        let expected: [(EQFilterType, Double, Double, Double)] = [(.peaking, 1_000, 6, 1), (.lowShelf, 120, -4, 0.8), (.highShelf, 8_000, 3, 0.9), (.peaking, 250, -3, 2.5)]
        for (band, e) in zip(parsed.bands, expected) {
            XCTAssertEqual(band.type, e.0)
            XCTAssertEqual(band.frequencyHz, e.1, accuracy: 1e-3)
            XCTAssertEqual(band.gainDB, e.2, accuracy: 1e-3)
            XCTAssertEqual(band.q, e.3, accuracy: 1e-4)
        }
        XCTAssertEqual(parsed.preampDB ?? 0, 20 * log10(0.7), accuracy: 1e-3)
    }

    /// RBJ cookbook model of what Equalizer APO does with the written lines (peaking and shelves with Q).
    private func apoModelDB(lines: [String], rate: Double, at f: Double) -> Double {
        var total = 0.0
        let w = 2 * Double.pi * f / rate
        func resp(_ b: [Double], _ a: [Double]) -> Double {
            func h(_ c: [Double]) -> (Double, Double) { (c[0] + c[1] * cos(w) + c[2] * cos(2 * w), -(c[1] * sin(w) + c[2] * sin(2 * w))) }
            let (nr, ni) = h(b), (dr, di) = h(a)
            return 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di))
        }
        for line in lines {
            if line.hasPrefix("Preamp:") { total += Double(line.split(separator: " ")[1]) ?? 0; continue }
            guard line.contains(": ON "), let band = EqualizerAPOCodec.parse(line).bands.first else { continue }
            let a = pow(10, band.gainDB / 40), w0 = 2 * Double.pi * band.frequencyHz / rate, alpha = sin(w0) / (2 * band.q)
            let c = cos(w0), sq = 2 * sqrt(a) * alpha
            switch band.type {
            case .peaking: total += resp([1 + alpha * a, -2 * c, 1 - alpha * a], [1 + alpha / a, -2 * c, 1 - alpha / a])
            case .lowShelf:
                total += resp([a * ((a + 1) - (a - 1) * c + sq), 2 * a * ((a - 1) - (a + 1) * c), a * ((a + 1) - (a - 1) * c - sq)],
                              [(a + 1) + (a - 1) * c + sq, -2 * ((a - 1) + (a + 1) * c), (a + 1) + (a - 1) * c - sq])
            case .highShelf:
                total += resp([a * ((a + 1) + (a - 1) * c + sq), -2 * a * ((a - 1) + (a + 1) * c), a * ((a + 1) + (a - 1) * c - sq)],
                              [(a + 1) - (a - 1) * c + sq, 2 * ((a - 1) - (a + 1) * c), (a + 1) - (a - 1) * c - sq])
            default: break
            }
        }
        return total
    }

    func testAPOModelMatchesTheLiveRenderAtEveryRate() throws {
        for rate in Self.rates {
            let plan = FilterExportPlan(spec: peqSpec(rate: rate))
            let set = try ExportImpulseRenderer.render(plan: plan)
            let headroom = ExportHeadroom.measure(set)
            let result = try APOExportWriter.build(set: set, plan: plan, headroom: headroom, options: .init(rate: rate))
            let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
            let global = text.split(separator: "\n").filter { $0.hasPrefix("Preamp:") }.compactMap { Double($0.split(separator: " ")[1]) }.first ?? 0
            let lines = ["Preamp: \(global) dB"] + block(text, channel: "L")
            var f = 20.0
            while f <= min(20_000, 0.45 * rate) {
                let live = ExportHeadroom.magnitudeDB(set.impulses[0][0], sampleRate: rate, hz: f) + headroom.gainDB
                XCTAssertEqual(apoModelDB(lines: lines, rate: rate, at: f), live, accuracy: 0.1, "\(f) Hz at \(rate)")
                f *= 1.4
            }
        }
    }

    func testPolarityAndDelayAreWrittenParametrically() throws {
        let s = spec(rate: 48_000, stages: [stage(N60_STAGE_GAIN, id: 1, laneA: 1, params: [-1]),
                                            stage(N60_STAGE_DELAY, id: 2, laneA: 0, capacity: 1_024, params: [480])])
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        let result = try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: 48_000))
        let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
        XCTAssertTrue(text.contains("Copy: R=-1*R"), text)
        XCTAssertTrue(text.contains("Delay: 10.00000 ms"), text)
    }

    func testTwoPointOneWritesCopyToSubAndLowHighPassSections() throws {
        for rate in [44_100.0, 96_000, 384_000] {
            let plan = FilterExportPlan(spec: twoPointOne(rate: rate))
            let set = try ExportImpulseRenderer.render(plan: plan)
            let result = try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: rate))
            let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
            XCTAssertTrue(text.contains("Copy: SUB="), text)
            XCTAssertEqual(result.parametricChannels, ["L", "R", "SUB"])
            XCTAssertNil(result.files.files["ir/SUB.wav"])
            // "Convolution only" keeps the rendered path (G7 is the default, not the only form).
            var options = APOExportWriter.Options(rate: rate)
            options.convolutionOnly = true
            let conv = try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: options)
            XCTAssertEqual(conv.convolutionChannels, ["L", "R", "SUB"])
            XCTAssertNotNil(conv.files.files["ir/SUB.wav"])
        }
    }

    func testOutputWithDifferentlyFilteredInputsIsRefusedWithAPointerToTheWAVSet() throws {
        var a = [Float](repeating: 0, count: 4_096), b = a
        a[0] = 1; b[3] = 0.5
        let set = ExportImpulseSet(sampleRate: 48_000, inputCount: 2, outputCount: 1, frames: 4_096, impulses: [[a], [b]],
                                   trimmedLatencyFrames: 0, silentPaths: [], warnings: [], ranOnMainThread: false)
        let plan = FilterExportPlan(spec: spec(rate: 48_000, stages: [stage(N60_STAGE_GAIN, id: 1, params: [1])]))
        XCTAssertThrowsError(try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: 48_000))) { error in
            guard case APOExportWriter.ExportError.refused(let reasons) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reasons.first?.contains("WAV set") ?? false)
            XCTAssertTrue(reasons.first?.contains("different filters") ?? false)
        }
    }

    func testConvolutionOnlyWritesNoParametricLines() throws {
        let plan = FilterExportPlan(spec: peqSpec(rate: 48_000))
        let set = try ExportImpulseRenderer.render(plan: plan)
        var options = APOExportWriter.Options(rate: 48_000)
        options.convolutionOnly = true
        let result = try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: options)
        let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
        XCTAssertFalse(text.contains("Filter 1:"))
        XCTAssertEqual(result.convolutionChannels, ["L", "R"])
        XCTAssertEqual(result.files.paths.sorted(), ["NotchSixty.txt", "ir/L.wav", "ir/R.wav"])
    }

    // MARK: WAV set

    func testMatrixLayoutWhenAnOutputMixesInputsAndPerChannelOtherwise() throws {
        let plan21 = FilterExportPlan(spec: twoPointOne(rate: 48_000))
        let set21 = try ExportImpulseRenderer.render(plan: plan21)
        XCTAssertEqual(WAVSetWriter.resolvedLayout(for: set21, choice: .automatic), .matrix)
        let built = try WAVSetWriter.build(set: set21, plan: plan21, headroom: ExportHeadroom.measure(set21), options: .init(rates: [48_000]))
        XCTAssertNotNil(built.files.files["48000/L_to_SUB.wav"])
        XCTAssertNotNil(built.files.files["48000/R_to_SUB.wav"])
        XCTAssertNil(built.files.files["48000/L_to_R.wav"])
        XCTAssertNotNil(built.files.files["README.txt"])

        let planS = FilterExportPlan(spec: peqSpec(rate: 48_000))
        let setS = try ExportImpulseRenderer.render(plan: planS)
        XCTAssertEqual(WAVSetWriter.resolvedLayout(for: setS, choice: .automatic), .perChannel)
        let stereo = try WAVSetWriter.build(set: setS, plan: planS, headroom: ExportHeadroom.measure(setS), options: .init(rates: [48_000, 96_000], format: .pcm24))
        XCTAssertEqual(stereo.files.paths.filter { $0.hasSuffix(".wav") }, ["48000/L.wav", "48000/R.wav", "96000/L.wav", "96000/R.wav"])
        XCTAssertTrue(stereo.manifest.notes.contains { $0.contains("nothing above 24.0 kHz") })

        let inter = try WAVSetWriter.build(set: setS, plan: planS, headroom: ExportHeadroom.measure(setS), options: .init(rates: [48_000], layout: .interleavedPerInput))
        XCTAssertEqual(inter.files.paths.filter { $0.hasSuffix(".wav") }, ["48000/L.wav", "48000/R.wav"])
    }

    func testBakedHeadroomBringsThePeakToMinusHalfADB() throws {
        let plan = FilterExportPlan(spec: peqSpec(rate: 48_000))
        let set = try ExportImpulseRenderer.render(plan: plan)
        let headroom = ExportHeadroom.measure(set)
        let built = try WAVSetWriter.build(set: set, plan: plan, headroom: headroom, options: .init(rates: [48_000]))
        let applied = headroom.applied(to: set)
        let again = ExportHeadroom.measure(applied)
        XCTAssertEqual(again.peakDB, built.manifest.gainDB == 0 ? headroom.peakDB : -0.5, accuracy: 0.05)
    }

    func testResamplingKeepsTheResponseFromEveryRateTo48And96() throws {
        for source in Self.rates {
            let set = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: peqSpec(rate: source)))
            for target in [48_000.0, 96_000] {
                let converted = try XCTUnwrap(ExportRateConverter.convert(set, to: target))
                XCTAssertEqual(converted.sampleRate, target)
                let top = 0.9 * min(source, target) / 2
                var f = 20.0
                while f <= top {
                    let a = ExportHeadroom.magnitudeDB(set.impulses[0][0], sampleRate: source, hz: f)
                    let b = ExportHeadroom.magnitudeDB(converted.impulses[0][0], sampleRate: target, hz: f)
                    XCTAssertEqual(b, a, accuracy: 0.05, "\(f) Hz, \(source) to \(target)")
                    f *= 1.35
                }
            }
        }
    }

    // MARK: Model, files, flag

    func testProduceWritesBothTargetsToDiskOffMain() async throws {
        let model = FilterExportModel(snapshot: (twoPointOne(rate: 48_000), 3))
        XCTAssertNil(model.unavailableReason)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("filterexport-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var config = model.configuration
        config.target = .wavSet
        let wav = try await FilterExportModel.produce(plan: try XCTUnwrap(model.plan), configuration: config)
        try wav.files.write(to: folder.appendingPathComponent("wav"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("wav/48000/L_to_SUB.wav").path))
        config.target = .equalizerAPO
        let apo = try await FilterExportModel.produce(plan: try XCTUnwrap(model.plan), configuration: config)
        try apo.files.write(to: folder.appendingPathComponent("apo"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("apo/NotchSixty.txt").path))
        XCTAssertThrowsError(try ExportFileSet(files: ["../x": Data()]).write(to: folder))
    }

    func testNoGraphDisablesExportWithAReason() {
        let model = FilterExportModel(snapshot: nil)
        XCTAssertNotNil(model.unavailableReason)
        XCTAssertFalse(model.canExport)
    }

    func testFlagIsRegisteredAndGraduated() {
        XCTAssertTrue(FeatureFlag.all.contains(.filterExport))
        XCTAssertEqual(FeatureFlag.filterExport.id, "e17.export")
        XCTAssertTrue(FeatureFlag.filterExport.graduated)
        XCTAssertTrue(FeatureFlag.filterExport.resolvedDefault)
    }

    // MARK: Screen fit (AGENTS.md section 13)

    func testSheetFitsAtBothReferenceSizes() throws {
        var s = twoPointOne(rate: 48_000)
        s.stages.append(stage(N60_STAGE_COMPRESSOR, id: 9, params: [-30, 8, 6, 1, 100, 0, 0, 0, 0, 0]))
        s.stages.append(stage(N60_STAGE_PROTECTION, id: 10))
        let model = FilterExportModel(snapshot: (s, 3))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for target in FilterExportModel.Target.allCases {
                model.target = target
                let page = HostedPage(FilterExportSheet(model: model), size: size)
                let controls = page.controls.filter { [.popup, .segmented, .toggle, .button].contains($0.kind) }
                XCTAssertGreaterThanOrEqual(controls.count, 1, page.outline)
                XCTAssertEqual(page.controls(of: .segmented).count, 1, page.outline)
                for control in controls {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label)")
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) \(control.title) at \(size)")
                }
            }
        }
    }
}
