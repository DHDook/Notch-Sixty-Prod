import AppKit

/// E30 S5: asks before Quit while Notch Sixty's software volume is turning the sound down, because that volume ends with the
/// app. Logging out, restarting and shutting down are never held up, and nothing is asked while hosting tests.
@MainActor
enum QuitVolumeWarning {
    static weak var engine: AudioIOEngine?
    /// E36 S13: asked first, when Quit would leave no safe Mac output for separate drivers.
    static weak var inputPath: AudioInputPathModel?
    static var askUnsafeOutput: (_ message: String) -> Bool = { message in
        DesignDialogs.confirm(title: "Quit with no safe sound output?", message: message, buttons: ["Quit", "Cancel"]) == 0
    }
    /// Returns true to quit. Tests replace it.
    static var ask: (_ message: String) -> Bool = { message in
        DesignDialogs.confirm(
            title: "Quit and end Notch Sixty's volume control?", message: message, buttons: ["Quit", "Cancel"]) == 0
    }

    static func message(for engine: AudioIOEngine) -> String? {
        guard engine.quitEndsAttenuation else { return nil }
        let name = engine.selectedOutputDevice?.name ?? "The output"
        return engine.softwareVolumeVerdict.isSafe
            ? "\(name) is turned down only by Notch Sixty. After you quit, anything that plays to it directly is at full level. "
                + "Turn it down on the DAC or amplifier first."
            : "\(name) is turned down only by Notch Sixty, and macOS plays to it when Notch Sixty is not running. Sound that is "
                + "playing now continues at full level. Pause it, or turn the DAC or amplifier down first."
    }

    static func mayQuit() -> Bool {
        if let warning = inputPath?.coordinator?.noSafeOutputWarning, !askUnsafeOutput(warning) { return false }
        guard let engine, let message = message(for: engine) else { return true }
        return ask(message)
    }

    static func mayTerminate() -> Bool {
        if ProductProcessEnvironment.isHostingTests || isSystemQuit(NSAppleEventManager.shared().currentAppleEvent) { return true }
        return mayQuit()
    }

    static func isSystemQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == AEEventID(kAEQuitApplication),
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else { return false }
        return [kAEQuitAll, kAEShutDown, kAERestart, kAEReallyLogOut, kAEShowRestartDialog, kAEShowShutdownDialog, kAELogOut]
            .contains { AEEventID($0) == reason }
    }
}
