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

/// The dialog's "Leave the group". E36 G66: with the Mac kept silent the group is left behind the holding tap and the
/// Mac's output moves to the chosen device; the leave is not undone.
@MainActor
enum LeaveOutputGroup {
    @discardableResult
    static func leave(
        playingOn uid: String, profiles: ProductProfileController,
        finished: @escaping (Result<String?, Error>) -> Void
    ) -> Task<Void, Never>? {
        SilentOutputChange.run(
            to: uid, engine: profiles.engine, pick: true,
            change: { try profiles.leaveOutputGroup(playingOn: uid) }, finished: finished)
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
                        LeaveOutputGroup.leave(playingOn: choice.deviceUID, profiles: profiles) { result in
                            switch result {
                            case .success(let note):
                                error = note
                                chosen(choice.deviceUID)
                            case .failure(let failure): error = failure.localizedDescription
                            }
                        }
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
