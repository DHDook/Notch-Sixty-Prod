import Combine
import Foundation

// E14 S3 (`e14.upmixer`): the Upmixer page's model. Pure status and speaker-role logic, plus the controller that writes the
// system's upmix setting through the engine (which republishes the live graph) and reads the stage's readback. Control
// plane only (main actor). Modes, presets and tuning are V2-9 (owner decisions, 6 Dec 2026).

/// What the page needs from the engine. `AudioIOEngine` conforms; tests inject a fake.
@MainActor
protocol UpmixEngine: AnyObject {
    var upmixEnabled: Bool { get }
    var upmixStrength: Double { get }
    var upmixGraphIsRendering: Bool { get }
    var outputChannelCount: Int { get }
    func setUpmixEnabled(_ enabled: Bool) throws
    func setUpmixStrength(_ value: Double) throws
    func upmixReading() -> UnifiedGraphUpmixReading?
    /// E14 S4 (G7): the buffer-floor reason the running graph left the stage out (nil: it did not).
    var upmixRefusalReason: String? { get }
}

extension AudioIOEngine: UpmixEngine {
    var upmixEnabled: Bool { playbackControlConfiguration.upmixEnabled }
    var upmixStrength: Double { playbackControlConfiguration.upmixStrength }
    var outputChannelCount: Int { Int(selectedOutputDevice?.outputChannelCount ?? 0) }
}

/// What the status line says. Each case carries the words the page shows through `text`.
enum UpmixPageStatus: Equatable {
    /// No System profile describes the speakers yet.
    case noSystem
    /// The matrix says no, with its reason and fix.
    case unavailable(reason: String, fix: String?)
    /// Available, switched off.
    case off(layout: String)
    /// On, with no graph running.
    case waitingForPlayback(layout: String)
    /// On, graph running, but the stage is not in it (it steps aside while measuring or in Virtual Speakers, or the layout rule fails).
    case notInGraph(layout: String)
    /// E14 S4 (G7): on, graph running, but the output buffer is below the upmix floor at this rate; the reason names both.
    case bufferTooSmall(reason: String)
    case upmixing(layout: String)
    /// A real multichannel source: the stage passes it through unchanged (its fade in or out included).
    case passingThrough

    var text: String {
        switch self {
        case .noSystem:
            return "Describe your speakers in system setup first: the upmixer needs to know which output drives each speaker."
        case .unavailable(let reason, let fix):
            return [reason, fix].compactMap { $0 }.joined(separator: " ")
        case .off(let layout):
            return "Off. Turn it on to spread stereo over your \(layout) speakers."
        case .waitingForPlayback(let layout):
            return "On. It starts with playback and spreads stereo over your \(layout) speakers."
        case .notInGraph(let layout):
            return "On, but not in the signal path right now. It steps aside while you measure and in Virtual Speakers, and \(layout) needs one output per speaker."
        case .bufferTooSmall(let reason):
            return reason
        case .upmixing(let layout):
            return "Upmixing stereo to \(layout)."
        case .passingThrough:
            return "Passing a multichannel source through unchanged."
        }
    }

    /// An SF Symbol for the status line.
    var symbol: String {
        switch self {
        case .upmixing: return "checkmark.circle"
        case .passingThrough: return "arrow.right.circle"
        case .off, .waitingForPlayback: return "circle"
        case .noSystem, .unavailable, .notInGraph: return "info.circle"
        case .bufferTooSmall: return "exclamationmark.triangle"
        }
    }

    /// The single decision: matrix answer, setting and readback to one status.
    static func make(
        availability: CapabilityAvailability?, enabled: Bool, layout: String, rendering: Bool,
        reading: UnifiedGraphUpmixReading?, refusal: String? = nil
    ) -> UpmixPageStatus {
        guard let availability else { return .noSystem }
        if case .unavailable(let reason, let fix) = availability { return .unavailable(reason: reason, fix: fix) }
        guard enabled else { return .off(layout: layout) }
        guard rendering else { return .waitingForPlayback(layout: layout) }
        if reading == nil, let refusal { return .bufferTooSmall(reason: refusal) }
        guard let reading else { return .notInGraph(layout: layout) }
        switch reading.state {
        case .upmixing: return .upmixing(layout: layout)
        case .toUpmix: return reading.passMix < 0.5 ? .upmixing(layout: layout) : .passingThrough
        case .toPassThrough, .passingThrough: return .passingThrough
        }
    }
}

/// One speaker of the layout on the page's drawing, and what it receives from the upmix.
struct UpmixSpeakerRole: Equatable, Identifiable {
    enum Share: Equatable {
        /// The stereo pair itself.
        case front
        /// Receives the centre, extracted from the front image.
        case centre
        /// Receives ambience: surrounds, wides and heights.
        case ambience
        /// The LFE lane is never written by the upmix (bass management feeds the subwoofer).
        case none
    }

    var role: OutputProgramRole
    var share: Share
    /// Position on a unit plan view, x from the left (0) to the right (1), y from the screen (0) to the back (1).
    /// Heights share the plan position of their floor neighbour and are marked by `isHeight`.
    var x: Double
    var y: Double
    var isHeight: Bool
    var id: String { role.rawValue }

    var shareText: String {
        switch share {
        case .front: return "Stereo pair"
        case .centre: return "Centre"
        case .ambience: return "Ambience"
        case .none: return "Not used"
        }
    }
}

enum UpmixSpeakerPlan {
    static func roles(for layout: OutputProgramLayout) -> [UpmixSpeakerRole] {
        layout.roles.map { role in
            let (share, x, y, height) = placement(role)
            return UpmixSpeakerRole(role: role, share: share, x: x, y: y, isHeight: height)
        }
    }

    private static func placement(_ role: OutputProgramRole) -> (UpmixSpeakerRole.Share, Double, Double, Bool) {
        switch role {
        case .frontLeft: return (.front, 0.18, 0.08, false)
        case .frontRight: return (.front, 0.82, 0.08, false)
        case .frontCenter: return (.centre, 0.5, 0.04, false)
        case .lowFrequencyEffects: return (.none, 0.34, 0.04, false)
        case .wideLeft: return (.ambience, 0.04, 0.26, false)
        case .wideRight: return (.ambience, 0.96, 0.26, false)
        case .sideLeft: return (.ambience, 0.05, 0.5, false)
        case .sideRight: return (.ambience, 0.95, 0.5, false)
        case .rearLeft: return (.ambience, 0.2, 0.92, false)
        case .rearRight: return (.ambience, 0.8, 0.92, false)
        case .topFrontLeft: return (.ambience, 0.3, 0.2, true)
        case .topFrontRight: return (.ambience, 0.7, 0.2, true)
        case .topMiddleLeft: return (.ambience, 0.3, 0.5, true)
        case .topMiddleRight: return (.ambience, 0.7, 0.5, true)
        case .topRearLeft: return (.ambience, 0.3, 0.78, true)
        case .topRearRight: return (.ambience, 0.7, 0.78, true)
        }
    }
}

@MainActor
final class UpmixController: ObservableObject {
    @Published private(set) var lastError: String?

    private let engine: any UpmixEngine
    private let profiles: ProductProfileController

    init(engine: any UpmixEngine, profiles: ProductProfileController) {
        self.engine = engine
        self.profiles = profiles
    }

    static let explanation = "Spreads a stereo source over all your speakers: a centre from what sits in the middle of the image, and ambience to the surrounds and heights. A real multichannel source (a film in 5.1, for example) passes through unchanged. It adds about 20 ms of delay."

    var enabled: Bool { engine.upmixEnabled }
    var strength: Double { engine.upmixStrength }

    private var arrangement: SystemArrangement? {
        SystemCapabilityText.arrangement(for: profiles.selectedSystemProfile, deviceChannelCount: engine.outputChannelCount)
    }

    var layout: OutputProgramLayout? { arrangement?.layout }

    /// The matrix answer for the selected system's arrangement; nil when no arrangement describes the speakers.
    var availability: CapabilityAvailability? {
        guard let arrangement else { return nil }
        return SystemCapabilityMatrix.evaluate(
            .upmixer, arrangement: arrangement, deviceChannelCount: engine.outputChannelCount,
            upmixer: enabled ? .on : .off)
    }

    /// The switch and slider apply only where the matrix allows the upmixer.
    var canEdit: Bool { availability?.isUsable == true }

    var status: UpmixPageStatus {
        UpmixPageStatus.make(
            availability: availability, enabled: enabled, layout: layout?.displayName ?? "", rendering: engine.upmixGraphIsRendering,
            reading: engine.upmixReading(), refusal: engine.upmixRefusalReason)
    }

    /// The speakers of the selected layout, for the drawing; empty without an arrangement.
    var speakers: [UpmixSpeakerRole] { layout.map(UpmixSpeakerPlan.roles(for:)) ?? [] }

    func setEnabled(_ enabled: Bool) {
        apply { try engine.setUpmixEnabled(enabled) }
    }

    /// Clamps into the range the engine accepts, then applies (the slider commits on release).
    func setStrength(_ value: Double) {
        let range = PlaybackControlConfiguration.upmixStrengthRange
        let clamped = min(max(value.isFinite ? value : PlaybackControlConfiguration.defaultUpmixStrength, range.lowerBound), range.upperBound)
        apply { try engine.setUpmixStrength(clamped) }
    }

    private func apply(_ change: () throws -> Void) {
        do {
            try change()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        objectWillChange.send()
    }
}
