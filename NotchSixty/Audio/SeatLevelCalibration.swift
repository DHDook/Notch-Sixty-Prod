import Foundation

// E30 S4 (`e30.everyday`): the seat level calibration. One reading of an absolutely calibrated microphone at the seat, taken
// while the setup's Level step plays its noise, ties the output's loudness to a sound pressure level. The maths is the core's
// (`n60_measure_seat_*`); this file stores the reading and says when it may be used.

/// One microphone input: a device and the channel measured on it.
struct MeasurementInputKey: Equatable, Hashable, Sendable {
    var uid: String
    var channel: Int
}

/// Where an absolute microphone calibration came from.
struct AbsoluteMicrophoneCalibration: Equatable, Sendable {
    enum Source: String, Codable, Sendable { case acousticCalibrator, calibrationFile }
    var input: MeasurementInputKey
    var source: Source
}

/// What the Level step stored for one output. Every field has a default, so a record from another version still decodes; a
/// missing confirmation or an uncalibrated microphone makes the record unusable, never wrong.
struct SeatLevelCalibration: Codable, Equatable, Sendable {
    /// The C-weighted level at the seat while the noise played.
    var splDB: Double = .nan
    /// BS.1770 loudness of the noise at the output, software volume included.
    var stimulusLUFS: Double = .nan
    /// The output device's own volume then (0 when the app does the volume and the device has none).
    var deviceVolumeDB: Double = .nan
    var microphoneUID = ""
    var microphoneName = ""
    /// Nil: the microphone was not absolutely calibrated (Q5), so the record is not used.
    var absoluteSource: AbsoluteMicrophoneCalibration.Source?
    /// Q6: "my amplifier volume stays where it is".
    var amplifierVolumeFixed = false
    var date = Date(timeIntervalSince1970: 0)

    init(
        splDB: Double, stimulusLUFS: Double, deviceVolumeDB: Double, microphoneUID: String, microphoneName: String,
        absoluteSource: AbsoluteMicrophoneCalibration.Source?, amplifierVolumeFixed: Bool, date: Date
    ) {
        self.splDB = splDB
        self.stimulusLUFS = stimulusLUFS
        self.deviceVolumeDB = deviceVolumeDB
        self.microphoneUID = microphoneUID
        self.microphoneName = microphoneName
        self.absoluteSource = absoluteSource
        self.amplifierVolumeFixed = amplifierVolumeFixed
        self.date = date
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        splDB = try c.decodeIfPresent(Double.self, forKey: .splDB) ?? .nan
        stimulusLUFS = try c.decodeIfPresent(Double.self, forKey: .stimulusLUFS) ?? .nan
        deviceVolumeDB = try c.decodeIfPresent(Double.self, forKey: .deviceVolumeDB) ?? .nan
        microphoneUID = try c.decodeIfPresent(String.self, forKey: .microphoneUID) ?? ""
        microphoneName = try c.decodeIfPresent(String.self, forKey: .microphoneName) ?? ""
        absoluteSource = try c.decodeIfPresent(String.self, forKey: .absoluteSource)
            .flatMap(AbsoluteMicrophoneCalibration.Source.init(rawValue:))
        amplifierVolumeFixed = try c.decodeIfPresent(Bool.self, forKey: .amplifierVolumeFixed) ?? false
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date(timeIntervalSince1970: 0)
    }

    /// The core's K (seat level = K + output LUFS + device volume), nil when the reading is outside what it accepts.
    var offsetDB: Double? {
        var offset = 0.0
        return n60_measure_seat_calibration_offset(splDB, stimulusLUFS, deviceVolumeDB, &offset) == N60_MEASURE_OK ? offset : nil
    }

    /// K when the record may be used: absolute microphone calibration, fixed amplifier volume, plausible reading.
    var usableOffsetDB: Double? { absoluteSource != nil && amplifierVolumeFixed ? offsetDB : nil }
}

/// Per-output storage of the seat level calibration.
@MainActor
protocol SeatLevelPersisting: AnyObject {
    func seatLevelCalibrations() -> [String: SeatLevelCalibration]
    func storeSeatLevelCalibrations(_ byOutputUID: [String: SeatLevelCalibration])
}

/// The production volume store also keeps the seat levels: both are keyed by output UID in the same defaults.
extension UserDefaultsMasterVolumeStore: SeatLevelPersisting {
    static let seatLevelKey = "audio.seatLevel.calibrationByOutputUID"

    func seatLevelCalibrations() -> [String: SeatLevelCalibration] {
        let stored = defaults.dictionary(forKey: Self.seatLevelKey) as? [String: Data] ?? [:]
        return stored.compactMapValues { try? JSONDecoder().decode(SeatLevelCalibration.self, from: $0) }
    }

    func storeSeatLevelCalibrations(_ byOutputUID: [String: SeatLevelCalibration]) {
        defaults.set(byOutputUID.compactMapValues { try? JSONEncoder().encode($0) }, forKey: Self.seatLevelKey)
    }
}

/// The engine's seat level state: the stored calibrations and the selected output's own volume. Main actor only; the render
/// path never reads it.
@MainActor
@Observable
final class SeatLevelState {
    /// `e30.everyday`; tests switch it directly. Off: no calibration is used and nothing is shown.
    var isEnabled = FeatureFlags().isEnabled(.everyday)
    private(set) var calibrations: [String: SeatLevelCalibration] = [:]
    /// The device volume last read and the output it belongs to; nil dB when the device does not say.
    private(set) var deviceVolume: (outputUID: String, dB: Double?)?
    @ObservationIgnored private var store: SeatLevelPersisting?
    /// The [33] value the last `refreshSeatLevelContour` left playing, and the kind of graph it was for (the two differ).
    /// Nil after a failed publish: what plays is unknown, so the next refresh always publishes.
    @ObservationIgnored var published: Target? = Target(levelDB: nil, wide: false)
    /// The value the retries are for; a new one starts a new budget.
    @ObservationIgnored var retryTarget: Target?
    @ObservationIgnored var retry: Task<Void, Never>?
    @ObservationIgnored var retriesLeft = SeatLevelState.maximumRetries
    /// The error shown when the tries ran out. The next publish that works clears it if it is still the one on screen.
    @ObservationIgnored var reportedFailure: String?
    static let maximumRetries = 5

    struct Target: Equatable {
        var levelDB: Double?
        /// E30 S5: the volume after the graph that the System Volume contour follows.
        var laterVolumeDB: Double?
        var wide: Bool
    }

    /// Loads the stored records once.
    func connect(_ store: SeatLevelPersisting) {
        guard self.store == nil else { return }
        self.store = store
        calibrations = store.seatLevelCalibrations()
    }

    func setCalibration(_ calibration: SeatLevelCalibration?, outputUID: String) {
        calibrations[outputUID] = calibration
        store?.storeSeatLevelCalibrations(calibrations)
    }

    func setDeviceVolume(_ dB: Double?, outputUID: String) {
        guard deviceVolume?.outputUID != outputUID || deviceVolume?.dB != dB else { return }
        deviceVolume = (outputUID, dB)
    }
}

extension LoudnessLevelSource {
    /// What the Dynamics picker lists.
    static func offered(calibrated: Bool) -> [LoudnessLevelSource] { calibrated ? allCases : [.systemVolume, .integrated] }
}
