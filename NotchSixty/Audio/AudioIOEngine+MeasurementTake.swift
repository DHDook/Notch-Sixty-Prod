import Foundation

/// E38 S2 (design note 7, Q4): why the engine cannot play a moving-mic take on an active-crossover layout.
enum MeasurementTakeError: Error, Equatable, LocalizedError {
    /// Nothing is running, so there is no routed graph to play the take through.
    case engineIdle
    /// Another feature holds the generator or the audition slot, or the running renderer cannot take the edit.
    case unavailable(String)
    /// The level is above the -6 dBFS RMS ceiling, or the settings cannot form a generator stage at the output rate.
    case aboveCeiling

    static let engineIdleMessage = "Start the engine to measure an active-crossover layout."

    var errorDescription: String? {
        switch self {
        case .engineIdle: Self.engineIdleMessage
        case .unavailable(let reason): reason
        case .aboveCeiling: "The measurement noise must stay at or below -6 dBFS."
        }
    }
}

// E38 S2: the moving-mic take on a routed (active-crossover) layout. The noise plays through the running graph on one
// program lane with every other lane muted, so each driver gets only its band through its own crossover, driver EQ,
// delays and protection, and the take is the summed speaker that room correction sees. Room correction and the user EQ
// are bypassed for the take through the audition slot (`AuditionOverride.measurementTake`); the generator and the
// bypass go in and out in one republish each. Control plane, main actor; never called from an audio callback. A
// session stop or an output change tears the transport down, which clears both (`tearDownTransport`).
extension AudioIOEngine {
    /// True while a moving-mic take holds the audition slot.
    var measurementTakeActive: Bool { auditionOverride?.bypassUserEQ == true }

    /// Starts (or, while a take runs, re-levels) the take's noise on `lane` with room correction and the user EQ
    /// bypassed. Throws and leaves the graph, the generator and the slot as they were when the engine cannot take it.
    func playMeasurementTake(_ settings: SignalGeneratorSettings, lane: Int) throws {
        guard settings.levelDB <= SignalGeneratorSettings.hardCeilingDB,
              settings.ceilingDB <= SignalGeneratorSettings.hardCeilingDB else { throw MeasurementTakeError.aboveCeiling }
        guard lifecycleState != .idle else { throw MeasurementTakeError.engineIdle }
        guard let session = nChannelTransportSession, liveGraphEditsAvailable else {
            throw MeasurementTakeError.unavailable(
                "Playback is running on a renderer that cannot add the measurement noise. Restart playback, then measure.")
        }
        if !measurementTakeActive {
            if auditionOverride != nil {
                throw MeasurementTakeError.unavailable("Close the listening comparison first, then measure.")
            }
            if liveGenerator != nil {
                throw MeasurementTakeError.unavailable("Another test signal is playing. Stop it, then measure.")
            }
            if let reason = auditionSystemDomainsRefusal { throw MeasurementTakeError.unavailable(reason) }
        }
        let selection = SignalGeneratorLaneSelection.lane(lane)
        guard let shape = UnifiedGraphLayoutShape(roles: session.routePlan.programLayout.roles),
              selection.mask(laneCount: shape.laneCount, lfeLane: shape.lfeLane) != nil else {
            throw MeasurementTakeError.unavailable("The running layout has no lane \(lane + 1) to measure.")
        }
        guard settings.stageParams(active: true, sampleRate: session.outputFormat.sampleRate) != nil else {
            throw MeasurementTakeError.unavailable("The measurement noise cannot play at the output's sample rate.")
        }
        let previousOverride = auditionOverride
        let wanted = LiveGenerator(settings: settings, selection: selection)
        auditionOverride = .measurementTake
        var inputs = currentLiveGraphInputs
        inputs.generator = wanted
        do {
            try republishLiveGraph(inputs)
        } catch {
            auditionOverride = previousOverride
            throw MeasurementTakeError.unavailable(error.localizedDescription)
        }
        liveGenerator = wanted
    }

    /// Removes the take's noise and bypass in one republish. Returns false when the running graph refused it twice; the
    /// slot and the generator then stay set, so the engine state still matches the graph that plays and a retry, a stop
    /// or an output change (which tears the transport down) removes them. A call with no take running does nothing.
    @discardableResult
    func endMeasurementTake() -> Bool {
        guard measurementTakeActive else { return true }
        guard nChannelTransportSession != nil else {
            auditionOverride = nil
            liveGenerator = nil
            return true
        }
        let takeOverride = auditionOverride
        let takeGenerator = liveGenerator
        auditionOverride = nil
        for _ in 0..<2 {
            var inputs = currentLiveGraphInputs
            inputs.generator = nil
            if (try? republishLiveGraph(inputs)) != nil {
                liveGenerator = nil
                return true
            }
        }
        auditionOverride = takeOverride
        liveGenerator = takeGenerator
        return false
    }

    /// `setLiveGenerator`'s owner check: the MIMO probe (E19 S12c) and a moving-mic take each own the generator stage
    /// while they run, so no other feature can stop or swap their signal.
    func refuseGeneratorEditWhileOwned() throws {
        if probeStimulusInstalled { throw MIMOProbeFeedError.generatorBusy }
        if measurementTakeActive { throw MeasurementTakeError.unavailable(Self.measurementTakeHoldsSlot) }
    }

    /// The refusal every other audition-slot writer gives while a take holds the slot, so nothing can drop the take's
    /// bypass while its noise still plays.
    static let measurementTakeHoldsSlot = "A moving-mic measurement is running. Finish or cancel it first."
}
