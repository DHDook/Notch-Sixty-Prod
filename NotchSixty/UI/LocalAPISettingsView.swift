import CoreImage.CIFilterBuiltins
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

    static func lanStatusText(_ status: LocalAPIController.LANStatus) -> String {
        switch status {
        case .off: return "Off. Only this Mac can reach the API."
        case .waitingForLocalAPI: return "Waiting for the local API to start."
        case .starting: return "Starting…"
        case .running(let port): return "Listening with TLS on port \(port) and advertised as _notchsixty._tcp. Every client needs a token."
        case .failed(let reason): return reason
        }
    }

    /// A QR code for `text`, scaled with no smoothing so it stays sharp.
    static func qrImage(_ text: String, scale: CGFloat = 6) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
              let cg = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}

struct LocalAPISettingsView: View {
    @ObservedObject var controller: LocalAPIController
    @State private var tokenName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Label(LocalAPISettingsContent.cardTitle, systemImage: "network").font(DesignType.sectionTitle.font)
            Text("Lets scripts and other apps on this Mac read the status and use the same controls as Shortcuts. It needs a token, stays on this Mac unless you allow devices on this network below, and cannot turn on Quiet Zone or Room Treatment.")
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
            lanSection
            Divider()
            Text("Tokens").font(.headline)
            if let made = controller.newToken {
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                    Text("Token for \(made.name). Copy it now; it is not shown again.")
                    Text(made.text).font(.system(.body, design: .monospaced)).selectableText(made.text)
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

    @ViewBuilder
    private var lanSection: some View {
        Text("Devices on this network").font(.headline)
        Text("Lets another device on your network use the API over TLS with a token. It cannot turn on Quiet Zone or Room Treatment or choose the output. macOS asks to allow local network access the first time.")
            .font(DesignType.caption.font)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Toggle(
            "Allow devices on this network",
            isOn: Binding(get: { controller.isLANEnabled }, set: { controller.setLANEnabled($0) }))
            .disabled(!controller.isEnabled)
        Text(LocalAPISettingsContent.lanStatusText(controller.lanStatus))
            .font(DesignType.caption.font)
            .foregroundStyle(isLANFailure ? Color.orange : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let fingerprint = controller.fingerprint, controller.lanPort != nil {
            Text("Certificate fingerprint (SHA-256)").font(DesignType.caption.font).foregroundStyle(.secondary)
            Text(fingerprint).font(.system(.caption, design: .monospaced)).selectableText(fingerprint)
                .fixedSize(horizontal: false, vertical: true)
            if let offer = controller.pairingOffer {
                pairingCode(offer)
            } else {
                HStack(spacing: DesignSpacing.m.pt) {
                    Button("Show Pairing Code") { controller.showPairingCode() }.buttonStyle(.glass)
                }
            }
        }
    }

    private func pairingCode(_ offer: LocalAPIPairing.Offer) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = Int(offer.expiresAt.timeIntervalSince(context.date).rounded(.up))
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: DesignSpacing.l.pt) { codeDetails(offer, secondsLeft: left); qr }
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) { codeDetails(offer, secondsLeft: left); qr }
            }
        }
    }

    private func codeDetails(_ offer: LocalAPIPairing.Offer, secondsLeft: Int) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            if secondsLeft > 0 {
                Text(offer.code).font(.system(size: 34, weight: .semibold, design: .monospaced)).selectableText(offer.code)
                Text("Good for \(secondsLeft) s, five tries. The device sends it to /v1/pair and gets one token.")
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("This code has expired.").foregroundStyle(.orange)
            }
            HStack(spacing: DesignSpacing.m.pt) {
                Button("New Code") { controller.showPairingCode() }.buttonStyle(.glass)
                Button("Cancel") { controller.cancelPairing() }.buttonStyle(.glass)
            }
        }
    }

    @ViewBuilder
    private var qr: some View {
        if let text = controller.pairingLinkText, let image = LocalAPISettingsContent.qrImage(text) {
            Image(nsImage: image).interpolation(.none).resizable().frame(width: 150, height: 150)
                .accessibilityLabel("Pairing QR code")
        }
    }

    private var isLANFailure: Bool {
        if case .failed = controller.lanStatus { return true }
        return false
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
