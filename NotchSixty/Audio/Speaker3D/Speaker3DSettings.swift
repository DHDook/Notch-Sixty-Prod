import Foundation
import Observation

// E35 S3 (`e35.speaker-3d`): the stored settings of "3D sound from two speakers" (crosstalk cancellation), the status the
// page shows, and the per-rate design cache the engine uses. Control plane only: the design (`CrosstalkCancellerDesign`,
// E35 S1 maths through `n60/xtc.h`) allocates and runs FFTs, so it runs on the main actor when a graph is built and never
// on an audio callback. The render path sees only the finished CROSSTALK stage list (graph ABI v58, E35 S2).
//
// Owner decisions (E35, 5 Dec 2026): one constant regularisation (the design default), never tied to the volume and
// never tuned per setup; model mode is free-field point sources only, with no head model. Nothing here is armed: no
// microphone is in the loop while playing.

/// Where the canceller's plant comes from (E35 design note, "Two sources for the plant").
enum Speaker3DDesignSource: String, Codable, Equatable, Sendable, CaseIterable {
    /// Free-field point sources at the typed angle and distance (no head model).
    case model
    /// The listener's own in-ear measurement (`Speaker3DMeasurement`, E35 S3 part 4).
    case measured

    var title: String {
        switch self {
        case .model: return "Speaker angle"
        case .measured: return "My in-ear measurement"
        }
    }
}

/// What the user chose. Stored on `SystemArrangement.speaker3D` (additive: older files decode without it).
struct Speaker3DSettings: Codable, Equatable, Sendable {
    /// Half the angle the two speakers make at the seat. The design accepts anything in front; the page offers 3 to 60.
    static let halfAngleRange: ClosedRange<Double> = 3...60
    /// Seat to speaker. The design accepts 0.3 to 20 m; the page offers 0.3 to 6 m.
    static let distanceRange: ClosedRange<Double> = 0.3...6
    static let strengthRange: ClosedRange<Double> = 0...1

    var enabled = false
    /// 0 is a pure delay (no cancellation), 1 the full canceller. A live stage parameter: changing it redesigns nothing.
    var strength = 1.0
    var halfAngleDegrees = 30.0
    var distanceMeters = 2.0
    /// E35 S3 part 4: model (angle and distance) or the in-ear measurement. Absent in older files decodes as model.
    var source = Speaker3DDesignSource.model
    /// The in-ear measurement the measured source designs from (kept when the user switches back to the model).
    var measurement: Speaker3DMeasurementReference?

    init(
        enabled: Bool = false, strength: Double = 1.0, halfAngleDegrees: Double = 30.0, distanceMeters: Double = 2.0,
        source: Speaker3DDesignSource = .model, measurement: Speaker3DMeasurementReference? = nil
    ) {
        self.enabled = enabled
        self.strength = strength
        self.halfAngleDegrees = halfAngleDegrees
        self.distanceMeters = distanceMeters
        self.source = source
        self.measurement = measurement
    }

    /// Values outside the ranges (a hand-edited file) are pulled inside them, so a profile load never fails on them.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        strength = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .strength), Self.strengthRange, 1)
        halfAngleDegrees = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .halfAngleDegrees), Self.halfAngleRange, 30)
        distanceMeters = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .distanceMeters), Self.distanceRange, 2)
        // An unknown source (a newer file) falls back to the model rather than failing the profile load.
        source = (try? c.decodeIfPresent(Speaker3DDesignSource.self, forKey: .source)) ?? .model
        measurement = try? c.decodeIfPresent(Speaker3DMeasurementReference.self, forKey: .measurement)
    }

    static func clamp(_ value: Double?, _ range: ClosedRange<Double>, _ fallback: Double) -> Double {
        guard let value, value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Why these values cannot be applied, or nil.
    var issue: Speaker3DError? {
        if !strength.isFinite || !Self.strengthRange.contains(strength) { return .strength(strength) }
        if !halfAngleDegrees.isFinite || !Self.halfAngleRange.contains(halfAngleDegrees) { return .angle(halfAngleDegrees) }
        if !distanceMeters.isFinite || !Self.distanceRange.contains(distanceMeters) { return .distance(distanceMeters) }
        if source == .measured, measurement == nil { return .noMeasurement }
        return nil
    }

    /// The angle and distance of the E29 room geometry (the room-correction project's listener and speakers): half the
    /// angle the two speakers make at the listener in the horizontal plane, and the mean listener-to-speaker distance in
    /// 3D. nil when the speakers are not in front of the listener on either side, or the values fall outside the ranges.
    /// The model is symmetric, so an off-centre seat is approximated by its mean half angle.
    static func positions(from geometry: RoomGeometryModel) -> (halfAngleDegrees: Double, distanceMeters: Double)? {
        let l = geometry.leftSpeaker, r = geometry.rightSpeaker, seat = geometry.listener
        // Forward is from the seat towards the midpoint of the pair.
        let fx = (l.x + r.x) / 2 - seat.x, fy = (l.y + r.y) / 2 - seat.y
        let forward = hypot(fx, fy)
        guard forward > 0.05 else { return nil }
        func azimuth(_ p: RoomGeometryPoint3D) -> Double {
            let dx = p.x - seat.x, dy = p.y - seat.y
            // Signed angle from forward to the speaker, in degrees (positive to the right of forward in plan view).
            return atan2(fx * dy - fy * dx, fx * dx + fy * dy) * 180 / .pi
        }
        let a = azimuth(l), b = azimuth(r)
        // One speaker on each side, both in front.
        guard a * b < 0, abs(a) < 90, abs(b) < 90 else { return nil }
        let half = (abs(a) + abs(b)) / 2
        let distance = (seat.distance(to: l) + seat.distance(to: r)) / 2
        guard halfAngleRange.contains(half), distanceRange.contains(distance) else { return nil }
        return ((half * 10).rounded() / 10, (distance * 100).rounded() / 100)
    }
}

enum Speaker3DError: Error, Equatable, LocalizedError {
    case strength(Double)
    case angle(Double)
    case distance(Double)
    case noSpeakerSetup
    case noMeasurement

    var errorDescription: String? {
        switch self {
        case .strength(let v): return "Strength \(v) is outside 0 to 100 %."
        case .angle(let v):
            return "Speaker angle \(v)° is outside \(Int(Speaker3DSettings.halfAngleRange.lowerBound))° to \(Int(Speaker3DSettings.halfAngleRange.upperBound))°."
        case .distance(let v): return "Speaker distance \(v) m is outside 0.3 to 6 m."
        case .noSpeakerSetup: return "Set up your speakers first (Speakers & Room), then turn on 3D sound."
        case .noMeasurement: return "Measure at your ears first, or design from the speaker angle."
        }
    }
}

/// Where a graph is being built, for the refusal reasons.
enum Speaker3DPlacement: Equatable, Sendable {
    /// The plain stereo session. `headphones`: a headphone profile drives this output.
    case stereo(headphones: Bool)
    /// An N-channel layout session (`mainSpeakers`: lanes that are not LFE; `frontPair`: front left and right exist).
    case layout(mainSpeakers: Int, frontPair: Bool)
    /// The binaural (Virtual Speakers) headphone session.
    case virtualSpeakers
}

/// What the page shows about the canceller.
enum Speaker3DStatus: Equatable, Sendable {
    case off
    /// On, and nothing is playing: the canceller is designed when playback starts.
    case waitingForPlayback
    /// Running in the graph. Separation is the design's prediction at the seat (200 Hz to 8 kHz), not a measurement.
    case active(predictedSeparationDB: Double, latencyMilliseconds: Double, headroomDB: Double)
    /// On, but this setup cannot run it. The canceller stays out of the graph; playback is never refused for it.
    case refused(String)

    var text: String {
        switch self {
        case .off: return "Off."
        case .waitingForPlayback: return "On. The canceller is designed for your output when playback starts."
        case .active(let separation, let latency, let headroom):
            return String(
                format: "On: about %.0f dB less of each speaker at the opposite ear (predicted), %.0f ms delay, %.1f dB of headroom set aside.",
                separation, latency, headroom)
        case .refused(let reason): return reason
        }
    }

    /// The reasons the page names (tests compare against these).
    static let headphonesReason = "3D sound from two speakers is for loudspeakers. It is off while a headphone profile drives this output."
    static let virtualSpeakersReason = "3D sound from two speakers is off while Virtual Speakers renders for headphones."
    static func layoutReason(mainSpeakers: Int) -> String {
        "3D sound from two speakers needs exactly two main speakers (front left and right); this layout has \(mainSpeakers)."
    }
    static let bypassedReason = "3D sound from two speakers is off while all processing is bypassed or the reference is playing."
    static let noFrontPairReason = "3D sound from two speakers needs a front left and front right speaker in the layout."
    /// Measured mode at another rate: the responses are not resampled (no hidden SRC); the user measures again or uses
    /// the model.
    static func measurementRateReason(measured: Double, output: Double) -> String {
        "Your in-ear measurement was made at \(kilohertz(measured)) kHz and the output runs at \(kilohertz(output)) kHz. Measure again at this rate, or design from the speaker angle."
    }
    static func kilohertz(_ rate: Double) -> String {
        let k = rate / 1_000
        return k == k.rounded() ? String(format: "%.0f", k) : String(format: "%.1f", k)
    }
}

/// The engine's canceller state: the applied settings and one cached design per rate and geometry (or per in-ear
/// measurement, read from `measurementStore` on the main actor when first designed). Used only from the
/// engine's main actor (graph builds and the page's status read); the design cache keeps a strength edit, or a return to a recent rate, from redesigning.
@Observable
final class Speaker3DRuntime {
    private(set) var settings = Speaker3DSettings()
    /// Designs run so far (a cache hit runs none). Tests read it.
    @ObservationIgnored private(set) var designCount = 0
    /// Where measured mode reads its responses (tests inject a temporary folder).
    @ObservationIgnored var measurementStore = Speaker3DMeasurementStore()

    private enum Key: Equatable {
        case model(sampleRate: Double, halfAngleDegrees: Double, distanceMeters: Double)
        case measured(UUID)
    }
    @ObservationIgnored private var cache: [(key: Key, design: CrosstalkCancellerDesign)] = []
    private static let cacheLimit = 4
    /// The last measured design that failed (missing or unusable file), so a status read does not repeat the file read.
    private var measuredRefusal: (key: Key, reason: String)?

    func commit(_ settings: Speaker3DSettings, after _: PublishReceipt) { self.settings = settings }

    private func remember(_ key: Key, _ design: CrosstalkCancellerDesign) {
        designCount += 1
        cache.removeAll { $0.key == key }
        cache.insert((key, design), at: 0)
        if cache.count > Self.cacheLimit { cache.removeLast() }
    }

    /// E35 S3 part 7 (G13): reads and designs a saved measurement off the main actor (a 384 kHz file is about 300 KB of
    /// JSON and the design is heavy) and puts the result in the cache, so the graph build that follows hits it. A file
    /// that cannot be used is remembered as a refusal, as `stage` does. Control plane only; never called from a callback.
    @MainActor
    func prepareMeasured(_ reference: Speaker3DMeasurementReference) async {
        let key = Key.measured(reference.id)
        if cache.contains(where: { $0.key == key }) { return }
        let store = measurementStore
        let outcome = await Task.detached(priority: .userInitiated) { () -> Result<CrosstalkCancellerDesign, Error> in
            Result { try store.load(reference).design() }
        }.value
        switch outcome {
        case .success(let design):
            measuredRefusal = nil
            remember(key, design)
        case .failure(let error):
            let reason = (error as? CrosstalkCancellerDesign.Refusal)?.reason ?? error.localizedDescription
            measuredRefusal = (key, reason)
        }
    }

    /// Forgets a deleted measurement's design and refusal.
    func forgetMeasured(_ id: UUID) {
        cache.removeAll { $0.key == .measured(id) }
        if measuredRefusal?.key == .measured(id) { measuredRefusal = nil }
    }

    /// The CROSSTALK list for `settings` at `sampleRate` in `placement`, and the status that goes with it. nil list: the
    /// canceller is off or refused (the status says why). The design runs at strength 1 and the stage's live strength
    /// (parameter 2) is set from the settings, so a strength edit is a posted parameter.
    func stage(
        _ settings: Speaker3DSettings, sampleRate: Double, placement: Speaker3DPlacement
    ) -> (parameters: [Float]?, status: Speaker3DStatus) {
        guard settings.enabled else { return (nil, .off) }
        switch placement {
        case .stereo(let headphones) where headphones: return (nil, .refused(Speaker3DStatus.headphonesReason))
        case .virtualSpeakers: return (nil, .refused(Speaker3DStatus.virtualSpeakersReason))
        case .layout(let mains, let frontPair):
            if mains != 2 { return (nil, .refused(Speaker3DStatus.layoutReason(mainSpeakers: mains))) }
            if !frontPair { return (nil, .refused(Speaker3DStatus.noFrontPairReason)) }
        default: break
        }
        if let issue = settings.issue { return (nil, .refused(issue.errorDescription ?? "")) }
        let key: Key
        var measured: Speaker3DMeasurementReference?
        switch settings.source {
        case .model:
            key = .model(sampleRate: sampleRate, halfAngleDegrees: settings.halfAngleDegrees, distanceMeters: settings.distanceMeters)
        case .measured:
            guard let reference = settings.measurement else {
                return (nil, .refused(Speaker3DError.noMeasurement.errorDescription ?? ""))
            }
            // Named before any file is read: the measurement is never resampled to the output rate.
            guard abs(reference.sampleRate - sampleRate) < 0.5 else {
                return (nil, .refused(Speaker3DStatus.measurementRateReason(measured: reference.sampleRate, output: sampleRate)))
            }
            key = .measured(reference.id)
            measured = reference
        }
        let design: CrosstalkCancellerDesign
        if let hit = cache.first(where: { $0.key == key }) {
            design = hit.design
        } else if let refusal = measuredRefusal, refusal.key == key {
            return (nil, .refused(refusal.reason))
        } else {
            do {
                if let measured {
                    design = try measurementStore.load(measured).design()
                } else {
                    design = try CrosstalkCancellerDesign.model(
                        sampleRate: sampleRate, halfAngleDegrees: settings.halfAngleDegrees,
                        distanceMeters: settings.distanceMeters, strength: 1)
                }
            } catch {
                let reason = (error as? CrosstalkCancellerDesign.Refusal)?.reason ?? error.localizedDescription
                if measured != nil { measuredRefusal = (key, reason) }
                return (nil, .refused(reason))
            }
            remember(key, design)
        }
        var parameters = design.parameters
        parameters[2] = Float(settings.strength)
        let status = Speaker3DStatus.active(
            predictedSeparationDB: design.predictedSeparationDB,
            latencyMilliseconds: Double(design.latencyFrames) / sampleRate * 1_000, headroomDB: design.headroomDB)
        return (parameters, status)
    }
}
