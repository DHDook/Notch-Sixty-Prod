import Foundation

/// E17 S2 (behind `e17.export`): the export sheet's model. It reads the published graph spec (what the core renders, design
/// note 1), never the UI models, and renders and writes off the main actor.
@MainActor
final class FilterExportModel: ObservableObject {
    enum Target: String, CaseIterable, Identifiable, Sendable {
        case wavSet = "WAV set"
        case equalizerAPO = "APO"
        case miniDSP = "miniDSP"
        case camillaDSP = "CamillaDSP"
        case biquadsAndFIR = "Biquads+FIR"
        var id: String { rawValue }
    }

    enum FormatChoice: String, CaseIterable, Identifiable, Sendable {
        case float32 = "Float 32"
        case pcm24 = "PCM 24"
        var id: String { rawValue }
        var sample: WAVFileWriter.SampleFormat { self == .float32 ? .float32 : .pcm24 }
    }

    /// 0 lets the response decide the length (design note 3); otherwise frames.
    static let lengthChoices: [Int] = [0, 4_096, 16_384, 65_536, 262_144]

    let plan: FilterExportPlan?
    let liveRate: Double
    /// Why Export is unavailable (no graph, legacy kernel, nothing audible), or nil.
    let unavailableReason: String?

    @Published var target: Target = .wavSet
    @Published var wavRates: Set<Double>
    @Published var apoRate: Double
    @Published var format: FormatChoice = .float32
    @Published var interleavedPerInput = false
    @Published var lengthFrames = 0
    @Published var convolutionOnly = false
    @Published var miniDSPProfileID = MiniDSPDeviceProfile.all[0].id
    @Published private(set) var busy = false
    @Published var message: String?

    init(snapshot: (spec: UnifiedGraphSpec, lanes: Int)?, staticContext: ExportStaticContext = ExportStaticContext(),
         appVersion: String = FilterExportModel.bundleVersion) {
        self.appVersion = appVersion
        if let snapshot {
            let plan = FilterExportPlan(spec: snapshot.spec, staticContext: staticContext)
            self.plan = plan
            liveRate = snapshot.spec.sampleRate
            unavailableReason = plan.isEmpty ? "Nothing audible is left to export: every stage is excluded or not a filter." : nil
        } else {
            plan = nil
            liveRate = 48_000
            unavailableReason = "Export needs the running graph. Start playback on the new engine first; the legacy kernel has no export."
        }
        wavRates = [liveRate]
        apoRate = liveRate
    }

    let appVersion: String

    nonisolated static var bundleVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    var rateOptions: [Double] { ExportRateConverter.offeredRates(live: liveRate) }
    var exclusions: [FilterExportExclusion] { plan?.exclusions ?? [] }
    var staticOnlyNames: [String] { plan?.staticOnlyStageNames ?? [] }
    /// G1: why the HRTF set's licence blocks the export, or nil.
    var licenceRefusal: String? { plan?.licenceRefusal }
    var canExport: Bool {
        guard unavailableReason == nil, licenceRefusal == nil, !busy else { return false }
        if target == .miniDSP { return plan?.miniDSPRefusal == nil }
        return target != .wavSet || !wavRates.isEmpty
    }

    var miniDSPProfile: MiniDSPDeviceProfile {
        MiniDSPDeviceProfile.all.first { $0.id == miniDSPProfileID } ?? MiniDSPDeviceProfile.all[0]
    }
    /// Why miniDSP cannot take the chain (static crossfeed or binaural stages), shown while that target is chosen.
    var miniDSPRefusal: String? { plan?.miniDSPRefusal }

    static func rateText(_ rate: Double) -> String {
        let k = rate / 1_000
        return k.rounded() == k ? "\(Int(k)) kHz" : String(format: "%.1f kHz", k)
    }

    static func lengthText(_ frames: Int) -> String { frames == 0 ? "Automatic" : "\(frames) frames" }

    struct Configuration: Sendable {
        var target: Target
        var rates: [Double]
        var apoRate: Double
        var format: WAVFileWriter.SampleFormat
        var interleavedPerInput: Bool
        var fixedFrames: Int?
        var convolutionOnly: Bool
        var miniDSP: MiniDSPDeviceProfile
        var appVersion: String
    }

    struct Output: Sendable {
        var files: ExportFileSet
        var summary: String
        var warnings: [String]
    }

    var configuration: Configuration {
        Configuration(
            target: target, rates: rateOptions.filter { wavRates.contains($0) }, apoRate: apoRate, format: format.sample,
            interleavedPerInput: interleavedPerInput, fixedFrames: lengthFrames == 0 ? nil : lengthFrames,
            convolutionOnly: convolutionOnly, miniDSP: miniDSPProfile, appVersion: appVersion)
    }

    /// Renders (off the main actor) and builds the files for `configuration`. Pure of UI; tests call it directly.
    nonisolated static func produce(plan: FilterExportPlan, configuration c: Configuration) async throws -> Output {
        let set = try await ExportImpulseRenderer.renderOffMain(plan: plan, options: ExportRenderOptions(fixedFrames: c.fixedFrames))
        return try await Task.detached(priority: .utility) {
            let headroom = ExportHeadroom.measure(set)
            switch c.target {
            case .wavSet:
                var options = WAVSetWriter.Options(rates: c.rates, format: c.format, layout: c.interleavedPerInput ? .interleavedPerInput : .automatic)
                options.appVersion = c.appVersion
                let built = try WAVSetWriter.build(set: set, plan: plan, headroom: headroom, options: options)
                let summary = "\(built.files.paths.count) files, layout \(built.manifest.layout.rawValue), gain \(String(format: "%.2f", headroom.gainDB)) dB."
                return Output(files: built.files, summary: summary, warnings: built.manifest.notes)
            case .equalizerAPO:
                var options = APOExportWriter.Options(rate: c.apoRate, format: c.format)
                options.convolutionOnly = c.convolutionOnly
                options.appVersion = c.appVersion
                let built = try APOExportWriter.build(set: set, plan: plan, headroom: headroom, options: options)
                let summary = "Parametric: \(built.parametricChannels.joined(separator: ", ").nilIfEmpty ?? "none"). Convolution: \(built.convolutionChannels.joined(separator: ", ").nilIfEmpty ?? "none")."
                return Output(files: built.files, summary: summary, warnings: set.warnings + built.notes)
            case .miniDSP:
                let built = try MiniDSPWriter.build(set: set, plan: plan, headroom: headroom, options: .init(profile: c.miniDSP, appVersion: c.appVersion))
                let summary = "Biquads: \(built.biquadChannels.joined(separator: ", ").nilIfEmpty ?? "none"). FIR: \(built.firChannels.joined(separator: ", ").nilIfEmpty ?? "none")."
                var warnings = set.warnings + built.notes
                if let caution = c.miniDSP.cautionText { warnings.append(caution) }
                return Output(files: built.files, summary: summary, warnings: warnings)
            case .camillaDSP, .biquadsAndFIR:
                let options = CorrectionInterchangeWriter.Options(
                    kind: c.target == .camillaDSP ? .camillaDSP : .biquadsAndFIR, rate: c.apoRate, format: c.format, appVersion: c.appVersion)
                let built = try CorrectionInterchangeWriter.build(set: set, plan: plan, headroom: headroom, options: options)
                let summary = "Biquads: \(built.parametricChannels.joined(separator: ", ").nilIfEmpty ?? "none"). FIR: \(built.firChannels.joined(separator: ", ").nilIfEmpty ?? "none")."
                return Output(files: built.files, summary: summary, warnings: set.warnings + built.notes)
            }
        }.value
    }

    var folderName: String {
        switch target {
        case .wavSet: return "NotchSixty-WAV-set"
        case .equalizerAPO: return "NotchSixty-EqualizerAPO"
        case .miniDSP: return "NotchSixty-\(miniDSPProfile.id)"
        case .camillaDSP: return "NotchSixty-CamillaDSP"
        case .biquadsAndFIR: return "NotchSixty-biquads-and-FIR"
        }
    }

    func export(into parent: URL) async {
        guard let plan, canExport else { return }
        busy = true
        defer { busy = false }
        do {
            let output = try await Self.produce(plan: plan, configuration: configuration)
            let folder = parent.appendingPathComponent(folderName)
            try output.files.write(to: folder)
            message = "Exported to \(folder.lastPathComponent). \(output.summary)" + (output.warnings.isEmpty ? "" : "\n\n• " + output.warnings.joined(separator: "\n• "))
        } catch APOExportWriter.ExportError.refused(let reasons) {
            message = "Equalizer APO cannot carry this chain:\n\n• " + reasons.joined(separator: "\n• ")
        } catch CorrectionInterchangeWriter.ExportError.refused(let reasons) {
            message = "\(target.rawValue) cannot carry this chain:\n\n• " + reasons.joined(separator: "\n• ")
        } catch CorrectionInterchangeWriter.ExportError.licenceRefused(let reason) {
            message = "Not exported: \(reason)"
        } catch CorrectionInterchangeWriter.ExportError.designFailed(let reason) {
            message = "Not exported: \(reason)"
        } catch CorrectionInterchangeWriter.ExportError.nothingToWrite {
            message = "Nothing to write: no channel carries a signal."
        } catch MiniDSPWriter.ExportError.refused(let reasons) {
            message = "\(miniDSPProfile.name) cannot take this chain:\n\n• " + reasons.joined(separator: "\n• ")
        } catch MiniDSPWriter.ExportError.nothingToWrite {
            message = "Nothing to write: no channel carries a signal."
        } catch APOExportWriter.ExportError.licenceRefused(let reason) {
            message = "Not exported: \(reason)"
        } catch let error as ExportImpulseError {
            message = "Export failed: \(error.localizedDescription)"
        } catch WAVSetWriter.WriteError.licenceRefused(let reason) {
            message = "Not exported: \(reason)"
        } catch {
            message = "Export failed: \(error)"
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension FilterExportModel: Identifiable {}
