import Foundation

/// The features whose live output is decided by an ARM switch.
enum LiveTreatmentFeature: String, CaseIterable, Sendable {
    /// Speaker ANC (Quiet Zone).
    case quietZone
    /// MIMO room treatment (E19 groundwork; the engine path adopts this switch in a later slice).
    case mimoRoomTreatment
}

/// Why a feature went (or is being taken) from armed to disarmed.
enum LiveTreatmentDisarmReason: String, Equatable, Sendable {
    case user
    case outputDeviceChanged
    /// E15 S3: Follow macOS output is about to move processing to another output.
    case outputFollowed
    case outputDeviceLost
    case sleep
    case sampleRateChanged
    case inputLost
    case microphoneInvalid
    case engineStopped
    case quit
    case transportReconfigured
    /// The howl / instability detector tripped (`N60AncGuard`).
    case instabilityTrip
    /// No new microphone analysis arrived within `LiveTreatmentSafeguards.analysisStallSeconds`.
    case microphoneStalled
    /// The selected measurement microphone changed.
    case inputDeviceChanged
    /// The output gain (volume, headroom) moved beyond `LiveTreatmentSafeguards.outputGainToleranceDB`.
    case outputGainChanged
    /// The seat microphone heard a tone or band louder than its ANC-off baseline (E4 S16).
    case seatRegression
    /// The microphone moved and the supervised re-solve did not recover (E4 S18b).
    case microphoneMoved
    /// The adaptive tonal core or its worker faulted (E4 S18b).
    case adaptiveFault
    /// E26 S4: the bass path changed (fingerprint, or sub-band gain or phase moved past the watch window).
    case bassPathChanged
    /// E4 S27: the zone mode changed while armed (it is part of the earned-cap binding).
    case zoneChanged
    /// E19 S6: the MIMO stage's monitor or thermal budget latched a fault (the delta faded out in 10 ms).
    case treatmentFault
    /// E19 S6: a per-output trim or another part of the chain after the MIMO stage changed.
    case downstreamChainChanged
    /// E19 S6: the feature flag was switched off while armed.
    case featureSwitchedOff
    /// E23 S7b: the engine missed its render deadline while armed, so the treatment stopped before any stage was shed.
    case processingOverload

    /// Shown in the UI after an automatic disarm. Nil for the user's own action.
    var message: String? {
        switch self {
        case .user: return nil
        case .outputDeviceChanged: return "Disarmed: the output device changed. Re-arm to continue."
        case .outputFollowed: return "Disarmed: output changed. Re-arm to continue."
        case .outputDeviceLost: return "Disarmed: the output device was lost. Re-arm to continue."
        case .sleep: return "Disarmed: the Mac went to sleep. Re-arm to continue."
        case .sampleRateChanged: return "Disarmed: the sample rate changed. Re-arm to continue."
        case .inputLost: return "Disarmed: a measurement microphone was lost. Re-arm to continue."
        case .microphoneInvalid: return "Disarmed: the microphone signal was invalid or silent. Re-arm to continue."
        case .engineStopped: return "Disarmed: audio processing stopped. Re-arm to continue."
        case .quit: return "Disarmed: Notch Sixty is quitting."
        case .transportReconfigured: return "Disarmed: the audio path was rebuilt. Re-arm to continue."
        case .instabilityTrip: return "Muted: instability detected. Re-arm to continue."
        case .microphoneStalled: return "Disarmed: the microphone analysis stopped updating. Re-arm to continue."
        case .inputDeviceChanged: return "Disarmed: the measurement microphone changed. Re-arm to continue."
        case .outputGainChanged: return "Disarmed: the output volume changed. Re-arm to continue."
        case .seatRegression: return "Disarmed: the seat got louder than before arming. Re-arm to continue."
        case .microphoneMoved: return "Disarmed: the microphone moved and could not be re-tuned. Re-arm to continue."
        case .adaptiveFault: return "Disarmed: the adaptive tuning faulted. Re-arm to continue."
        case .bassPathChanged: return "Disarmed: your receiver's level or bass settings changed. Re-arm to continue."
        case .zoneChanged: return "Disarmed: the quiet zone changed. Re-arm to continue; the output starts at the starting level again."
        case .treatmentFault: return "Muted: the room treatment went outside its safe bounds. Re-arm to continue."
        case .downstreamChainChanged: return "Disarmed: an output trim or the chain after the treatment changed. Re-arm to continue."
        case .featureSwitchedOff: return "Disarmed: room treatment was switched off."
        case .processingOverload: return "Disarmed: the Mac could not keep up with the processing. Re-arm to continue."
        }
    }
}

/// Why the engine tore its transport down; the engine reports it, the arm switch decides.
enum TransportTeardownCause: Equatable, Sendable {
    case stop
    case quit
    case sleep
    case outputLost
    /// Device-driven or user-driven rebuild (rate change, route change).
    case reconfiguration
    /// The app's own low-latency profile switch. Does not disarm: arming itself causes it.
    case plannedProfileChange
    /// E15 S2: Follow macOS output stopped the transport to move to another output.
    case followOutput
    case other

    var disarmReason: LiveTreatmentDisarmReason? {
        switch self {
        case .stop, .other: return .engineStopped
        case .quit: return .quit
        case .sleep: return .sleep
        case .outputLost: return .outputDeviceLost
        case .followOutput: return .outputFollowed
        case .reconfiguration: return .transportReconfigured
        case .plannedProfileChange: return nil
        }
    }
}

/// What the arm switch watches. Built by the controller from the engine and the microphone.
struct LiveTreatmentEnvironment: Equatable, Sendable {
    var outputDeviceUID: String?
    /// Output sample rate of the running transport; nil when there is none.
    var sampleRate: Double?
    var engineRunning: Bool
    /// False once the reference/error microphone path has failed.
    var inputAvailable: Bool
    /// Latest microphone level when a new measurement arrived since the last observation.
    var microphoneLevelDBFS: Double?
    /// Stable UID of the measurement microphone; nil when unknown (not compared).
    var inputDeviceUID: String? = nil
    /// Output gain from volume and headroom attenuation, dB (0 = unity).
    var outputGainDB: Double = 0
    /// Raw-signal fault in the latest microphone frames (frozen, clipped, offset).
    var microphoneSignalFault: MicrophoneSignalFault? = nil
    /// Live howl-guard trips on the current transport session (E4 S15). Any change from the
    /// value at arming means the guard tripped (a rebuilt session restarts the count).
    var howlGuardTripCount: UInt64 = 0
    /// E26 S4: fingerprint of the bass path (under the flag with a sub in the path); nil is not compared.
    var bassPathFingerprint: String? = nil
    /// E15 S6: the output is wireless and `e15.follow-output` is on (`WirelessOutputPolicy.applies`); arming is refused.
    var outputIsWireless: Bool = false
    /// E39 S7: the output group has a device that is not on the leader's clock (`OutputGroupClockGate`); arming is refused.
    var outputGroupClockRefusal: String? = nil
}

enum LiveTreatmentArmError: Error, Equatable, LocalizedError {
    case engineNotRunning
    case outputUnknown
    /// E15 S6: a wireless output's delay varies, so live treatment cannot be time-aligned.
    case wirelessOutput
    /// E39 S7: a multi-device output group whose devices do not share one clock.
    case independentGroupClocks(String)

    var errorDescription: String? {
        switch self {
        case .wirelessOutput: return WirelessOutputPolicy.liveTreatmentRefusal
        case .independentGroupClocks(let reason): return reason
        case .engineNotRunning: return "Start audio processing before arming."
        case .outputUnknown: return "Select an output device before arming."
        }
    }
}

/// The per-feature ARM switch (owner decision, 27 Oct 2026). It replaces the evidence-based
/// authorisation path: live output may run only while armed.
///
/// - Starts disarmed on every launch and is never persisted: there is no stored state to read.
/// - Arming is one explicit call, `arm(environment:)`.
/// - Any automatic disarm (device change or loss, sleep, rate change, input loss, invalid or
///   silent microphone, engine stop, quit, instability trip) leaves the switch disarmed and
///   latched until the user arms again.
/// - Control plane only (main actor). The realtime path receives the resulting target through
///   the normal snapshot; it never sees this object.
@MainActor
final class LiveTreatmentArm: ObservableObject {
    let feature: LiveTreatmentFeature

    @Published private(set) var isArmed = false
    /// Why the last disarm happened; cleared by the next `arm`. Non-user reasons mean the
    /// switch is latched off until the user re-arms.
    @Published private(set) var lastDisarmReason: LiveTreatmentDisarmReason?

    /// Called once per armed-to-disarmed transition, with the reason. The owner fades its
    /// output out over `LiveTreatmentSafeguards.rampMilliseconds(for:)`.
    var onDisarm: ((LiveTreatmentDisarmReason) -> Void)?

    private var baseline: LiveTreatmentEnvironment?
    private var silentSince: Date?
    private var lastAnalysisAt: Date?

    init(feature: LiveTreatmentFeature) {
        self.feature = feature
    }

    /// True when a non-user event disarmed the switch and the user has not armed again.
    var latchedByEvent: Bool {
        guard let lastDisarmReason else { return false }
        return lastDisarmReason != .user
    }

    var statusMessage: String? { lastDisarmReason?.message }

    /// The single arming action. Requires a running engine and a known output, which become
    /// the baseline the switch then guards.
    func arm(environment: LiveTreatmentEnvironment, now: Date = Date()) throws {
        guard environment.engineRunning, environment.sampleRate != nil else {
            throw LiveTreatmentArmError.engineNotRunning
        }
        guard environment.outputDeviceUID != nil else {
            throw LiveTreatmentArmError.outputUnknown
        }
        guard !environment.outputIsWireless else { throw LiveTreatmentArmError.wirelessOutput }
        if let reason = environment.outputGroupClockRefusal { throw LiveTreatmentArmError.independentGroupClocks(reason) }
        baseline = environment
        silentSince = nil
        lastAnalysisAt = now
        lastDisarmReason = nil
        isArmed = true
    }

    /// Disarms. Safe to call at any time; only the first call after arming has an effect.
    func disarm(_ reason: LiveTreatmentDisarmReason) {
        guard isArmed else { return }
        isArmed = false
        baseline = nil
        silentSince = nil
        lastAnalysisAt = nil
        lastDisarmReason = reason
        onDisarm?(reason)
    }

    /// The howl detector reported a trip. Mutes and latches.
    func reportInstabilityTrip() {
        disarm(.instabilityTrip)
    }

    /// The do-no-harm verifier found the seat louder than its ANC-off baseline. Backs the
    /// anti-noise out (the owner's ramp) and latches.
    func reportSeatRegression() {
        disarm(.seatRegression)
    }

    /// Compares the live environment with the one captured at arming. `now` is injectable so
    /// the silence timer is deterministic in tests.
    func observe(_ environment: LiveTreatmentEnvironment, now: Date = Date()) {
        guard isArmed, let baseline else { return }

        if !environment.engineRunning || environment.sampleRate == nil {
            disarm(.engineStopped)
        } else if environment.outputDeviceUID == nil {
            disarm(.outputDeviceLost)
        } else if environment.outputDeviceUID != baseline.outputDeviceUID {
            disarm(.outputDeviceChanged)
        } else if let rate = environment.sampleRate, let was = baseline.sampleRate,
                  abs(rate - was) >= 0.5 {
            disarm(.sampleRateChanged)
        } else if !environment.inputAvailable {
            disarm(.inputLost)
        } else if let uid = baseline.inputDeviceUID, environment.inputDeviceUID != uid {
            disarm(.inputDeviceChanged)
        } else if environment.outputGainDB.isNaN
                    || abs(environment.outputGainDB - baseline.outputGainDB)
                        > LiveTreatmentSafeguards.outputGainToleranceDB {
            disarm(.outputGainChanged)
        } else if let print = baseline.bassPathFingerprint, environment.bassPathFingerprint != print {
            disarm(.bassPathChanged)
        } else if environment.howlGuardTripCount != baseline.howlGuardTripCount {
            reportInstabilityTrip()
        } else if environment.microphoneSignalFault != nil {
            disarm(.microphoneInvalid)
        } else if let level = environment.microphoneLevelDBFS {
            lastAnalysisAt = now
            observeMicrophone(level: level, now: now)
        } else if feature != .mimoRoomTreatment, let last = lastAnalysisAt,
                  now.timeIntervalSince(last) >= LiveTreatmentSafeguards.analysisStallSeconds {
            // No new analysis: a frozen or starved microphone path must not leave the arm on.
            disarm(.microphoneStalled)
        }
    }

    private func observeMicrophone(level: Double, now: Date) {
        // Digital silence reads as -infinity and is handled by the silence timer below;
        // NaN and +infinity are a broken signal.
        guard !level.isNaN, level != .infinity else {
            disarm(.microphoneInvalid)
            return
        }
        if level <= LiveTreatmentSafeguards.silentMicrophoneFloorDBFS {
            let since = silentSince ?? now
            silentSince = since
            if now.timeIntervalSince(since) >= LiveTreatmentSafeguards.silentMicrophoneSeconds {
                disarm(.microphoneInvalid)
            }
        } else {
            silentSince = nil
        }
    }

    /// The engine tore its transport down. Disarms unless the cause was the app's own
    /// planned profile change.
    func transportTornDown(_ cause: TransportTeardownCause) {
        guard let reason = cause.disarmReason else { return }
        disarm(reason)
    }
}

/// A fault in the raw error-microphone signal that makes live cancellation unsafe (E4 S12).
enum MicrophoneSignalFault: String, Equatable, Sendable {
    /// Non-finite samples.
    case nonFinite
    /// A block of identical non-zero samples: a stuck or frozen capture buffer.
    case frozen
    /// A large share of samples at full scale.
    case clipped
    /// A large constant offset: a broken or disconnected capture path.
    case directCurrentOffset
}

/// Pure plausibility checks on one block of microphone frames. Control plane only.
enum MicrophoneSignalCheck {
    static let minimumFrames = 64
    /// Samples at or above this magnitude count as clipped.
    static let clipMagnitude: Float = 0.999
    /// Fraction of clipped samples that faults the block.
    static let clippedFraction = 0.01
    /// Mean offset (linear full scale) that faults the block: about -20 dBFS.
    static let offsetLimit = 0.1

    static func assess(_ frames: [Float]) -> MicrophoneSignalFault? {
        guard frames.count >= minimumFrames else { return nil }
        // E21 S15 part 3l: the block statistics run in the core; the verdicts and their order are unchanged
        // (non-finite, then frozen, clipped, offset; all-zero blocks are digital silence, not "frozen").
        switch n60_anc_microphone_check(frames, UInt32(frames.count), clipMagnitude, clippedFraction, offsetLimit) {
        case N60_ANC_MIC_NON_FINITE: return .nonFinite
        case N60_ANC_MIC_FROZEN: return .frozen
        case N60_ANC_MIC_CLIPPED: return .clipped
        case N60_ANC_MIC_DC_OFFSET: return .directCurrentOffset
        default: return nil
        }
    }
}
