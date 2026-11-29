import SwiftUI

/// E16 S4 (behind `e16.local-api`): Settings > Shortcuts > Local API. The switch (off by default), the address while it is
/// running, and named tokens that can be made and revoked. A new token is shown once. Rows reflow instead of scrolling
/// sideways (AGENTS.md section 13).
enum LocalAPISettingsContent {
    static let cardTitle = "Local API"

    static func statusText(_ status: LocalAPIController.Status) -> String {
        switch status {
        case .off: return "Off. Nothing is listening."
        case .starting: return "Starting…"
        case .running(let port): return "Listening on 127.0.0.1 and ::1, port \(port). This Mac only."
        case .failed(let reason): return reason
        }
    }
}

struct LocalAPISettingsView: View {
    @ObservedObject var controller: LocalAPIController
    @State private var tokenName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Label(LocalAPISettingsContent.cardTitle, systemImage: "network").font(DesignType.sectionTitle.font)
            Text("Lets scripts and other apps on this Mac read the status and use the same controls as Shortcuts. It needs a token, never reaches the network, and cannot turn on Quiet Zone or Room Treatment.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(
                "Turn on the local API",
                isOn: Binding(get: { controller.isEnabled }, set: { controller.setEnabled($0) }))
            Text(LocalAPISettingsContent.statusText(controller.status))
                .font(DesignType.caption.font)
                .foregroundStyle(isFailure ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Text("Tokens").font(.headline)
            if let made = controller.newToken {
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                    Text("Token for \(made.name). Copy it now; it is not shown again.")
                    Text(made.text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: DesignSpacing.m.pt) {
                        Button("Copy") { controller.copyNewToken() }.buttonStyle(.glass)
                        Button("Done") { controller.dismissNewToken() }.buttonStyle(.glass)
                    }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { newTokenControls }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { newTokenControls }
            }
            if let message = controller.message {
                Text(message).font(DesignType.caption.font).foregroundStyle(.orange)
            }
            if controller.tokens.isEmpty {
                Text("No tokens yet.").font(DesignType.caption.font).foregroundStyle(.secondary)
            }
            ForEach(controller.tokens) { token in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignSpacing.m.pt) {
                        tokenLabel(token)
                        Spacer(minLength: DesignSpacing.m.pt)
                        revokeButton(token)
                    }
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                        tokenLabel(token)
                        revokeButton(token)
                    }
                }
            }
            Text("The spec is in docs/LOCAL_API.md. Web pages are refused.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: DesignRadius.large.pt))
    }

    private var isFailure: Bool {
        if case .failed = controller.status { return true }
        return false
    }

    @ViewBuilder
    private var newTokenControls: some View {
        TextField("Token name", text: $tokenName).frame(minWidth: 120, maxWidth: 260)
        Button("Make Token") {
            controller.createToken(name: tokenName)
            if controller.newToken != nil { tokenName = "" }
        }
        .buttonStyle(.glass)
    }

    private func tokenLabel(_ token: LocalAPITokenRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(token.name)
            Text("Made \(token.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
        }
    }

    private func revokeButton(_ token: LocalAPITokenRecord) -> some View {
        Button("Revoke", role: .destructive) { controller.revoke(token.id) }.buttonStyle(.glass)
    }
}
