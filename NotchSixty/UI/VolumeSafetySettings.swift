import SwiftUI

/// E30 S5: volume protection in the Settings window's Volume card. Shown only with `e30.everyday` on.
struct VolumeSafetySettings: View {
    let engine: AudioIOEngine
    /// Asks before full level; tests replace it.
    var confirmFullLevel: () -> Bool = {
        DesignDialogs.confirm(
            title: "Play at full level?",
            message: "Notch Sixty's volume goes to 0 dB at once. Turn the DAC or amplifier down first.",
            buttons: ["Play at Full Level", "Cancel"]) == 0
    }
    @State private var message: String?

    private var safety: VolumeSafetyState { engine.volumeSafety }

    private var limit: Binding<Double?> {
        Binding(get: { safety.limitDB }, set: { value in perform { try engine.setVolumeLimit(value) } })
    }

    /// The offered limits plus a stored one that is not among them.
    private var choices: [Double] {
        let stored = safety.limitDB.map { [$0] } ?? []
        return Array(Set(VolumeSafetyState.limitChoicesDB + stored)).sorted(by: >)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Divider()
            HStack(spacing: DesignSpacing.m.pt) {
                Text("Maximum level")
                Spacer()
                Picker("Maximum level", selection: limit) {
                    Text("Off").tag(Double?.none)
                    ForEach(choices, id: \.self) { Text(Self.name($0)).tag(Double?.some($0)) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            caption("The volume never goes above this level, whether it is changed here, with the volume keys, by a remote or by switching systems. If another app raises the output's own volume above it, Notch Sixty sets it back. Outputs that do not report decibels use the same slider position. It limits the volume control, not the loudness of the music, and works only while Notch Sixty is running.")

            Toggle("Remember volume for each Playback System", isOn: Binding(
                get: { safety.remembersVolumePerSystem }, set: { safety.setRemembersVolumePerSystem($0) }))
            caption("Switching systems goes back to the volume you last used with that system on the same output.")

            if let reason = engine.volumeLockReason {
                Label("Volume locked", systemImage: "lock.fill").font(.headline)
                caption(reason)
                Button("Play at Full Level…") {
                    if confirmFullLevel() { perform { try engine.playAtFullLevel() } }
                }
                .disabled(safety.limitDB != nil || engine.masterVolumeConfiguration.level == 1)
                .help(safety.limitDB != nil ? "Turn the maximum level off first." : "Sets Notch Sixty's volume to 0 dB, for use with a DAC or amplifier volume.")
            } else if engine.masterVolumeCapabilities.controlMode == .softwareDSP {
                caption("This output has no volume control macOS can use, so Notch Sixty turns the sound down itself. If the DAC or amplifier has a volume knob, use it for everyday level: it still works when Notch Sixty is not running.")
            }
            if let message { Text(message).font(DesignType.caption.font).foregroundStyle(.orange) }
        }
        .onAppear { engine.connectVolumeSafetyStore() }
    }

    static func name(_ dB: Double) -> String { "\(dB.formatted(.number.precision(.fractionLength(0...1)))) dB" }

    private func caption(_ text: String) -> some View {
        Text(text).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); message = nil } catch { message = error.localizedDescription }
    }
}
