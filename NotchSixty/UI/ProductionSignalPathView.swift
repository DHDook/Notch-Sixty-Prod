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
    /// E23 (G134): called on every tick, running or not, so a hidden window releases the demand.
    func followVisibility()
    /// E39 S8: the output group's devices; empty without a group.
    func deviceHealth() -> [OutputGroupDeviceHealth]
}

extension SignalPathSource {
    func deviceHealth() -> [OutputGroupDeviceHealth] { [] }
    func followVisibility() {}
}

/// The production source: `AudioIOEngine.signalPathSnapshotOffMain()` and the shared meter hub (the only reader of the
/// read-and-reset meters), the same demand ledger the Dashboard uses.
@MainActor
final class EngineSignalPathSource: SignalPathSource {
    private let engine: AudioIOEngine
    /// E23 (G134): held only while the window can be seen.
    private var demand: VisibleAnalysisDemand?
    private var subscription: UUID?
    private let taps: SignalPathTapPeaks
    /// The peaks shown last, kept for a tick in which the hub or the taps had no new reading.
    private var peaks: [UInt32: [Double]] = [:]
    /// The first reading after the page opens can hold peaks from long before (the meters keep a maximum until they are
    /// read), so it is thrown away.
    private var primed = false

    init(engine: AudioIOEngine) {
        self.engine = engine
        taps = SignalPathTapPeaks(
            source: engine, sampleRate: { [weak engine] in engine?.overloadLiveGraphHost?.appliedSpec.sampleRate ?? 0 },
            isPaused: { ProductionMeterHub.stepDownThrottled })
    }

    var isRunning: Bool { engine.lifecycleState == .running }
    func deviceHealth() -> [OutputGroupDeviceHealth] { engine.outputGroupDeviceHealth }
    func snapshot() async -> SignalPathSnapshot? { await engine.signalPathSnapshotOffMain() }

    func beginLive() {
        guard subscription == nil else { return }
        demand = VisibleAnalysisDemand(
            ledger: ProductionMetersView.analysisDemandLedger(for: engine), mask: UInt32(N60_ANALYSIS_DEMAND_STEREO))
        followVisibility()
        ProductionMeterHub.signalPathReaders += 1
        primed = false
        peaks = [:]
        subscription = ProductionMeterHub.shared(for: engine).subscribe(hertz: 4)
        taps.begin()
    }

    func endLive() {
        if let subscription {
            ProductionMeterHub.shared(for: engine).unsubscribe(subscription)
            ProductionMeterHub.signalPathReaders -= 1
            taps.end()
        }
        demand?.release()
        subscription = nil
        demand = nil
    }

    func followVisibility() {
        demand?.follow(visible: ProductionMeterHub.shared(for: engine).isWindowVisible)
    }

    /// The oldest hub context the page shows as live (G14).
    static let liveMaxAge: TimeInterval = 1

    func live() -> SignalPathLive? {
        guard let subscription else { return nil }
        let hub = ProductionMeterHub.shared(for: engine)
        let taken = hub.take(subscription)
        // G14: a context older than one second (meters window hidden, playback stopped) is not live state.
        guard let context = hub.freshContext(maxAge: Self.liveMaxAge) else {
            peaks = [:]
            return nil
        }
        var live = SignalPathLive()
        live.peakDBFS = latestPeaks(taken)
        // A multichannel or Virtual Speakers session has no stereo record: its graph's own values are used (E38 S47).
        if let kernel = context.diagnostics.dynamicsReadout {
            live.reductionDB[N60_STAGE_COMPRESSOR.rawValue] = kernel.compressorGainReductionDB
            live.reductionDB[N60_STAGE_CORE_DYNAMICS.rawValue] = kernel.compressorGainReductionDB
            live.reductionDB[N60_STAGE_EXPANDER.rawValue] = kernel.expanderAttenuationDB
            live.reductionDB[N60_STAGE_DEESS.rawValue] = kernel.deEsserGainReductionDB
            live.reductionDB[N60_STAGE_MULTIBAND.rawValue] = [
                kernel.multibandLowGainReductionDB, kernel.multibandMidGainReductionDB, kernel.multibandHighGainReductionDB,
                kernel.multibandBand4GainReductionDB, kernel.multibandBand5GainReductionDB,
            ].max() ?? 0
            // The Dynamic Gain Rider sits in the same stage and goes on turning down for a while after it is switched off.
            live.reductionDB[N60_STAGE_PROTECTION.rawValue] = kernel.limiterGainReductionDB + kernel.gainRiderAttenuationDB
        }
        // Behind Virtual Speakers the layout has a safety limiter as well; the one that reduces most counts.
        if context.diagnostics.renderKernelDiagnostics == nil, let dynamics = context.diagnostics.unifiedGraph?.dynamics {
            live.reductionDB[N60_STAGE_PROTECTION.rawValue, default: 0] = max(
                live.reductionDB[N60_STAGE_PROTECTION.rawValue] ?? 0, dynamics.limiterGainReductionDB)
        }
        return live
    }

    /// Folds the hub's per-lane stage peaks and the two taps into what was shown last.
    private func latestPeaks(_ taken: [String: MeterChannelReading]) -> [UInt32: [Double]] {
        var stages: [UInt32: [Double]] = [:]
        for kind in [N60_STAGE_METER_IN.rawValue, N60_STAGE_METER_OUT.rawValue, N60_STAGE_FINAL_METER.rawValue] {
            var lanes: [Double] = []
            while let reading = taken[AudioIOEngine.signalPathChannelID(kind: kind, lane: lanes.count)] {
                lanes.append(SignalPathLive.db(linear: reading.peakLinear))
            }
            if !lanes.isEmpty { stages[kind] = lanes }
        }
        if primed { peaks.merge(stages) { _, new in new } }
        primed = primed || !stages.isEmpty
        peaks.merge(taps.take().mapValues { $0.map(SignalPathLive.db(linear:)) }) { _, new in new }
        if ProductionMeterHub.stepDownThrottled {
            // The overload step-down has paused these three (`OverloadStepDownPolicy.kinds`): they hold nothing live.
            for kind in OverloadStepDownPolicy.kinds(for: .analysis) { peaks[kind] = nil }
        }
        return peaks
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
    /// E31 S7 part 3 (G11): the measured peak margin at the five meter points since the chain last changed.
    @Published private(set) var margins: [SignalPathPeakMargin] = []
    @Published private(set) var message: String?
    @Published private(set) var deviceHealth: [OutputGroupDeviceHealth] = []
    @Published var lane = 0 { didSet { if lane != oldValue { lastKey = nil; Task { await refresh() } } } }

    private let source: SignalPathSource
    private var lastKey: SnapshotKey?
    private var generation = 0
    private var hold = SignalPathPeakHold()
    private var heldFor: SignalPathChain?
    private var skippedReadings = 0
    private var measuredBefore = false

    init(source: SignalPathSource) { self.source = source }

    private struct SnapshotKey: Equatable {
        var spec: SignalPathChain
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
        let chain = SignalPathChain(spec: snapshot.spec)
        let key = SnapshotKey(
            spec: chain, rack: snapshot.rack, format: snapshot.outputFormat, lane: chosen,
            resampling: snapshot.satelliteResampling,
            satellites: snapshot.satellites.map { var row = $0; row.lockLine = ""; return row },
            buffer: snapshot.bufferSeconds, device: snapshot.deviceSeconds, input: snapshot.input)
        // The lock line carries a live ppm figure; show it fresh without rebuilding the model.
        if model != nil, satellites.count == snapshot.satellites.count { satellites = snapshot.satellites }
        guard key != lastKey else { return }
        if heldFor != chain {
            // Peaks measured through another chain say nothing about this one. The next three readings can still hold some: a
            // tap read reaches back one and a half intervals.
            // This also holds for a chain that starts after a stop.
            skippedReadings = measuredBefore ? 3 : 0
            measuredBefore = true
            heldFor = chain
            hold.reset()
            updateMargins()
        }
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
        hold.reset(); heldFor = nil; margins = []
    }

    private func readDeviceHealth() {
        let next = source.deviceHealth()
        if next != deviceHealth { deviceHealth = next }
    }

    private func readLive() {
        guard let next = source.live() else { return }
        if next != live { live = next }
        guard skippedReadings == 0 else {
            skippedReadings -= 1
            return
        }
        hold.merge(next)
        updateMargins()
    }

    private func updateMargins() {
        guard let heldFor else { return }
        let next = hold.margins(present: Set(heldFor.spec.stages.map(\.kind)))
        if next != margins { margins = next }
    }

    /// The page's loop: 4 Hz live values, a refresh once a second. Runs only while the page is on screen.
    func run() async {
        source.beginLive()
        defer { source.endLive() }
        var tick = 0
        while !Task.isCancelled {
            if tick % 4 == 0 {
                await refresh()
                readDeviceHealth()
            }
            source.followVisibility()
            if source.isRunning { readLive() }
            tick += 1
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// One poll of both, for tests that do not run the loop.
    func pollOnce() async {
        await refresh()
        readDeviceHealth()
        readLive()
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
    init(model: SignalPathPageModel, snapshots: ConfigurationSnapshotService? = nil) {
        _page = StateObject(wrappedValue: model)
        self.snapshots = snapshots
    }

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.xl.pt) {
                header
                if let message = page.message {
                    Text(message).foregroundStyle(.secondary).accessibilityIdentifier("signalpath.message")
                }
                if !page.deviceHealth.isEmpty { OutputGroupHealthList(devices: page.deviceHealth) }
                if let totals = page.totals { totalsCard(totals) }
                if let model = page.model {
                    marginCard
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
                Text("Every stage the sound passes, in order, with its rate, latency, gain and ceiling margin.")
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

    /// `updatesOften`: the value moves by itself with the music, so it keeps one view and the user's selection stays.
    private func labelled(_ title: String, _ value: String, id: String, updatesOften: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit()).selectableText(updatesOften ? title : value).accessibilityIdentifier(id)
        }
    }

    // MARK: Measured peak margin

    @ViewBuilder private var marginCard: some View {
        if !page.margins.isEmpty {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                Text("Measured peak margin").font(.headline)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.xl.pt) { marginItems }
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { marginItems }
                }
                Text("How far the loudest peak stayed below full scale at each point since the signal path last changed. A minus sign means it went over."
                     + (page.margins.contains { $0.value == .notMeasured } ? " Not measured: this output's path has no meter there." : ""))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var marginItems: some View {
        ForEach(page.margins, id: \.point) { margin in
            labelled(margin.point.title, margin.text(laneLabels: page.laneLabels), id: "signalpath.margin.\(margin.point.rawValue)",
                     updatesOften: true)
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
            Text("Ceiling margin is the lane's ceiling minus the worst-case gain up to that stage. A dash means a stage in the chain cannot be bounded.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func wideTable(_ model: SignalPathModel) -> some View {
        Grid(alignment: .leading, horizontalSpacing: DesignSpacing.l.pt, verticalSpacing: DesignSpacing.xs.pt) {
            GridRow {
                ForEach(["Stage", "Rate", "Bit depth", "Latency", "Gain", "Ceiling margin", "Live"], id: \.self) {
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
                          "Ceiling margin " + SignalPathRowText.headroom(row), SignalPathRowText.live(row, live: page.live, lane: model.lane)]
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

    /// Live peak of the chosen lane at a meter point or the gain reduction of a dynamics stage; empty when not reported.
    static func live(_ row: SignalPathRow, live: SignalPathLive, lane: Int) -> String {
        guard let kind = row.kind else { return "" }
        if let peak = live.peak(forKind: kind, lane: lane) { return String(format: "peak %.1f dBFS", peak) }
        if let reduction = live.reduction(forKind: kind) { return reduction > 0.05 ? String(format: "−%.1f dB", reduction) : "no reduction" }
        return ""
    }
}
