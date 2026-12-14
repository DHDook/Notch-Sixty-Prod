import Foundation

// E38 I6 (`e38.silence-when-off`, graduated): what the processing-off coordinator needs from the engine for its status. Main actor, control
// plane only; nothing here runs on an audio callback.

/// The device other apps play to, which the session taps: a fold source or a Virtual Speakers program source when one
/// is configured, otherwise the selected output. Pure, so tests drive it without an engine.
enum ProcessingOffSilenceTarget {
    static func resolve(
        selected: AudioOutputDevice?, foldSourceUID: String?, spatialSourceUID: String?, devices: [AudioOutputDevice]
    ) -> ProcessingOffSilenceCoordinator.Output? {
        guard let selected else { return nil }
        let uid = foldSourceUID ?? spatialSourceUID ?? selected.uid
        let name = uid == selected.uid ? selected.name : (devices.first { $0.uid == uid }?.name ?? uid)
        return .init(uid: uid, name: name)
    }
}

extension AudioIOEngine {
    /// The device the silent session holds through its own tap, by the sessions' source rule.
    var processingOffSilenceTarget: ProcessingOffSilenceCoordinator.Output? {
        var foldSource: String?
        if let plan = programFoldPlan, !plan.foldDown.usesDriverSource, !plan.sourceUID.isEmpty {
            foldSource = plan.sourceUID
        }
        var spatialSource: String?
        if let headphone = headphoneDeviceProfileConfiguration, headphone.enabled,
           headphone.spatialMode == .virtualSpeakers, let source = headphone.programSourceDeviceUID {
            spatialSource = source
        }
        return ProcessingOffSilenceTarget.resolve(
            selected: selectedOutputDevice, foldSourceUID: foldSource, spatialSourceUID: spatialSource,
            devices: outputDevices)
    }

    /// E38 G123: true while the device macOS plays to when processing is off (the session's tap target) feeds crossover
    /// ways on separate channels, so macOS's direct playback could reach a way.
    var processingOffActiveCrossoverMap: Bool {
        let target = processingOffSilenceTarget?.uid
        // The stereo bus routing drives the selected output; a fold or Virtual Speakers source is another device.
        return ProcessingOffCrossoverWarning.isActiveCrossoverMap(
            outputUID: target,
            stereoBusRoutingActive: physicalSpeakerBusRoutingActive && target == selectedOutputDevice?.uid,
            stereoMode: bassManagementConfiguration.physicalOutputMode,
            speakerRouting: speakerRoutingConfiguration)
    }

    /// The app holding `uid` exclusively (hog mode), or nil when the device is free, unknown or unreadable. A held
    /// device is never reported silenced: muting it would silence the very app the E23 S8 hold waits for.
    func processingOffSilenceHolder(ofUID uid: String) -> String? {
        guard let device = outputDevices.first(where: { $0.uid == uid }),
              let holder = exclusiveHolder(of: device) else { return nil }
        return holder.name ?? "Another app"
    }
}
