import SwiftUI

extension View {
    /// `.textSelection(.enabled)` for a text whose content changes in place (E30 G37). SwiftUI keeps one AppKit view for a
    /// selectable text and caches what it tells VoiceOver; on macOS 27.0 that stayed at the first text after a change. A new
    /// identity per text makes a new view, so nothing old can be read out.
    ///
    /// The new view starts with nothing selected. Do not use this on a readout that updates by itself several times a second
    /// (meters, telemetry): the user's selection would go before it could be copied. Fixed texts need only `.textSelection`.
    func selectableText(_ text: String) -> some View {
        textSelection(.enabled).id(text)
    }
}
