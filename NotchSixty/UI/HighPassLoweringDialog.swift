import SwiftUI

// E39 S6g (G97, owner decision G87): the one question every page asks before a tweeter's high-pass drops by more than an
// octave, a driver loses its low-pass or a crossover is left behind. The words are the routing editor's.

extension View {
    /// Asks while `lowering` holds one. `confirm` makes the refused change again with the user's consent.
    func highPassLoweringDialog(_ lowering: Binding<HighPassLowering?>, confirm: @escaping () -> Void) -> some View {
        confirmationDialog(
            lowering.wrappedValue?.title ?? "",
            isPresented: Binding(get: { lowering.wrappedValue != nil }, set: { if !$0 { lowering.wrappedValue = nil } }),
            titleVisibility: .visible, presenting: lowering.wrappedValue
        ) { asked in
            Button(asked.confirmTitle, role: .destructive, action: confirm)
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }
}
