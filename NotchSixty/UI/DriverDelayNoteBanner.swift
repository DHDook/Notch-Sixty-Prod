import SwiftUI

/// E36 G74: the pause-and-play note, above whichever page is shown. Not modal; see `DriverDelayWatch` for when it goes.
struct DriverDelayNoteBanner: View {
    @ObservedObject var model: AudioInputPathModel

    var body: some View {
        if let change = model.delayChangeSeconds {
            let text = DriverDelayNoteText(changeSeconds: change)
            DesignInlineMessage(level: .attention, title: text.title, message: text.message) { model.dismissDelayNote() }
                .fixedSize(horizontal: false, vertical: true)
                .padding(DesignSpacing.s.pt)
        }
    }
}
