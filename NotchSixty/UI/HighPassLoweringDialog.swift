import SwiftUI

// E39 S6g (G97, owner decision G87): the one question every page asks before a tweeter's high-pass drops by more than an
// octave. The words are the routing editor's.

extension View {
    /// Asks while `lowering` holds one. `confirm` makes the refused change again with the user's consent.
    func highPassLoweringDialog(_ lowering: Binding<HighPassLowering?>, confirm: @escaping () -> Void) -> some View {
        confirmationDialog(
            "Lower the tweeter's high-pass?",
            isPresented: Binding(get: { lowering.wrappedValue != nil }, set: { if !$0 { lowering.wrappedValue = nil } }),
            titleVisibility: .visible, presenting: lowering.wrappedValue
        ) { _ in
            Button("Lower it", role: .destructive, action: confirm)
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }
}
