import XCTest
@testable import NotchSixty

/// E17 S2b: bass management as LP/HP sections (G7), static crossfeed and binaural in the WAV matrix and Equalizer APO exports,
/// the matrix manifest, and the HRTF licence refusal (G1). Behavioural: the exported impulses are compared with an independent
/// render of the same spec, and the APO text with an RBJ model of what Equalizer APO builds from it.
final class ExportStaticTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, laneB: UInt32 = 0, mask: UInt64 = 0,
                       params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: laneB, laneMask: mask, capacityFrames: 0, params: params)
    }

    private func spec(rate: Double, lanes: Int, outputs: Int? = nil, stages: [UnifiedGraphStageSpec]) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: UInt32(lanes), outputChannels: UInt32(outputs ?? lanes),
                         stages: stages, denoiserPark: nil)
    }

    private func block(_ text: String, channel: String) -> [String] {
        var out: [String] = [], inside = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line == "Channel: \(channel)" { inside = true; continue }
            if inside { if line.isEmpty { break }; out.append(line) }
        }
        return out
    }

    /// APO's biquads for low-pass and high-pass lines (RBJ), in dB at `f`.
    private func apoModelDB(lines: [String], rate: Double, at f: Double) -> Double {
        var total = 0.0
        let w = 2 * Double.pi * f / rate
        for line in lines {
            guard line.contains(": ON "), let band = EqualizerAPOCodec.parse(line).bands.first else { continue }
            let w0 = 2 * Double.pi * band.frequencyHz / rate, alpha = sin(w0) / (2 * band.q), c = cos(w0)
            let b: [Double], a = [1 + alpha, -2 * c, 1 - alpha]
            switch band.type {
            case .lowPass: b = [(1 - c) / 2, 1 - c, (1 - c) / 2]
            case .highPass: b = [(1 + c) / 2, -(1 + c), (1 + c) / 2]
            default: XCTFail("unexpected band type \(band.type)"); continue
            }
            func h(_ k: [Double]) -> Double {
                let re = k[0] + k[1] * cos(w) + k[2] * cos(2 * w), im = -(k[1] * sin(w) + k[2] * sin(2 * w))
                return re * re + im * im
            }
            total += 10 * log10(h(b) / h(a))
        }
        return total
    }

    // MARK: G7 bass management

    func testBassManagementIsWrittenAsLowAndHighPassSectionsAtEveryRate() throws {
        let variants: [(String, [Float])] = [
            ("LR4", [80, -3, 2, -1, 120, 0, 2, 0, 0]),
            ("LR8 steep", [80, 0, 2, -1, 120, 0, 0, 0, 0, 0, 2, 8, 2, 8]),
            ("Butterworth 4", [100, 0, 2, -1, 120, 0, 0, 1, 0, 0, 0, 4, 0, 4]),
        ]
        for rate in Self.rates {
            for (name, params) in variants {
                let s = spec(rate: rate, lanes: 3, stages: [stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: params)])
                let plan = FilterExportPlan(spec: s)
                let set = try ExportImpulseRenderer.render(plan: plan)
                let headroom = ExportHeadroom.measure(set)
                let result = try APOExportWriter.build(set: set, plan: plan, headroom: headroom, options: .init(rate: rate))
                let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
                XCTAssertEqual(result.parametricChannels, ["L", "R", "SUB"], "\(name) at \(rate)\n\(text)")
                XCTAssertTrue(result.convolutionChannels.isEmpty, "\(name) at \(rate)")
                XCTAssertTrue(text.contains("Copy: SUB="), text)
                XCTAssertTrue(text.contains("HPQ") && text.contains("LPQ"), text)
                XCTAssertNil(result.files.files["ir/SUB.wav"])
                // Model against the live render: L alone (high-pass) and L into SUB (low-pass x redirect x gain).
                let weight = pow(10, Double(params[1]) / 20) * pow(10, Double(params[6]) / 20) * (params[7] != 0 ? -1 : 1)
                var f = 20.0
                while f <= min(20_000, 0.45 * rate) {
                    let hp = apoModelDB(lines: block(text, channel: "L"), rate: rate, at: f) + headroom.gainDB
                    let liveHP = ExportHeadroom.magnitudeDB(set.impulses[0][0], sampleRate: rate, hz: f) + headroom.gainDB
                    if liveHP > -40 { XCTAssertEqual(hp, liveHP, accuracy: 0.1, "\(name) L \(f) Hz at \(rate)") }
                    let lp = apoModelDB(lines: block(text, channel: "SUB"), rate: rate, at: f) + 20 * log10(abs(weight)) + headroom.gainDB
                    let liveLP = ExportHeadroom.magnitudeDB(set.impulses[0][2], sampleRate: rate, hz: f) + headroom.gainDB
                    if liveLP > -40 { XCTAssertEqual(lp, liveLP, accuracy: 0.1, "\(name) SUB \(f) Hz at \(rate)") }
                    f *= 1.35
                }
            }
        }
    }

    func testBassManagementKeepsTheSubPolarityInTheCopyLine() throws {
        let s = spec(rate: 48_000, lanes: 3, stages: [stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 2, -1, 120, 0, 0, 1, 0])])
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        let text = try XCTUnwrap(APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: 48_000)).files.text(APOExportWriter.mainFile))
        XCTAssertTrue(text.contains("Copy: SUB=-1*L+-1*R"), text)
    }

    func testBassManagementWithAnLFELaneIsNotDescribedAsSections() throws {
        let s = spec(rate: 48_000, lanes: 4, stages: [stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 3, 2, 120, 0, 0, 0, 0])])
        XCTAssertNil(APOExportWriter.BassPlan.parse(s))
        XCTAssertNotNil(APOExportWriter.BassPlan.parse(spec(rate: 48_000, lanes: 3, stages: [stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 2, -1, 120, 0, 0, 0, 0])])))
    }

    func testStagesAroundBassManagementJoinTheLaneSections() throws {
        let s = spec(rate: 96_000, lanes: 3, stages: [
            stage(N60_STAGE_PEQ, id: 2, params: [0, 1_000, 4, 1.2]),
            stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 2, -1, 120, 0, 0, 0, 0]),
            stage(N60_STAGE_OUTPUT_GAIN, id: 3, laneA: 2, params: [0.5])])
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        let result = try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: 96_000))
        let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
        let sub = block(text, channel: "SUB")
        XCTAssertEqual(sub.filter { $0.contains("LPQ") }.count, 2)
        XCTAssertEqual(sub.filter { $0.contains("PK") }.count, 1, "an EQ ahead of bass management reaches the sub too")
        XCTAssertTrue(sub.contains { $0.hasPrefix("Preamp: -6.02") }, "\(sub)")
        XCTAssertEqual(block(text, channel: "L").filter { $0.contains("HPQ") }.count, 2)
    }

    // MARK: Crossfeed

    private func independentResponse(_ spec: UnifiedGraphSpec, input: Int, frames: Int) throws -> [[Float]] {
        let host = try UnifiedGraphHost(spec: spec)
        defer { host.release() }
        var perOutput = [[Float]](repeating: [], count: Int(spec.outputChannels))
        var rendered = 0
        while rendered < frames {
            var pulse = [[Float]](repeating: [Float](repeating: 0, count: 1_024), count: Int(spec.inputChannels))
            if rendered == 0 { pulse[input][0] = 1 }
            let out = try host.processOffline(input: pulse, frames: 1_024)
            for o in 0..<perOutput.count { perOutput[o] += out[o] }
            rendered += 1_024
        }
        return perOutput
    }

    /// Exported path versus an independent render, in magnitude (the export trims latency, which does not change it).
    private func assertMatches(set: ExportImpulseSet, spec: UnifiedGraphSpec, tolerance: Double, _ label: String) throws {
        for i in 0..<set.inputCount {
            let live = try independentResponse(spec, input: i, frames: set.frames + 2_048)
            for o in 0..<set.outputCount where !set.isSilent(input: i, output: o) {
                let peak = ExportHeadroom.magnitudeDB(live[o], sampleRate: set.sampleRate, hz: 1_000)
                var f = 30.0
                while f <= 0.45 * set.sampleRate {
                    let a = ExportHeadroom.magnitudeDB(set.impulses[i][o], sampleRate: set.sampleRate, hz: f)
                    let b = ExportHeadroom.magnitudeDB(live[o], sampleRate: set.sampleRate, hz: f)
                    if b > peak - 40 { XCTAssertEqual(a, b, accuracy: tolerance, "\(label) \(i)->\(o) \(f) Hz") }
                    f *= 1.6
                }
            }
        }
    }

    func testStereoCrossfeedWritesFourFiltersThatMatchTheLivePathsAtEveryRate() throws {
        for rate in Self.rates {
            let s = spec(rate: rate, lanes: 2, stages: [stage(N60_STAGE_CROSSFEED, id: 1, laneA: 0, laneB: 1, params: [0.3])])
            let plan = FilterExportPlan(spec: s)
            let set = try ExportImpulseRenderer.render(plan: plan)
            XCTAssertEqual(set.inputCount * set.outputCount, 4)
            XCTAssertTrue(set.silentPaths.isEmpty, "L->R and R->L carry the crossfeed at \(rate)")
            try assertMatches(set: set, spec: plan.renderSpec, tolerance: 0.01, "crossfeed \(rate)")
            let built = try WAVSetWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rates: [rate]))
            XCTAssertEqual(built.manifest.layout, .matrix)
            let wavs = built.files.paths.filter { $0.hasSuffix(".wav") }
            XCTAssertEqual(wavs.count, 4)
            XCTAssertTrue(wavs.contains { $0.hasSuffix("L_to_R.wav") } && wavs.contains { $0.hasSuffix("R_to_L.wav") })
            let info = try XCTUnwrap(built.manifest.staticRendering)
            XCTAssertEqual(info.filterCount, 4)
            XCTAssertTrue(info.mode.contains("static"))
            XCTAssertEqual(info.stages, ["Crossfeed"])
        }
    }

    func testEqualizerAPOWritesAFlatCrossfeedAsACopyLine() throws {
        let s = spec(rate: 48_000, lanes: 2, stages: [stage(N60_STAGE_CROSSFEED, id: 1, laneA: 0, laneB: 1, params: [0.3])])
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        let result = try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: 48_000))
        let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
        XCTAssertTrue(text.contains("Copy: L=") && text.contains("R="), text)
        XCTAssertTrue(text.contains("*R") && text.contains("*L"), text)
    }

    // MARK: Binaural

    private func binauralSpec(rate: Double, layout: OutputProgramLayout) throws -> UnifiedGraphSpec {
        var asset = BinauralProfileAsset.validationStereo(sampleRate: 48_000)
        if rate != 48_000 { asset = try asset.resampled(to: rate) }
        var profile = HeadphoneDeviceProfileConfiguration()
        profile.programLayout = layout
        return try UnifiedGraphTranslator.binauralSpec(
            asset: asset, layout: layout, profile: profile, outputChannels: 2, sampleRate: rate, headTracking: false,
            outputProtection: nil).get()
    }

    private func generic(_ layout: OutputProgramLayout) -> ExportStaticContext {
        ExportStaticContext(inputNames: layout.roles.map(ExportStaticContext.shortName), layoutName: layout.displayName,
                            hrtf: ExportHRTFSet(name: "Validation HRTF", licence: "CC0", verdict: .allowed(note: "CC0")))
    }

    func testSevenOneBinauralWritesSixteenFiltersThatMatchTheLiveGraphAtEveryRate() throws {
        for rate in Self.rates {
            let s = try binauralSpec(rate: rate, layout: .sevenOne)
            let plan = FilterExportPlan(spec: s, staticContext: generic(.sevenOne))
            XCTAssertTrue(plan.hasBinauralStage)
            let set = try ExportImpulseRenderer.render(plan: plan)
            XCTAssertEqual(set.inputCount, 8)
            try assertMatches(set: set, spec: plan.renderSpec, tolerance: 0.01, "binaural \(rate)")
            let built = try WAVSetWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rates: [rate]))
            let wavs = built.files.paths.filter { $0.hasSuffix(".wav") }
            XCTAssertEqual(wavs.count, 16, "\(rate)")
            XCTAssertTrue(wavs.contains { $0.hasSuffix("SL_to_R.wav") }, "\(wavs)")
            let info = try XCTUnwrap(built.manifest.staticRendering)
            XCTAssertEqual(info.filterCount, 16)
            XCTAssertEqual(info.hrtfSet, "Validation HRTF")
            XCTAssertEqual(info.hrtfLicence, "CC0")
            XCTAssertTrue(info.mode.contains("static"))
            let json = try XCTUnwrap(built.files.text("manifest.json"))
            XCTAssertTrue(json.contains("Validation HRTF") && json.contains("static, no head tracking"))
        }
    }

    func testMatrixFilterCountsForEachLayout() throws {
        for (layout, count) in [(OutputProgramLayout.fiveOne, 12), (.sevenOne, 16), (.sevenOneFour, 24)] {
            let s = try binauralSpec(rate: 48_000, layout: layout)
            let plan = FilterExportPlan(spec: s, staticContext: generic(layout))
            let set = try ExportImpulseRenderer.render(plan: plan)
            XCTAssertEqual(plan.staticRendering(set: set)?.filterCount, count, "\(layout)")
        }
    }

    // MARK: G1 licence

    func testLicenceVerdicts() {
        let allowed = ["CC0 1.0", "Public Domain", "CC BY 4.0", "CC-BY-SA 3.0", "https://creativecommons.org/licenses/by/4.0/", "MIT", "BSD 3-Clause", "Apache 2.0"]
        for text in allowed { XCTAssertTrue(ExportHRTFLicence.evaluate(text, setName: "S").isAllowed, text) }
        let refused = ["CC BY-NC 4.0", "CC BY-NC-SA 3.0", "https://creativecommons.org/licenses/by-nd/4.0/", "All rights reserved", "", "   ", "Some research agreement"]
        for text in refused { XCTAssertFalse(ExportHRTFLicence.evaluate(text, setName: "S").isAllowed, text) }
        XCTAssertFalse(ExportHRTFLicence.evaluate(nil, setName: "S").isAllowed)
        XCTAssertTrue(ExportHRTFLicence.evaluate("CC BY-NC 4.0", setName: "KEMAR").reason?.contains("KEMAR") == true)
    }

    func testBuiltInGeneratedSetIsAllowedAndAnImportWithoutALicenceIsNot() throws {
        let generic = ExportHRTFSet.resolve(reference: GenericHRTF.reference) { _ in nil }
        XCTAssertTrue(generic.verdict.isAllowed)
        var asset = BinauralProfileAsset.validationStereo()
        var reference = asset.reference
        let unlicensed = ExportHRTFSet.resolve(reference: reference) { _ in asset }
        XCTAssertFalse(unlicensed.verdict.isAllowed)
        asset.importProvenance = SOFAImportProvenance(
            sourceFileName: "x.sofa", sourceLicense: "CC BY 4.0", title: nil, measurementCount: 1, receiverCount: 2, emitterCount: 1,
            sourceTapCount: 16, delayBakeCommonOffsetSamples: 0, fractionalDelayKernelRadius: 0)
        reference = asset.reference
        XCTAssertTrue(ExportHRTFSet.resolve(reference: reference) { _ in asset }.verdict.isAllowed)
        asset.importProvenance?.sourceLicense = "CC BY-NC 4.0"
        XCTAssertFalse(ExportHRTFSet.resolve(reference: reference) { _ in asset }.verdict.isAllowed)
        XCTAssertFalse(ExportHRTFSet.resolve(reference: reference) { _ in nil }.verdict.isAllowed, "an unreadable set has no known licence")
    }

    @MainActor
    func testANonRedistributableSetIsRefusedByBothWritersAndTheModel() throws {
        let s = try binauralSpec(rate: 48_000, layout: .fiveOne)
        var context = generic(.fiveOne)
        context.hrtf = ExportHRTFSet(name: "Lab HRTF", licence: "CC BY-NC 4.0", verdict: ExportHRTFLicence.evaluate("CC BY-NC 4.0", setName: "Lab HRTF"))
        let plan = FilterExportPlan(spec: s, staticContext: context)
        let set = try ExportImpulseRenderer.render(plan: plan)
        let headroom = ExportHeadroom.measure(set)
        XCTAssertThrowsError(try WAVSetWriter.build(set: set, plan: plan, headroom: headroom, options: .init(rates: [48_000]))) { error in
            guard case WAVSetWriter.WriteError.licenceRefused(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("Lab HRTF") && reason.contains("CC BY-NC 4.0"), reason)
        }
        XCTAssertThrowsError(try APOExportWriter.build(set: set, plan: plan, headroom: headroom, options: .init(rate: 48_000)))
        let model = FilterExportModel(snapshot: (s, 2), staticContext: context)
        XCTAssertNotNil(model.licenceRefusal)
        XCTAssertFalse(model.canExport)
        // The same chain with an unknown set is refused too; with an allowed set the model can export.
        XCTAssertNotNil(FilterExportPlan(spec: s).licenceRefusal)
        XCTAssertTrue(FilterExportModel(snapshot: (s, 2), staticContext: generic(.fiveOne)).canExport)
    }

    func testCrossfeedNeedsNoHRTFLicence() throws {
        let s = spec(rate: 48_000, lanes: 2, stages: [stage(N60_STAGE_CROSSFEED, id: 1, laneA: 0, laneB: 1, params: [0.3])])
        XCTAssertNil(FilterExportPlan(spec: s).licenceRefusal)
    }

    @MainActor
    func testSheetFitsWithALicenceRefusal() throws {
        let s = try binauralSpec(rate: 48_000, layout: .fiveOne)
        let model = FilterExportModel(snapshot: (s, 2))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(FilterExportSheet(model: model), size: size)
            for control in page.controls.filter({ [.popup, .segmented, .toggle, .button].contains($0.kind) }) {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.title) at \(size)")
            }
        }
    }
}
