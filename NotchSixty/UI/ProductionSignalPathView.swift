import SwiftUI

/// E31 S2 (design notes 2, 3, 4, 9): the Playback > Signal path page. Behind `e31.signal-path`, expert mode only.

private struct OpenSignalPathKey: EnvironmentKey {
    static var defaultValue: (@MainActor () -> Void)? { nil }
}

extension EnvironmentValues {
    /// E31 S2: set once at the root while `e31.signal-path` is on and the mode is expert; the Dashboard latency item and the
    /// clock doctor card use it to open the Signal path page. nil: no link.
    var openSignalPath: (@MainActor () -> Void)? {
        get { self[OpenSignalPathKey.self] }
        set { self[OpenSignalPathKey.self] = newValue }
    }
}

/// What the page reads: one control-plane snapshot of the engine, and the live values of the last poll. A protocol so the
/// page tests can host it against a fake engine (stereo, 5.1 with a sub, two satellites).
@MainActor
protocol SignalPathSource: AnyObject {
    var isRunning: Bool { get }
    /// E31 S7 part 2 (G13): async so the production source makes its Core Audio reads off the main actor.
    func snapshot() async -> SignalPathSnapshot?
    /// Starts and stops the demand that keeps the shared meter hub polling; called only while the page is visible.
    func beginLive()
    func endLive()
    func live() -> SignalPathLive?
}

/// The production source: `AudioIOEngine.signalPathSnapshotOffMain()` and the shared meter hub (the only reader of the
/// read-and-reset meters), the same demand ledger the Dashboard uses.
@MainActor
final class EngineSignalPathSource: SignalPathSource {
    private let engine: AudioIOEngine
    private var demand: UUID?
    private var subscription: UUID?

    init(engine: AudioIOEngine) { self.engine = engine }

    var isRunning: Bool { engine.lifecycleState == .running }
    func snapshot() async -> SignalPathSnapshot? { await engine.signalPathSnapshotOffMain() }

    func beginLive() {
        guard subscription == nil else { return }
        demand = ProductionMetersView.analysisDemandLedger(for: engine).acquire(UInt32(N60_ANALYSIS_DEMAND_STEREO))
        subscription = ProductionMeterHub.shared(for: engine).subscribe(hertz: 4)
    }

    func endLive() {
        if let subscription { ProductionMeterHub.shared(for: engine).unsubscribe(subscription) }
        if let demand { ProductionMetersView.analysisDemandLedger(for: engine).release(demand) }
        subscription = nil
        demand = nil
    }

    /// The oldest hub context the page shows as live (G14).
    static let liveMaxAge: TimeInterval = 1

    func live() -> SignalPathLive? {
        guard let subscription else { return nil }
        let hub = ProductionMeterHub.shared(for: engine)
        _ = hub.take(subscription)
        // G14: a context older than one second (meters window hidden, playback stopped) is not live state.
        guard let kernel = hub.freshContext(maxAge: Self.liveMaxAge)?.diagnostics.renderKernelDiagnostics else { return nil }
        func peaks(_ reading: StereoMeterReading) -> [Double] {
            [SignalPathLive.db(linear: reading.peakLeft), SignalPathLive.db(linear: reading.peakRight)]
        }
        var live = SignalPathLive()
        live.peakDBFS[N60_STAGE_METER_IN.rawValue] = peaks(kernel.inputMeter)
        live.peakDBFS[N60_STAGE_METER_OUT.rawValue] = peaks(kernel.postEQMeter)
        live.peakDBFS[N60_STAGE_FINAL_METER.rawValue] = peaks(kernel.outputMeter)
        live.reductionDB[N60_STAGE_COMPRESSOR.rawValue] = kernel.compressorGainReductionDB
        live.reductionDB[N60_STAGE_CORE_DYNAMICS.rawValue] = kernel.compressorGainReductionDB
        live.reductionDB[N60_STAGE_EXPANDER.rawValue] = kernel.expanderAttenuationDB
        live.reductionDB[N60_STAGE_DEESS.rawValue] = kernel.deEsserGainReductionDB
        live.reductionDB[N60_STAGE_MULTIBAND.rawValue] = [
            kernel.multibandLowGainReductionDB, kernel.multibandMidGainReductionDB, kernel.multibandHighGainReductionDB,
            kernel.multibandBand4GainReductionDB, kernel.multibandBand5GainReductionDB,
        ].max() ?? 0
        live.reductionDB[N60_STAGE_PROTECTION.rawValue] = kernel.limiterGainReductionDB
        return live
    }
}

/// The page's state. The model and the bit-exact check are built off the main thread when the published spec, the rack, the
/// output format or the satellites change; live values are polled at 4 Hz only while the page is visible.
@MainActor
final class SignalPathPageModel: ObservableObject {
    @Published private(set) var model: SignalPathModel?
    @Published private(set) var totals: SignalPathTotals?
    @Published private(set) var satellites: [SignalPathSatelliteRow] = []
    @Published private(set) var laneLabels: [String] = []
    @Published private(set) var staticVerdict: BitExactVerdict?
    @Published private(set) var live = SignalPathLive()
    @Published private(set) var message: String?
    @Published var lane = 0 { didSet { if lane != oldValue { lastKey = nil; Task { await refresh() } } } }

    private let source: SignalPathSource
    private var lastKey: SnapshotKey?
    private var generation = 0

    init(source: SignalPathSource) { self.source = source }

    private struct SnapshotKey: Equatable {
        var spec: UnifiedGraphSpec
        var rack: SignalPathRack?
        var format: OutputStreamFormat?
        var lane: Int
        var resampling: Bool
        var satellites: [SignalPathSatelliteRow]
        var buffer: Double?
        var device: Double?
        var input: SignalPathInputBuffering?
    }

    /// The verdict with this second's gain reduction folded in (part d).
    var verdict: BitExactVerdict? { staticVerdict?.withLive(reductions: live.namedReductions) }

    /// Rebuilds from a fresh snapshot when anything the model reads changed. Cheap when nothing changed.
    func refresh() async {
        guard source.isRunning, let snapshot = await source.snapshot() else {
            if model != nil || message == nil { reset() }
            message = "Start processing to see the signal path."
            lastKey = nil
            return
        }
        let lanes = Int(snapshot.spec.outputChannels)
        let chosen = min(max(lane, 0), max(lanes - 1, 0))
        let key = SnapshotKey(
            spec: snapshot.spec, rack: snapshot.rack, format: snapshot.outputFormat, lane: chosen,
            resampling: snapshot.satelliteResampling,
            satellites: snapshot.satellites.map { var row = $0; row.lockLine = ""; return row },
            buffer: snapshot.bufferSeconds, device: snapshot.deviceSeconds, input: snapshot.input)
        // The lock line carries a live ppm figure; show it fresh without rebuilding the model.
        if model != nil, satellites.count == snapshot.satellites.count { satellites = snapshot.satellites }
        guard key != lastKey else { return }
        lastKey = key
        generation += 1
        let mine = generation
        do {
            let built = try await SignalPathModel.buildOffMain(
                spec: snapshot.spec, lane: chosen, outputFormat: snapshot.outputFormat, rack: snapshot.rack)
            let verdict = await BitExactEvaluator.evaluateOffMain(
                spec: snapshot.spec, outputFormat: snapshot.outputFormat, satelliteResampling: snapshot.satelliteResampling)
            guard mine == generation else { return }
            model = built
            laneLabels = snapshot.laneLabels
            satellites = snapshot.satellites
            staticVerdict = verdict
            let rackFrames = built.rows.first { $0.kind == N60_STAGE_EXTERNAL.rawValue }?.latencyFrames ?? 0
            totals = SignalPathTotals(
                sampleRate: built.sampleRate, graphFrames: built.graphLatencyFrames, bufferSeconds: snapshot.bufferSeconds,
                deviceSeconds: snapshot.deviceSeconds, rackFrames: rackFrames, input: snapshot.input)
            message = nil
            if chosen != lane { lane = chosen }
        } catch {
            guard mine == generation else { return }
            reset()
            message = "The signal path could not be described (\(error))."
        }
    }

    private func reset() {
        model = nil; totals = nil; satellites = []; staticVerdict = nil; live = SignalPathLive()
    }

    /// The page's loop: 4 Hz live values, a refresh once a second. Runs only while the page is on screen.
    func run() async {
        source.beginLive()
        defer { source.endLive() }
        var tick = 0
        while !Task.isCancelled {
            if tick % 4 == 0 { await refresh() }
            if source.isRunning, let next = source.live(), next != live { live = next }
            tick += 1
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// One poll of both, for tests that do not run the loop.
    func pollOnce() async {
        await refresh()
        if let next = source.live() { live = next }
    }
}

struct ProductionSignalPathView: View {
    @StateObject private var page: SignalPathPageModel

    /// E31 S6: the Snapshots list; nil leaves the page as it was.
    private let snapshots: ConfigurationSnapshotService?

    init(engine: AudioIOEngine, snapshots: ConfigurationSnapshotService? = nil) {
        _page = StateObject(wrappedValue: SignalPathPageModel(source: EngineSignalPathSource(engine: engine)))
        self.snapshots = snapshots
    }
    init(source: SignalPathSource) {
        _page = StateObject(wrappedValue: SignalPathPageModel(source: source))
        snapshots = nil
    }
    /// A page over a model the caller already filled (the page tests read the rows from that same model).
    init(model: SignalPathPageModel) {
        _page = StateObject(wrappedValue: model)
        snapshots = nil
    }

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.xl.pt) {
                header
                if let message = page.message {
                    Text(message).foregroundStyle(.secondary).accessibilityIdentifier("signalpath.message")
                }
                if let totals = page.totals { totalsCard(totals) }
                if let model = page.model {
                    laneControls
                    stageTable(model)
                }
                if !page.satellites.isEmpty { satelliteCard }
                if let snapshots { SignalPathSnapshotsCard(service: snapshots) }
            }
        }
        .task { await page.run() }
    }

    // MARK: Header and totals

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                Text("Every stage the sound passes, in order, with its rate, latency, gain and headroom.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            bitExactBadge
        }
    }

    @ViewBuilder private var bitExactBadge: some View {
        if let verdict = page.verdict {
            if verdict.isBitExact {
                DesignStatusBadge(level: .good, text: "BIT-EXACT")
                    .accessibilityIdentifier("signalpath.bitexact.yes")
            } else {
                DesignStatusBadge(level: .off, text: "NOT BIT-EXACT")
                    .help(verdict.reasons.map(\.text).joined(separator: "\n"))
                    .accessibilityIdentifier("signalpath.bitexact.no")
            }
        }
    }

    private func totalsCard(_ totals: SignalPathTotals) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.xl.pt) { totalItems(totals) }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { totalItems(totals) }
            }
            Text(totals.hint).font(.callout).foregroundStyle(.secondary)
                .accessibilityIdentifier("signalpath.hint")
            if let verdict = page.verdict, !verdict.isBitExact {
                Text("Not bit-exact: " + verdict.reasons.map(\.text).joined(separator: "; ") + ".")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("signalpath.bitexact.reasons")
            }
        }
    }

    @ViewBuilder private func totalItems(_ totals: SignalPathTotals) -> some View {
        labelled("Added by Notch Sixty", totals.addedText, id: "signalpath.added")
        labelled("To the speaker", totals.toSpeakerText, id: "signalpath.speaker")
        if let input = totals.inputText {
            labelled(totals.virtualDriverInput ? "Driver input buffer" : "Capture input buffer", input, id: "signalpath.input")
        }
        if let render = totals.surroundRenderText {
            labelled("Surround render", render, id: "signalpath.surroundRender")
        }
        if totals.rackFrames > 0 {
            labelled("Audio Unit rack", SignalPathTotals.milliseconds(Double(totals.rackFrames) / max(totals.sampleRate, 1)),
                     id: "signalpath.rack")
        }
    }

    private func labelled(_ title: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit()).accessibilityIdentifier(id)
        }
    }

    // MARK: Stage table

    @ViewBuilder private var laneControls: some View {
        if page.laneLabels.count > 1 {
            Picker("Output", selection: $page.lane) {
                ForEach(Array(page.laneLabels.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
            }
            .frame(maxWidth: 320)
            .accessibilityIdentifier("signalpath.lane")
        }
    }

    private func stageTable(_ model: SignalPathModel) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            ViewThatFits(in: .horizontal) {
                wideTable(model)
                compactTable(model)
            }
            Text("Headroom is the lane's ceiling minus the worst-case gain up to that stage. A dash means a stage in the chain cannot be bounded.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func wideTable(_ model: SignalPathModel) -> some View {
        Grid(alignment: .leading, horizontalSpacing: DesignSpacing.l.pt, verticalSpacing: DesignSpacing.xs.pt) {
            GridRow {
                ForEach(["Stage", "Rate", "Bit depth", "Latency", "Gain", "Headroom", "Live"], id: \.self) {
                    Text($0).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(Array(model.rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(row.name)
                        if let detail = row.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                    }
                    Text(SignalPathRowText.rate(row))
                    Text(row.bitDepth)
                    Text(SignalPathRowText.latency(row))
                    Text(SignalPathRowText.gain(row))
                    Text(SignalPathRowText.headroom(row))
                    Text(SignalPathRowText.live(row, live: page.live, lane: model.lane))
                }
                .font(.callout.monospacedDigit())
                .foregroundStyle(row.onLane ? .primary : .tertiary)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("signalpath.row.\(row.stageId.map(String.init) ?? "output")")
            }
        }
    }

    /// Below the width the grid needs, each stage is two lines: the name and latency, then the other columns.
    private func compactTable(_ model: SignalPathModel) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            ForEach(Array(model.rows.enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(row.name)
                        Spacer(minLength: DesignSpacing.m.pt)
                        Text(SignalPathRowText.latency(row)).monospacedDigit()
                    }
                    Text([SignalPathRowText.rate(row), row.bitDepth, "Gain " + SignalPathRowText.gain(row),
                          "Headroom " + SignalPathRowText.headroom(row), SignalPathRowText.live(row, live: page.live, lane: model.lane)]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(row.onLane ? .primary : .tertiary)
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: Satellites

    private var satelliteCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Satellite devices").font(.headline)
            ForEach(page.satellites) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name)
                    Text("Path latency \(row.latencyText) · \(SignalPathTotals.milliseconds(row.offsetFromMasterSeconds)) after the clock master")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(row.lockLine).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("signalpath.lock.\(row.uid)")
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The text of each column, as plain functions so the tests read exactly what the page shows.
enum SignalPathRowText {
    static func rate(_ row: SignalPathRow) -> String {
        let main = String(format: "%.1f kHz", row.rateHz / 1_000)
        guard let band = row.bandRateHz else { return main }
        return main + String(format: " (band %.1f kHz)", band / 1_000)
    }

    static func latency(_ row: SignalPathRow) -> String {
        guard row.onLane else { return "—" }
        return row.latencyFrames == 0 ? "0" : "\(row.latencyFrames) fr · " + SignalPathTotals.milliseconds(row.latencyMs / 1_000)
    }

    static func gain(_ row: SignalPathRow) -> String {
        row.designGainDB.map { String(format: "%+.1f dB", $0) } ?? "—"
    }

    static func headroom(_ row: SignalPathRow) -> String {
        row.cumulativeHeadroomDB.map { String(format: "%.1f dB", $0) } ?? "—"
    }

    /// Live peak at a meter stage (lanes 0 and 1) or the gain reduction of a dynamics stage; empty when not reported.
    static func live(_ row: SignalPathRow, live: SignalPathLive, lane: Int) -> String {
        guard let kind = row.kind else { return "" }
        if let peak = live.peak(forKind: kind, lane: lane) { return String(format: "peak %.1f dBFS", peak) }
        if let reduction = live.reduction(forKind: kind) { return reduction > 0.05 ? String(format: "−%.1f dB", reduction) : "no reduction" }
        return ""
    }
}
