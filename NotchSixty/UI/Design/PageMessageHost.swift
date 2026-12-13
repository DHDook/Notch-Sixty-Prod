import Observation
import SwiftUI

/// E38: messages raised from window-toolbar items. A toolbar item cannot grow an inline banner (it stretches the
/// toolbar capsule and clips Dismiss), so the toolbar posts here and the page area shows the banner at the top.
@MainActor
@Observable
final class PageMessageHost {
    struct Message: Equatable {
        let title: String
        let level: StatusLevel
        let text: String
    }

    private(set) var current: Message?

    /// A new message replaces the old one.
    func post(title: String, level: StatusLevel = .problem, message: String) {
        current = Message(title: title, level: level, text: message)
    }

    func dismiss() { current = nil }
}

/// The inline banner for the host's current message, shown at the top of the page area.
struct PageMessageBanner: View {
    let host: PageMessageHost

    var body: some View {
        if let message = host.current {
            DesignInlineMessage(level: message.level, title: message.title, message: message.text) {
                host.dismiss()
            }
            .padding(DesignSpacing.s.pt)
            .accessibilityIdentifier("page.message.banner")
        }
    }
}

extension View {
    /// For views hosted in a toolbar item. Design language on: the message moves to `host` (the page banner) and the
    /// binding is cleared. Off: the old alert, which works inside a toolbar.
    func toolbarMessage(
        _ title: String,
        level: StatusLevel = .problem,
        message: Binding<String?>,
        host: PageMessageHost
    ) -> some View {
        modifier(ToolbarMessageModifier(title: title, level: level, message: message, host: host))
    }
}

private struct ToolbarMessageModifier: ViewModifier {
    let title: String
    let level: StatusLevel
    @Binding var message: String?
    let host: PageMessageHost

    func body(content: Content) -> some View {
        if FeatureFlags.isEnabledProcessWide(.designLanguage) {
            content.onChange(of: message, initial: true) { _, text in
                guard let text else { return }
                host.post(title: title, level: level, message: text)
                message = nil
            }
        } else {
            content.designMessage(title, level: level, message: $message)
        }
    }
}
