import SwiftUI

// E39 S6h (G45, Q15): the one question an output picker asks before it takes the output away from a group of devices.

extension View {
    /// Asks while `leave` holds a device. `error` gets the reason when the change is refused, or fails when playback starts again.
    func leaveOutputGroupDialog(
        _ leave: Binding<OutputGroupLeave?>, profiles: ProductProfileController?, error: Binding<String?>,
        chosen: @escaping (String) -> Void = { _ in }
    ) -> some View {
        modifier(LeaveOutputGroupDialog(leave: leave, profiles: profiles, error: error, chosen: chosen))
    }
}

private struct LeaveOutputGroupDialog: ViewModifier {
    @Binding var leave: OutputGroupLeave?
    var profiles: ProductProfileController?
    @Binding var error: String?
    /// E36 S10: the output was chosen; the Dashboard moves the Mac's output with it at the next start.
    var chosen: (String) -> Void

    func body(content: Content) -> some View {
        if let profiles {
            content
                .confirmationDialog(
                    leave?.title ?? "", isPresented: Binding(get: { leave != nil }, set: { if !$0 { leave = nil } }),
                    titleVisibility: .visible, presenting: leave
                ) { choice in
                    Button("Leave the group", role: .destructive) {
                        do {
                            error = try profiles.leaveOutputGroup(playingOn: choice.deviceUID)
                            chosen(choice.deviceUID)
                        } catch { self.error = error.localizedDescription }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { choice in Text(choice.message) }
                .onReceive(profiles.$setupChangeStatus.dropFirst()) { status in
                    if let failure = status.failure { error = failure }
                }
        } else {
            content
        }
    }
}
