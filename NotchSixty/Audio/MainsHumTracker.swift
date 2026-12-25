import Foundation

/// E38 S49 (G191): Continuous Tracking of the Mains Notch. While the switch is on and the engine runs, it reads the hum detector
/// of the live graph about once a second and moves the notch when the core says so (`n60_mains_tracker_update`, which holds
/// the whole rule). Main actor only; it never touches the audio thread. The engine owns it and calls `update` when its settings
/// or its state change.
@MainActor
final class MainsHumTracker {
    /// The detector finishes a window every second; a reading of a window already seen changes nothing.
    static let interval = Duration.seconds(1)

    private var task: Task<Void, Never>?
    private var state = MainsHumTracker.fresh()
    /// "Detect" switches the detector on for a moment and moves the notch itself; tracking waits for it.
    private(set) var held = false
    /// Detect has turned the switch on for its own reading; the user has it off.
    var borrowsSwitch = false
    var isPolling: Bool { task != nil }

    deinit { task?.cancel() }

    private static func fresh() -> n60_mains_tracker {
        var out = n60_mains_tracker()
        out.structSize = UInt32(MemoryLayout<n60_mains_tracker>.size)
        return out
    }

    /// Starts or stops the timer to match the switch and the engine's state. A stop forgets the readings.
    func update(engine: AudioIOEngine) {
        let wanted = !held && engine.dynamicsConfiguration.mainsNotch.continuousTracking && engine.lifecycle.state == .running
        guard wanted != isPolling else { return }
        task?.cancel()
        task = nil
        state = Self.fresh()
        guard wanted else { return }
        task = Task { @MainActor [weak engine] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interval)
                guard !Task.isCancelled, let engine else { return }
                engine.pollMainsHumTracking()
            }
        }
    }

    func hold(_ value: Bool, engine: AudioIOEngine) {
        held = value
        update(engine: engine)
    }

    /// Where the notch should go after this reading, or nil to leave it. While tracking waits the reading does not count, which
    /// ends the run of agreeing ones: what was heard before the wait says nothing about the hum after it.
    func retune(reading: n60_mains_readback, notchHz: Double, waiting: Bool = false) -> Double? {
        var reading = reading
        if waiting { reading.confidence = 0 }
        var target = 0.0
        guard !held, n60_mains_tracker_update(&state, &reading, notchHz, &target) == N60_STATUS_OK, target > 0 else { return nil }
        return target
    }
}

extension AudioIOEngine {
    /// One step of Continuous Tracking (its timer calls this; tests call it directly). A retune posts one live parameter: the
    /// notch crossfades to the new frequency and nothing is rebuilt.
    func pollMainsHumTracking() {
        guard dynamicsConfiguration.mainsNotch.continuousTracking, lifecycle.state == .running,
              let reading = overloadLiveGraphHost?.mainsHumReading() else { return }
        // The notch waits while a room treatment is on or being checked (a settings change ends the one and would show
        // up in the other) and while a Quiet Zone runs, as every other automatic change does.
        let waiting = mimoGraphTreatment.isArmed || mimoGraphTreatment.probeSession?.isLive == true || activeQuietZoneRuntimeTarget.active
        guard let target = mainsHumTracker.retune(
            reading: reading, notchHz: dynamicsConfiguration.mainsNotch.fundamentalHz, waiting: waiting) else { return }
        var updated = dynamicsConfiguration
        updated.mainsNotch.trackedFundamentalHz = target
        // Not something the user did: a message on screen stays, and a refusal leaves the notch where it is.
        let message = lastErrorDescription
        try? replaceDynamicsConfiguration(updated)
        if message != nil { setLastError(message) }
    }
}

extension DynamicsConfiguration {
    /// This configuration with the frequency Continuous Tracking found in `other`, when both track from the same region and the
    /// same detected frequency: following the hum is not an edit, so it neither marks a preset as changed nor ends an undo.
    /// What Detect found is one (G197).
    func takingTrackedHum(from other: DynamicsConfiguration) -> DynamicsConfiguration {
        guard mainsNotch.continuousTracking, other.mainsNotch.continuousTracking, mainsNotch.region == other.mainsNotch.region,
              mainsNotch.detectedFundamentalHz == other.mainsNotch.detectedFundamentalHz else { return self }
        var out = self
        out.mainsNotch.trackedFundamentalHz = other.mainsNotch.trackedFundamentalHz
        return out
    }

    /// Without the frequency Continuous Tracking moves by itself.
    var withoutTrackedHum: DynamicsConfiguration {
        guard mainsNotch.continuousTracking else { return self }
        var out = self
        out.mainsNotch.trackedFundamentalHz = nil
        return out
    }
}
