import SwiftUI

// E38 S9 (I4, design note I4 5; Q16, Q17, Q18, G23): the crossover phase picker under the crossover slope on the Speakers
// page and the guided Speakers step. Each choice shows its latency at the current rate; a choice over the budget is
// disabled with the figure it needs; Video mode (and the low-latency profile) play minimum phase and keep the choice.
// The figures come from the shared design cache, designed off the main actor, so the engine finds the taps ready when the
// choice is made. Rows are stacked so they never widen the page (AGENTS.md section 13).

/// What the picker shows for one rate and crossover: the design outcome of each non-minimum mode (nil while designing).
@MainActor
final class CrossoverPhaseFigures: ObservableObject {
    struct Inputs: Hashable, Sendable {
        var crossoverHz: Double
        var slope: CrossoverTopology
        var sampleRate: Double
        /// E38 S10 (G43): the split the graph plays for this setting (`CrossoverPhaseLiveSplit`), so a folded or clamped
        /// crossover shows the figure of the design the graph plays.
        var highPass: CrossoverCore.FilterSpec
        var lowPass: CrossoverCore.FilterSpec

        @MainActor
        init(crossoverHz: Double, slope: CrossoverTopology, sampleRate: Double) {
            self.crossoverHz = crossoverHz
            self.slope = slope
            self.sampleRate = sampleRate
            let split = CrossoverPhaseLiveSplit.split(crossoverHz: crossoverHz, slope: slope, sampleRate: sampleRate)
            highPass = split.highPass
            lowPass = split.lowPass
        }

        func key(_ mode: CrossoverPhaseMode) -> BassPhaseDesignKey {
            BassPhaseDesignKey(mode: mode, compensation: .full, highPass: highPass, lowPass: lowPass, sampleRate: sampleRate)
        }
    }

    @Published private(set) var outcomes: [CrossoverPhaseMode: BassPhaseDesignOutcome] = [:]
    private(set) var inputs: Inputs?
    private let cache: BassPhaseDesignCache

    init(cache: BassPhaseDesignCache = .shared) { self.cache = cache }

    /// Reads the cache for `inputs` and designs what is missing off the main actor (linear first: it takes milliseconds).
    func refresh(_ inputs: Inputs) async {
        self.inputs = inputs
        let keys = [CrossoverPhaseMode.linear, .compensated].map { inputs.key($0) }
        outcomes = Dictionary(uniqueKeysWithValues: keys.compactMap { key in cache.cached(key).map { (key.mode, $0) } })
        let missing = keys.filter { outcomes[$0.mode] == nil }
        guard !missing.isEmpty else { return }
        // Keys another caller (the engine) is already designing are not started twice; every key is read back here.
        cache.prepare(missing)
        while !Task.isCancelled, self.inputs == inputs {
            for key in missing where outcomes[key.mode] == nil {
                if let outcome = cache.cached(key) { outcomes[key.mode] = outcome }
            }
            if missing.allSatisfy({ outcomes[$0.mode] != nil }) { return }
            // A key dropped from a full queue is never designed and never called back: ask again rather than wait forever.
            let lost = missing.filter { outcomes[$0.mode] == nil && cache.cached($0) == nil && !cache.isPending($0) }
            if !lost.isEmpty { cache.prepare(lost) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Whether `mode` may be chosen under `budget` (minimum always; others once designed within it).
    func allows(_ mode: CrossoverPhaseMode, budget: CrossoverLatencyBudget, restoreFrames: Int = 0) -> Bool {
        guard mode != .minimum else { return true }
        guard let inputs, let outcome = outcomes[mode] else { return false }
        return outcome.fits(budget, sampleRate: inputs.sampleRate, restoreFrames: restoreFrames)
    }

    func label(_ mode: CrossoverPhaseMode, budget: CrossoverLatencyBudget, restoreFrames: Int = 0) -> String {
        guard mode != .minimum else { return "\(mode.displayName) (no added delay)" }
        guard let inputs, let outcome = outcomes[mode] else { return "\(mode.displayName) (working out the delay…)" }
        return "\(mode.displayName) (\(Self.figure(outcome, budget: budget, sampleRate: inputs.sampleRate, restoreFrames: restoreFrames)))"
    }

    static func figure(_ outcome: BassPhaseDesignOutcome, budget: CrossoverLatencyBudget, sampleRate: Double, restoreFrames: Int = 0) -> String {
        switch outcome {
        case .designed:
            let ms = Self.milliseconds(outcome.addedSeconds(sampleRate: sampleRate) ?? 0)
            return outcome.fits(budget, sampleRate: sampleRate, restoreFrames: restoreFrames) ? "\(ms) ms" : "needs \(ms) ms"
        case .exceedsLargestBudget: return "needs more than 250 ms"
        case .failed: return "not available at this rate"
        }
    }

    static func milliseconds(_ seconds: Double) -> Int { Int((seconds * 1_000).rounded(.up)) }

    /// The line under the picker: what plays and why.
    static func status(
        choice: CrossoverPhaseChoice, outcome: BassPhaseDesignOutcome?, sampleRate: Double, lowLatency: Bool,
        unsupportedPath: Bool = false, restoreFrames: Int = 0
    ) -> String {
        let name = choice.mode.displayName
        if choice.mode == .minimum { return "Minimum phase adds no delay." }
        if unsupportedPath { return "This output plays minimum phase: \(name.lowercased()) needs subwoofer outputs on the main graph." }
        if choice.videoMode { return "Video mode plays minimum phase. \(name) returns when Video mode is off." }
        if lowLatency { return "The low-latency profile plays minimum phase. \(name) returns when it is off." }
        let budget = choice.budget
        guard let outcome else { return "Preparing the \(name.lowercased()) filters; minimum phase plays until they are ready." }
        switch outcome {
        case .designed where outcome.fits(budget, sampleRate: sampleRate, restoreFrames: restoreFrames):
            let ms = milliseconds(outcome.addedSeconds(sampleRate: sampleRate) ?? 0)
            let khz = (sampleRate / 1_000).formatted(.number.precision(.fractionLength(0...1)))
            return "\(name) adds \(ms) ms at \(khz) kHz, included in the lip-sync delay."
        default:
            return "\(name) \(figure(outcome, budget: budget, sampleRate: sampleRate, restoreFrames: restoreFrames)), more than the budget; "
                + "minimum phase plays."
        }
    }
}

/// The picker rows: phase, Video mode, budget, the status line and the Q18 notice.
struct CrossoverPhasePicker: View {
    @Binding var choice: CrossoverPhaseChoice
    let crossoverHz: Double
    let slope: CrossoverTopology
    let sampleRate: Double
    let lowLatency: Bool
    let notice: String?
    var unsupportedPath = false
    /// E38 S19 (Q31): frames the Transients & Contrast separation engine takes from the Music-only budget.
    var restoreFrames = 0
    @StateObject private var figures = CrossoverPhaseFigures()
    /// E38 S10 part 2 (G55): bumped when the engine records a new live split, so the figure is read again.
    @State private var liveSplitRevision = 0

    private var inputs: CrossoverPhaseFigures.Inputs {
        _ = liveSplitRevision
        return .init(crossoverHz: crossoverHz, slope: slope, sampleRate: sampleRate)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Picker("Crossover phase", selection: $choice.mode) {
                ForEach(CrossoverPhaseMode.allCases) { mode in
                    Text(figures.label(mode, budget: choice.budget, restoreFrames: restoreFrames)).tag(mode)
                        .selectionDisabled(!figures.allows(mode, budget: choice.budget, restoreFrames: restoreFrames))
                }
            }
            .accessibilityIdentifier("speakers-crossover-phase")
            Toggle("Video mode (plays every crossover minimum phase, for lip sync)", isOn: $choice.videoMode)
                .accessibilityIdentifier("speakers-video-mode")
            if !choice.videoMode {
                Picker("Latency budget", selection: $choice.budget) {
                    ForEach(CrossoverLatencyBudget.allCases) { Text($0.displayName).tag($0) }
                }
                .accessibilityIdentifier("speakers-latency-budget")
            }
            Text(CrossoverPhaseFigures.status(
                choice: choice, outcome: figures.outcomes[choice.mode], sampleRate: sampleRate, lowLatency: lowLatency,
                unsupportedPath: unsupportedPath, restoreFrames: restoreFrames))
                .font(DesignType.caption.font).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("speakers-crossover-phase-status")
            if let notice {
                Label(notice, systemImage: "info.circle")
                    .font(DesignType.caption.font)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("speakers-crossover-phase-notice")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: CrossoverPhaseLiveSplit.changed)) { _ in liveSplitRevision &+= 1 }
        .task(id: inputs) { await figures.refresh(inputs) }
    }
}

/// What the Speakers step needs to show the phase picker; nil hides it (flag off).
struct CrossoverPhaseContext: Equatable {
    var sampleRate: Double
    var lowLatency: Bool
    var notice: String?
    /// The running output cannot play a phase mode yet (routed ways, the two-channel stereo transport).
    var unsupportedPath = false
    /// E38 S19 (Q31): frames the Transients & Contrast separation engine takes from the Music-only budget (0 unless it plays).
    var restoreFrames = 0

    @MainActor
    static func current(engine: AudioIOEngine, notice: String?) -> CrossoverPhaseContext {
        let rate = engine.selectedOutputDevice?.nominalSampleRate ?? 48_000
        return CrossoverPhaseContext(
            sampleRate: rate,
            lowLatency: engine.lowLatencyOutputProfileActive, notice: notice,
            unsupportedPath: engine.crossoverPhaseUnsupportedPath,
            restoreFrames: engine.restoreBudgetFrames(
                dynamics: engine.dynamicsConfiguration, bass: engine.bassManagementConfiguration, sampleRate: rate,
                laneCount: engine.restoreLaneCount))
    }
}
