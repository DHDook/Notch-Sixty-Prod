import AppIntents
import SwiftUI
import WidgetKit

struct StatusEntry: TimelineEntry {
    let date: Date
    let display: WidgetDisplay
}

struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry { StatusEntry(date: Date(), display: .message(WidgetDisplay.openApp)) }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(StatusEntry(date: Date(), display: WidgetDisplay(WidgetStateStore().read())))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        let entry = StatusEntry(date: Date(), display: WidgetDisplay(WidgetStateStore().read()))
        // The app reloads this timeline whenever it writes the file; the policy is only a safety net.
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(15 * 60))))
    }
}

struct NotchSixtyStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetShared.statusWidgetKind, provider: StatusProvider()) { entry in
            StatusWidgetView(display: entry.display)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Notch Sixty")
        .description("Playback System, volume and quick switches.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct StatusWidgetView: View {
    let display: WidgetDisplay
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch display {
        case .message(let text):
            Text(text).font(.headline).multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .state(let state):
            VStack(alignment: .leading, spacing: 6) {
                Text(state.system?.name ?? "Notch Sixty").font(.headline).lineLimit(1)
                Text(state.processing ? "\(Int((state.volumeLevel * 100).rounded())) percent" : "Processing off")
                    .font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                HStack {
                    Toggle(isOn: state.processing, intent: WidgetSetProcessingIntent(value: !state.processing)) {
                        Image(systemName: "power")
                    }
                    Toggle(isOn: state.muted, intent: WidgetSetMuteIntent(value: !state.muted)) {
                        Image(systemName: state.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    if family == .systemMedium {
                        Toggle(isOn: state.roomCorrection, intent: WidgetSetRoomCorrectionIntent(value: !state.roomCorrection)) {
                            Image(systemName: "waveform")
                        }
                    }
                }
                .labelStyle(.iconOnly)
            }
        }
    }
}
