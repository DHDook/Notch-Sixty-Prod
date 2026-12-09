import SwiftUI

// E38 S12 (I5, design note 5): the suggested crossover line, "Suggested: 90 Hz (2.1 dB; now 3.4 dB). Use", shown beside
// the crossover control on the Bass step, the Speakers page and the routing editor. The line reflows under its text when
// the row is narrow (AGENTS.md section 13).

struct CrossoverSuggestionLineView: View {
    let line: CrossoverSuggestionLine
    var useDisabledReason: String?
    let use: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.s.pt) { label; button }
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) { label; button }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("crossover-suggestion")
    }

    private var label: some View {
        Label(line.text, systemImage: line.suggestedHz == nil ? "info.circle" : "wand.and.stars")
            .font(DesignType.label.font)
            .fixedSize(horizontal: false, vertical: true)
            .help(CrossoverSuggestionPlanner.scoreHelp)
    }

    @ViewBuilder
    private var button: some View {
        if line.canUse {
            Button("Use") { use() }
                .disabled(useDisabledReason != nil)
                .help(useDisabledReason ?? "Set the crossover to the suggestion.")
                .accessibilityIdentifier("crossover-suggestion-use")
        }
    }
}

/// The routing editor's boundary lines for one routed multi-way speaker, worked out off the main actor from the ways'
/// stored captures whenever the speaker changes. Hidden with the flag off or when a way has no capture.
struct RoutingCrossoverSuggestionRows: View {
    @ObservedObject var model: SpeakerRoutingEditorModel
    let speaker: RoutedSpeaker
    var enabled = FeatureFlags().isEnabled(.crossoverSuggest)
    @State private var lines: [WayCrossoverSuggestionLine] = []

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            ForEach(lines) { suggestion in
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text(suggestion.title).font(DesignType.caption.font).foregroundStyle(.secondary)
                    CrossoverSuggestionLineView(line: suggestion.line) {
                        model.useSuggestedCrossover(suggestion, speaker: speaker)
                    }
                }
            }
        }
        .task(id: TaskKey(speaker: speaker, bypassed: model.bypassedLinearisations, enabled: enabled)) {
            guard enabled else { lines = []; return }
            let speaker = speaker, bypassed = model.bypassedLinearisations
            let computed = await Task.detached(priority: .userInitiated) {
                CrossoverSuggestionPlanner.wayLines(speaker, bypassed: bypassed) ?? []
            }.value
            if !Task.isCancelled { lines = computed }
        }
    }

    private struct TaskKey: Equatable {
        var speaker: RoutedSpeaker
        var bypassed: [UUID: RoutedWayLinearisation]
        var enabled: Bool
    }
}
