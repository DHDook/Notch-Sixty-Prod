import SwiftUI
import UniformTypeIdentifiers

private struct BenchCampaignExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// E22 S0a (`e22.bench-kit`): the bench check catalogue inside the Hardware Acceptance workspace. Filter by hardware
/// class and slice, pick a check, record a result and export the campaign JSON. Recording never changes DSP, routing
/// or arming; a pass is refused when the measured value breaks the check's limit.
struct ProductionBenchKitCard: View {
    @ObservedObject var acceptance: HardwareAcceptanceController
    var campaign: HardwareAcceptanceCampaign

    @State private var classFilter: BenchHardwareClass?
    @State private var sliceFilter: String?
    @State private var selectedID: String?
    @State private var outcome: BenchCheckOutcome = .passed
    @State private var rate: Double?
    @State private var measured = ""
    @State private var limitValue = ""
    @State private var duration = ""
    @State private var deviceUID = ""
    @State private var note = ""
    @State private var waiver = ""
    @State private var message: String?
    @State private var exportDocument: BenchCampaignExportDocument?
    @State private var showingExporter = false

    private var catalogue: BenchCheckCatalogue? { acceptance.catalogue }

    private var visibleChecks: [BenchCheck] {
        (catalogue?.checks ?? []).filter {
            (classFilter == nil || $0.hardwareClass == classFilter) && (sliceFilter == nil || $0.slice == sliceFilter)
        }
    }

    private var slices: [String] {
        var seen = Set<String>(), ordered: [String] = []
        for check in catalogue?.checks ?? [] where seen.insert(check.slice).inserted { ordered.append(check.slice) }
        return ordered
    }

    private var selected: BenchCheck? { catalogue?.check(selectedID ?? "") }

    var body: some View {
        GroupBox("Bench check catalogue") {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                if let catalogue {
                    Text("\(catalogue.checks.count) checks from the E22 plan, recorded beside H01-H08 in the same campaign. A pass is refused when the measured value breaks the limit.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                    filters.benchRow("bench.filters")
                    checkList.benchRow("bench.checkList")
                    if let check = selected { recordForm(check).benchRow("bench.recordForm") }
                    HStack {
                        Button("Export Campaign JSON") { exportCampaign() }
                            .buttonStyle(.glass)
                        Text("\(doneCount) of \(catalogue.checks.count) checks passed or waived")
                            .font(DesignType.caption.font)
                            .foregroundStyle(.secondary)
                    }
                    .benchRow("bench.export")
                } else {
                    Text(acceptance.catalogueError ?? "The bench check catalogue is unavailable.")
                        .foregroundStyle(.red)
                }
                if let message {
                    Text(message).font(DesignType.caption.font).foregroundStyle(.secondary)
                }
            }
            .padding(DesignSpacing.s.pt)
        }
        .benchCardSpace()
        .fileExporter(
            isPresented: $showingExporter, document: exportDocument, contentType: .json,
            defaultFilename: "notch-sixty-bench-\(campaign.identity.id.uuidString.prefix(8).lowercased())"
        ) { result in
            if case .failure(let error) = result { message = error.localizedDescription }
        }
        .onAppear { if deviceUID.isEmpty { deviceUID = defaultDeviceUID() } }
    }

    private var doneCount: Int {
        (catalogue?.checks ?? []).filter { acceptance.checkStatus($0).isDone }.count
    }

    private var filters: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), alignment: .leading)], alignment: .leading,
                  spacing: DesignSpacing.s.pt) {
            Picker("Hardware class", selection: $classFilter) {
                Text("All classes").tag(BenchHardwareClass?.none)
                ForEach(BenchHardwareClass.allCases, id: \.self) { Text($0.rawValue).tag(BenchHardwareClass?.some($0)) }
            }
            Picker("Slice", selection: $sliceFilter) {
                Text("All slices").tag(String?.none)
                ForEach(slices, id: \.self) { Text($0).tag(String?.some($0)) }
            }
        }
    }

    private var checkList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                ForEach(visibleChecks) { check in
                    Button { select(check) } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(check.id).font(DesignType.caption.font.monospaced())
                            Text("\(check.source): \(check.title)")
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(check.hardwareClass.rawValue) \(statusName(acceptance.checkStatus(check)))")
                                .font(DesignType.caption.font)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .background(selectedID == check.id ? Color.accentColor.opacity(0.15) : Color.clear)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxHeight: 260)
    }

    private func recordForm(_ check: BenchCheck) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text(check.title).font(DesignType.sectionTitle.font)
            Text("Limit: \(check.limit.text)").font(DesignType.caption.font).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), alignment: .leading)], alignment: .leading,
                      spacing: DesignSpacing.s.pt) {
                Picker("Result", selection: $outcome) {
                    ForEach(BenchCheckOutcome.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                if check.isRateBound {
                    Picker("Sample rate", selection: $rate) {
                        Text("All rates (waiver)").tag(Double?.none)
                        ForEach(check.rates, id: \.self) { Text("\($0 / 1_000, specifier: "%g") kHz").tag(Double?.some($0)) }
                    }
                }
                if check.limit.kind != .ownerNote {
                    TextField("Measured (\(check.limit.unit ?? "value"))", text: $measured)
                }
                if check.limit.kind == .ownerNumber { TextField("Source limit", text: $limitValue) }
                if check.limit.kind == .maxEvents { TextField("Run length (s)", text: $duration) }
                TextField("Device UID", text: $deviceUID)
                TextField("Note", text: $note)
                if outcome == .waived { TextField("Waiver text", text: $waiver) }
            }
            .textFieldStyle(.roundedBorder)
            Button("Record Result") { record(check) }
                .buttonStyle(.glassProminent)
        }
    }

    private func select(_ check: BenchCheck) {
        selectedID = check.id
        rate = check.rates.last
        message = nil
    }

    private func defaultDeviceUID() -> String {
        campaign.checkResults.last?.deviceUID
            ?? campaign.observations.last?.environment.outputDeviceUID ?? ""
    }

    private func record(_ check: BenchCheck) {
        let build = "\(campaign.identity.appVersion) (\(campaign.identity.appBuild)) \(campaign.identity.commitSHA.prefix(7))"
        let result = BenchCheckResult(
            checkID: check.id, outcome: outcome,
            measuredValue: Double(measured), limitValue: Double(limitValue), durationSeconds: Double(duration),
            sampleRate: check.isRateBound ? rate : nil, deviceUID: deviceUID, build: build, note: note,
            waiverText: outcome == .waived ? waiver : nil)
        do {
            try acceptance.recordCheckResult(result)
            message = "Recorded \(check.id): \(outcome.rawValue)."
            measured = ""; limitValue = ""; duration = ""; note = ""; waiver = ""
        } catch {
            message = error.localizedDescription
        }
    }

    private func exportCampaign() {
        do {
            exportDocument = BenchCampaignExportDocument(data: try HardwareAcceptanceCampaignStore.encoded(campaign))
            showingExporter = true
        } catch {
            message = error.localizedDescription
        }
    }

    private func statusName(_ status: BenchCheckStatus) -> String {
        switch status {
        case .missing: return "not run"
        case .partial(let missing): return "\(missing.count) rates left"
        case .blocked: return "blocked"
        case .failed: return "failed"
        case .passed: return "passed"
        case .waived: return "waived"
        }
    }
}
