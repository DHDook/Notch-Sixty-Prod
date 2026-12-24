import SwiftUI

// E39 S6h (G45, Q15): the one question an output picker asks before it takes the output away from a group of devices.

extension View {
    /// Asks while `leave` holds a device. `error` gets the reason when the change is refused, or fails when playback starts again.
    func leaveOutputGroupDialog(
        _ leave: Binding<OutputGroupLeave?>, profiles: ProductProfileController?, error: Binding<String?>
    ) -> some View {
        modifier(LeaveOutputGroupDialog(leave: leave, profiles: profiles, error: error))
    }
}

private struct LeaveOutputGroupDialog: ViewModifier {
    @Binding var leave: OutputGroupLeave?
    var profiles: ProductProfileController?
    @Binding var error: String?

    func body(content: Content) -> some View {
        if let profiles {
            content
                .confirmationDialog(
                    leave?.title ?? "", isPresented: Binding(get: { leave != nil }, set: { if !$0 { leave = nil } }),
                    titleVisibility: .visible, presenting: leave
                ) { choice in
                    Button("Leave the group", role: .destructive) {
                        do {
                            try profiles.leaveOutputGroup(playingOn: choice.deviceUID)
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in Text(OutputGroupLeave.message) }
                .onReceive(profiles.$setupChangeStatus.dropFirst()) { status in
                    if let failure = status.failure { error = failure }
                }
        } else {
            content
        }
    }
}
