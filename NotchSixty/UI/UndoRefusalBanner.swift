import SwiftUI

/// E31 S7 part 3 (G15): why the last undo or redo was refused, above the page's scrolling content so it is seen on every tab
/// and at every scroll position. The next change on the page, or the close button, takes it away.
private struct UndoRefusalBanner<Value: Equatable>: ViewModifier {
    let value: Value
    @State private var reason: String?

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let reason {
                    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.m.pt) {
                        Label(reason, systemImage: "exclamationmark.triangle.fill")
                            .font(DesignType.label.font)
                            .foregroundStyle(StatusLevel.problem.color)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss", systemImage: "xmark") { self.reason = nil }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                    }
                    .padding(DesignSpacing.m.pt)
                    .designSurface(.medium)
                    .padding(.horizontal, DesignSpacing.xl.pt)
                    .padding(.top, DesignSpacing.s.pt)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .editHistoryRefused)) { note in
                reason = note.userInfo?["reason"] as? String
            }
            .onChange(of: value) { _, _ in reason = nil }
    }
}

extension View {
    /// Shows a refused undo or redo on this page until `value` (what the page's undo covers) next changes.
    func undoRefusalBanner(clearsOnChangeOf value: some Equatable) -> some View {
        modifier(UndoRefusalBanner(value: value))
    }
}
