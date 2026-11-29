import XCTest
@testable import NotchSixty

/// E17 S3 (design note 9, Q2, Q3): the miniDSP export. Coefficients are the core's own design (`n60_export_peq_biquad`),
/// files carry miniDSP's a1/a2 sign, a channel over the biquad or tap budget is refused with its numbers, and the exported
/// biquads reproduce the live render at the device's rate.
final class ExportMiniDSPTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: 0, laneMask: 0, capacityFrames: 0, params: params)
    }

    private func spec(rate: Double, stages: [UnifiedGraphStageSpec]) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: 2, outputChannels: 2, stages: stages, denoiserPark: nil)
    }

    private func named(_ id: String) -> MiniDSPDeviceProfile { MiniDSPDeviceProfile.all.first { $0.id == id }! }
    /// Flex Eight: 8 biquads per output and no output FIR.
    private var profile: MiniDSPDeviceProfile { named("flexeight") }
    /// 2x4 HD: 18 biquads per output and up to 2048 FIR taps per output.
    private var firProfile: MiniDSPDeviceProfile { named("2x4hd") }

    private func build(_ s: UnifiedGraphSpec, profile: MiniDSPDeviceProfile) throws -> MiniDSPWriter.Result {
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        return try MiniDSPWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(profile: profile))
    }

    /// Parses `biquadN,` blocks back to graph-convention sections (the file's a1 and a2 flipped back).
    private func parse(_ text: String) -> [MiniDSPWriter.Section] {
        var values: [String: Double] = [:]
        var out: [MiniDSPWriter.Section] = []
        for line in text.split(separator: "\n").map(String.init) {
            if line.hasPrefix("biquad") {
                if values.count == 5 { out.append(section(values)) }
                values = [:]
            } else {
                let parts = line.split(separator: "=").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ",")) }
                values[parts[0]] = Double(parts[1])
            }
        }
        if values.count == 5 { out.append(section(values)) }
        return out
    }

    private func section(_ v: [String: Double]) -> MiniDSPWriter.Section {
        .init(b0: v["b0"]!, b1: v["b1"]!, b2: v["b2"]!, a1: -v["a1"]!, a2: -v["a2"]!)
    }

    private func db(_ s: MiniDSPWriter.Section, rate: Double, f: Double) -> Double {
        let w = 2 * Double.pi * f / rate
        func h(_ a: Double, _ b: Double, _ c: Double) -> (Double, Double) { (a + b * cos(w) + c * cos(2 * w), -(b * sin(w) + c * sin(2 * w))) }
        let n = h(s.b0, s.b1, s.b2), d = h(1, s.a1, s.a2)
        return 10 * log10((n.0 * n.0 + n.1 * n.1) / (d.0 * d.0 + d.1 * d.1))
    }

    func testCoefficientsAreTheCoreDesignAtEveryRateForTypes0To7() {
        let types: [EQFilterType] = [.peaking, .lowShelf, .highShelf, .lowPass, .highPass, .notch, .allPass, .bandPass]
        for rate in Self.rates {
            for (index, type) in types.enumerated() {
                let band = EQBand(enabled: true, type: type, frequencyHz: 1_000, gainDB: 4, q: 1.3)
                var c = [Double](repeating: 0, count: 5)
                XCTAssertEqual(n60_eq_design_section(UInt32(index), rate, 1_000, 4, 1.3, &c), 1)
                let s = MiniDSPWriter.design(band, rate: rate)
                XCTAssertEqual(s.map { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }, c, "type \(index) at \(rate)")
            }
        }
    }

    func testA1AndA2SignsMatchAHandWorkedFixture() throws {
        // A 0 dB peaking section at 1 kHz, Q 1, rate 96 kHz: b = a in the RBJ form, so b0 = 1, b1 = a1, b2 = a2 (graph convention).
        // w0 = 2 pi 1000 / 96000, alpha = sin(w0) / 2; graph a1 = -2 cos(w0) / (1 + alpha); miniDSP's file carries +2 cos(w0) / (1 + alpha).
        let s = spec(rate: 96_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: [0, 1_000, 0, 1])])
        let result = try build(s, profile: profile)
        let text = try XCTUnwrap(result.files.text("L_biquads.txt"))
        let w0 = 2 * Double.pi * 1_000 / 96_000, alpha = sin(w0) / 2
        let expectedA1 = 2 * cos(w0) / (1 + alpha)
        let expectedA2 = -(1 - alpha) / (1 + alpha)
        let lines = text.split(separator: "\n").map(String.init)
        let a1 = try XCTUnwrap(lines.first { $0.hasPrefix("a1=") }.flatMap { Double($0.dropFirst(3).trimmingCharacters(in: CharacterSet(charactersIn: ","))) })
        let a2 = try XCTUnwrap(lines.first { $0.hasPrefix("a2=") }.flatMap { Double($0.dropFirst(3).trimmingCharacters(in: CharacterSet(charactersIn: ","))) })
        XCTAssertEqual(a1, expectedA1, accuracy: 1e-9)
        XCTAssertEqual(a2, expectedA2, accuracy: 1e-9)
        XCTAssertEqual(lines.count, profile.biquadsPerChannel * 6, "unused biquads are padded with unity sections")
        XCTAssertEqual(lines.suffix(6).first, "biquad\(profile.biquadsPerChannel),")
        XCTAssertEqual(lines.last, "a2=" + String(format: "%.15f", 0.0), "the last line has no trailing comma (it would count as another biquad)")
        XCTAssertEqual(lines.filter { $0.hasSuffix(",") }.count, lines.count - 1)
    }

    func testExportedBiquadsReproduceTheLiveResponseAtTheDeviceRate() throws {
        let rate = profile.sampleRate
        let s = spec(rate: rate, stages: [
            stage(N60_STAGE_GAIN, id: 1, params: [0.7]),
            stage(N60_STAGE_PEQ, id: 2, params: [0, 1_000, 6, 1, 1, 120, -4, 0.8, 2, 8_000, 3, 0.9, 5, 250, -3, 2.5])])
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        let result = try MiniDSPWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(profile: profile))
        let sections = parse(try XCTUnwrap(result.files.text("L_biquads.txt")))
        XCTAssertEqual(sections.count, profile.biquadsPerChannel)
        let h = set.impulses[0][0]
        // The live render includes the 0.7 input gain; the file carries filters only, gain is a hand entry.
        let gainDB = 20 * log10(0.7)
        for f in stride(from: 20.0, through: 20_000, by: 20_000.0 / 400) {
            var re = 0.0, im = 0.0
            let w = 2 * Double.pi * f / rate
            for (n, v) in h.enumerated() { re += Double(v) * cos(w * Double(n)); im -= Double(v) * sin(w * Double(n)) }
            let live = 10 * log10(re * re + im * im)
            let exported = sections.reduce(gainDB) { $0 + db($1, rate: rate, f: f) }
            XCTAssertEqual(exported, live, accuracy: 0.05, "at \(f) Hz")
        }
        XCTAssertTrue(try XCTUnwrap(result.files.text("settings.txt")).contains("L: gain"))
    }

    func testTwelveBandsOnATenBiquadChannelAreRefusedWithTheCounts() throws {
        var params: [Float] = []
        for k in 0..<12 { params += [0, Float(100 * (k + 1)), 2, 1] }
        let s = spec(rate: 96_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: params)])
        XCTAssertThrowsError(try build(s, profile: profile)) { error in
            guard case MiniDSPWriter.ExportError.refused(let reasons) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reasons.contains { $0.contains("needs 12 biquads") && $0.contains("has 8") }, "\(reasons)")
        }
    }

    func testMoreThanTenBiquadsWithinTheBudgetWarnAndStillWrite() throws {
        var params: [Float] = []
        for k in 0..<12 { params += [0, Float(100 * (k + 1)), 2, 1] }
        let s = spec(rate: 96_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: params)])
        let result = try build(s, profile: firProfile)
        XCTAssertFalse(result.biquadChannels.isEmpty)
        XCTAssertTrue(result.notes.contains { $0.contains("has 12 biquads") && $0.contains("first \(MiniDSPWriter.importBiquadLimit)") && $0.contains("remaining 2") }, "\(result.notes)")
        let settings = String(decoding: result.files.files["settings.txt"]!, as: UTF8.self)
        XCTAssertTrue(settings.contains("loads only the first"), "the warning is also written to settings.txt")
        // Ten or fewer: no warning.
        var few: [Float] = []
        for k in 0..<10 { few += [0, Float(100 * (k + 1)), 2, 1] }
        let ok = try build(spec(rate: 96_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: few)]), profile: firProfile)
        XCTAssertFalse(ok.notes.contains { $0.contains("loads only the first") })
    }

    func testUnstableAndOutOfRangeSectionsAreRefused() throws {
        XCTAssertFalse(MiniDSPWriter.isStable(.init(b0: 1, b1: 0, b2: 0, a1: 0, a2: 1.0)))
        XCTAssertFalse(MiniDSPWriter.isStable(.init(b0: 1, b1: 0, b2: 0, a1: 2.1, a2: 1.1)))
        XCTAssertTrue(MiniDSPWriter.isStable(.init(b0: 1, b1: 0, b2: 0, a1: -1.5, a2: 0.7)))
        // A band above Nyquist at the device rate cannot be designed.
        let high = spec(rate: 96_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: [0, 60_000, 3, 1])])
        XCTAssertThrowsError(try build(high, profile: profile))
        // A low-frequency section at 96 kHz has a1 near -2: outside a profile whose limit is 1.5.
        var tight = profile
        tight.coefficientLimit = 1.5
        let low = spec(rate: 96_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: [0, 30, 6, 1])])
        XCTAssertThrowsError(try build(low, profile: tight)) { error in
            guard case MiniDSPWriter.ExportError.refused(let reasons) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reasons.contains { $0.contains("outside") }, "\(reasons)")
        }
        XCTAssertNoThrow(try build(low, profile: profile))
    }

    func testFIRChannelsRespectTheTapBudgetAndDevicesWithoutFIRRefuse() throws {
        let rate = firProfile.sampleRate
        let short = spec(rate: rate, stages: [stage(N60_STAGE_ROOM_FIR, id: 1, params: [0.5, 0, 0.25, 0, -0.125])])
        let ok = try build(short, profile: firProfile)
        XCTAssertEqual(ok.firChannels, ["L", "R"])
        let file = try XCTUnwrap(ok.files.text("L_fir.txt"))
        XCTAssertEqual(file.split(separator: "\n").count, firProfile.firTaps)
        XCTAssertEqual(Double(file.split(separator: "\n")[0]) ?? 0, 0.5, accuracy: 1e-6)

        var long = [Float](repeating: 0, count: firProfile.firTaps + 400)
        long[0] = 0.5
        long[long.count - 1] = 0.25
        let over = spec(rate: rate, stages: [stage(N60_STAGE_ROOM_FIR, id: 1, params: long)])
        XCTAssertThrowsError(try build(over, profile: firProfile)) { error in
            guard case MiniDSPWriter.ExportError.refused(let reasons) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reasons.contains { $0.contains("taps") && $0.contains("has \(firProfile.firTaps)") }, "\(reasons)")
        }
        XCTAssertThrowsError(try build(short, profile: profile)) { error in
            guard case MiniDSPWriter.ExportError.refused(let reasons) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reasons.contains { $0.contains("no output FIR") }, "\(reasons)")
        }
    }

    func testProfilesCarryTheConfirmedFiguresAndCautionUnverifiedOnes() {
        let flex = named("flexeight"), hd = named("2x4hd")
        XCTAssertEqual(flex.biquadsPerChannel, 8)
        XCTAssertEqual(flex.firTaps, 0, "Flex Eight's FIR is on its inputs only")
        XCTAssertEqual(hd.biquadsPerChannel, 18)
        XCTAssertEqual(hd.firTaps, 2_048)
        for p in MiniDSPDeviceProfile.all {
            XCTAssertEqual(p.sampleRate, 96_000)
            XCTAssertFalse(p.limitsChecked, "the coefficient range is unverified for \(p.name)")
            XCTAssertTrue(p.cautionText?.contains("coefficient range") == true)
        }
    }

    func testStaticCrossfeedIsRefusedAndTheSheetModelReportsIt() throws {
        let s = spec(rate: 96_000, stages: [UnifiedGraphStageSpec(kind: N60_STAGE_CROSSFEED.rawValue, stageId: 1, laneA: 0, laneB: 1, laneMask: 0, capacityFrames: 0, params: [0.3])])
        let plan = FilterExportPlan(spec: s)
        XCTAssertNotNil(plan.miniDSPRefusal)
        let set = try ExportImpulseRenderer.render(plan: plan)
        XCTAssertThrowsError(try MiniDSPWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(profile: profile)))
    }

    @MainActor
    func testModelProducesMiniDSPFilesThroughTheSheetPath() async throws {
        let s = spec(rate: 96_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: [0, 1_000, 3, 1])])
        let model = FilterExportModel(snapshot: (spec: s, lanes: 2), appVersion: "test")
        model.target = .miniDSP
        XCTAssertTrue(model.canExport)
        let output = try await FilterExportModel.produce(plan: try XCTUnwrap(model.plan), configuration: model.configuration)
        XCTAssertNotNil(output.files.text("L_biquads.txt"))
        XCTAssertNotNil(output.files.text("settings.txt"))
        XCTAssertEqual(model.folderName, "NotchSixty-\(MiniDSPDeviceProfile.all[0].id)")
    }
}
