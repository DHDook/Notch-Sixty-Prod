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
    @Environment(\.undoManager) private var undoManager
    @State private var history = EditHistory<Choices>()

    /// G19: what undo covers here. Neither changes the volume upwards: a lower or restored limit only holds it down, and
    /// taking a limit away leaves the volume where it is. "Play at Full Level" has no undo step on purpose: its redo would
    /// go to 0 dB without the question.
    struct Choices: Equatable, Sendable {
        var limitDB: Double?
        var remembersPerSystem: Bool
    }

    private func choicesNow() -> Choices { .init(limitDB: safety.limitDB, remembersPerSystem: safety.remembersVolumePerSystem) }

    static func apply(_ choices: Choices, to engine: AudioIOEngine) throws {
        if engine.volumeSafety.limitDB != choices.limitDB { try engine.setVolumeLimit(choices.limitDB) }
        engine.volumeSafety.setRemembersVolumePerSystem(choices.remembersPerSystem)
    }

    private func edit(_ name: String, _ action: () throws -> Void) {
        let before = choicesNow()
        perform(action)
        guard choicesNow() != before else { return }
        history.record(before: before, after: choicesNow(), name: name, coalesceKey: nil)
    }

    private var safety: VolumeSafetyState { engine.volumeSafety }

    private var limit: Binding<Double?> {
        Binding(get: { safety.limitDB }, set: { value in edit("Change Maximum Level") { try engine.setVolumeLimit(value) } })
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
            if !engine.usesAppVolumeForGroup {
                caption("The volume never goes above this level, whether it is changed here, with the volume keys, by a remote or by switching systems. If another app raises the output's own volume above it, Notch Sixty sets it back. Outputs that do not report decibels use the same slider position. It limits the volume control, not the loudness of the music, and works only while Notch Sixty is running.")
            }
            if engine.usesAppVolumeForGroup {
                caption(Self.groupVolumeNote)
            } else if let note = Self.otherOutputsNote(engine.otherSetupOutputs.map(\.name)) {
                caption(note)
            }

            Toggle("Remember volume for each Playback System", isOn: Binding(
                get: { safety.remembersVolumePerSystem }, set: { value in
                    edit("Change Volume Memory") { safety.setRemembersVolumePerSystem(value) }
                }))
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
                if let reason = safety.unknownFallbackReason {
                    caption(reason + " If that is this output, the sound gets much louder when Notch Sixty stops. Keep the DAC or amplifier volume at an everyday level.")
                }
                if !engine.usesAppVolumeForGroup {
                    caption("This output has no volume control macOS can use, so Notch Sixty turns the sound down itself. If the DAC or amplifier has a volume knob, use it for everyday level: it still works when Notch Sixty is not running.")
                }
            }
            if let message { Text(message).font(DesignType.caption.font).foregroundStyle(.orange) }
        }
        .onAppear {
            engine.connectVolumeSafetyStore()
            history.configure(undoManager: undoManager, live: choicesNow) { try Self.apply($0, to: engine) }
        }
        .onChange(of: undoManager) { _, manager in
            history.configure(undoManager: manager, live: choicesNow) { try Self.apply($0, to: engine) }
        }
    }

    static func name(_ dB: Double) -> String { "\(dB.formatted(.number.precision(.fractionLength(0...1)))) dB" }

    static let groupVolumeNote = "For a device group, Volume, Mute and the maximum level are Notch Sixty's own and reach every device. Each device's own volume is left where it is, so set those for everyday level; one turned up elsewhere is not set back."

    /// G17: the maximum level holds the selected output only.
    static func otherOutputsNote(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let several = names.count > 1
        return "The maximum level covers the selected output. This setup also plays to \(names.formatted(.list(type: .and))), which \(several ? "keep their own volume controls" : "keeps its own volume control")."
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); message = nil } catch { message = error.localizedDescription }
    }
}
