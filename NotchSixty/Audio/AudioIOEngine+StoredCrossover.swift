import Foundation

// E39 S6d (G44): the engine half of "a Playback System keeps its active crossover". A speaker wired one amplifier channel
// per driver needs its crossover at every moment it plays, so:
//   - playback is refused, on every way in, while the selected Playback System stores a crossover this engine does not hold;
//   - a system switch that changes the crossover while playing stops first and starts again afterwards.
// Control plane, main actor. Nothing here runs on an audio callback and nothing here is behind a flag.

/// A start or rebuild refused to protect a speaker wired for a crossover. Trying again cannot help, so recovery stops at
/// once and Safe Launch does not count it as a failed start.
protocol CrossoverStartRefusal: Error {}

/// Playback is refused because the output is wired for a crossover and an enabled headphone profile would bypass it.
struct HeadphoneProfileOverCrossoverError: LocalizedError, CrossoverStartRefusal, Equatable {
    var outputName: String
    var errorDescription: String? {
        "\(outputName) feeds separate speaker drivers through a crossover, and a headphone profile would play it without one."
            + " Turn off the headphone profile, or remove the crossover on the Speakers & Room page."
    }
}

/// Playback is refused because the selected Playback System stores an active crossover the engine does not hold, or because
/// a setup change could not be put back completely (`missingParts`).
struct StoredCrossoverMissingError: LocalizedError, CrossoverStartRefusal, Equatable {
    var systemName: String
    /// Why loading the system failed, when it did.
    var restoreFailure: String?
    /// E36 G71: the editor could not load the system itself, so no edit of its crossover can be made until it is loaded.
    var editRefused = false
    /// The system came from a backup with a device missing and is not selected yet.
    var needsReview = false
    /// E39 S6f (G90): the settings the engine does not hold as the system stores them.
    var missingParts: [String] = []

    var errorDescription: String? {
        if needsReview {
            return "“\(systemName)” plays this output through a crossover, but one of its devices is missing, so audio stays"
                + " off to protect your speakers. Choose it in the Playback System menu to review its devices, or choose another"
                + " system."
        }
        if !missingParts.isEmpty {
            return "A change to “\(systemName)” could not be undone completely, so audio stays off to protect your speakers. Not"
                + " put back: \(missingParts.joined(separator: ", "))." + (restoreFailure.map { " The reason was: \($0)" } ?? "")
                + " On the Speakers & Room page, load the system again."
        }
        let cause = restoreFailure.map { " The reason was: \($0)" } ?? ""
        return "The crossover saved with “\(systemName)” is not loaded, so audio stays off to protect your speakers.\(cause)"
            + " On the Speakers & Room page, load the system again, or \(editRefused ? "" : "set or ")remove its crossover."
    }
}

extension AudioIOEngine {
    /// True while a session exists. False while idle and in the gaps between two sessions (a rate change, a lost output,
    /// another app's exclusive hold, `failed`), when the next build reads whatever configuration is stored then.
    var transportSessionBuilt: Bool {
        transportSession != nil || nChannelTransportSession != nil || binauralHeadphoneTransportSession != nil
    }

    /// The first check of a tool that plays straight to the outputs (a tone, a sweep). It is refused while a setup change
    /// runs or playback is about to start again after one (E39 S6f, G56): it would meet that start, and make it give up.
    func requireStoredCrossover() throws {
        if transport.setupRestartsPending > 0 { throw SpeakerSetupRefusal.changeRunning }
        try requireNoSetupChange()
        try requireStoredCrossoverForStart()
    }

    /// Refuses audible playback while the stored crossover is missing, and on the capture path to separate drivers
    /// (E36 S13). A silent processing-off session is exempt: it renders zeros and its tap keeps other apps off the same
    /// speakers. Resuming it checks again.
    func requireStoredCrossoverForStart() throws {
        let block: (any LocalizedError)? = transport.storedCrossoverBlock?()
        guard let error = block ?? separateDriversRefusal(separateDriverOutputKinds)
                ?? ActiveSpeakerFailsafe.unnamedRebuiltDriver(in: speakerRoutingConfiguration) else { return }
        setLastError(error.localizedDescription)
        throw error
    }

    /// The check at the one place every session is built (start, rate change, wake, a returned output, a plug-in
    /// rebuild). An enabled headphone profile plays the output as plain stereo, whatever the routing says, so it is
    /// refused on a device the routing's crossover feeds. An output group is built across all its devices (G54).
    func requireCrossoverForBuild(output: AudioOutputDevice) throws {
        if headphoneDeviceProfileConfiguration?.enabled == true, let routing = speakerRoutingConfiguration,
           let uid = ([output.uid] + (activeOutputGroup?.deviceUIDs ?? []))
               .first(where: ActiveSpeakerFailsafe.crossoverDeviceUIDs(routing).contains) {
            let error = HeadphoneProfileOverCrossoverError(outputName: outputDevices.first { $0.uid == uid }?.name ?? output.name)
            setLastError(error.localizedDescription)
            throw error
        }
        if !transport.processingOffHold { try requireStoredCrossoverForStart() }
    }

    /// Sets the routing of a Playback System being applied, in one step from the old one to the new one. With no session
    /// it is only stored: whether it can run is decided when the next session is built, which refuses rather than
    /// playing without it. With a session running a routing change is the caller's (`stoppingForCrossoverChange`, or
    /// a setup change, which sets it live itself), so only a switched-off routing is stored here.
    func restoreSpeakerRoutingConfiguration(_ configuration: SpeakerRoutingConfiguration?) {
        guard configuration != speakerRoutingConfiguration else { return }
        let enabled = configuration?.enabled == true || speakerRoutingConfiguration?.enabled == true
        guard !transportSessionBuilt || !enabled else { return }
        transport.setSpeakerRoutingConfiguration(configuration)
        // E23 G90: a held device that now feeds a crossover is muted.
        refreshExclusiveHold()
    }

    /// Runs `body`, which applies a system whose routing is `target`. When a session is running and the routing changes,
    /// the session fades out and stops first and playback starts again afterwards, whether `body` succeeded or was
    /// rolled back, as the output picker does; the start checks refuse it if the crossover it needs is missing. A silent
    /// processing-off session is rebuilt silent. Without a restart hook (no `ProductController`) playback stays stopped.
    /// `groupChanges` (E39 S6f, G35): the system plays through other devices, which stops playback the same way.
    func stoppingForCrossoverChange<T>(
        to target: SpeakerRoutingConfiguration?, groupChanges: Bool = false, _ body: () throws -> T
    ) throws -> T {
        let live = speakerRoutingConfiguration
        let crossoverChanges = target != live && (target?.enabled == true || live?.enabled == true)
        guard transportSessionBuilt, crossoverChanges || groupChanges else { return try body() }
        if processingOffHoldBuilt { return try rebuildingProcessingOffHold(body) }
        transport.noteUserStop()
        stopForSetupChange(cause: .stop)
        defer {
            // E39 G94: the restart starts later, so what only the new setup feeds is muted now.
            if let restart = transport.setupChangeRestart { extendCrossoverGap(); restart() } else { endCrossoverGap() }
        }
        return try body()
    }
}
