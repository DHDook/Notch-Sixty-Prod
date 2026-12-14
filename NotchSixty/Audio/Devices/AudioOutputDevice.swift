import CoreAudio

struct AudioSampleRateRange: Equatable, Hashable, Sendable {
    let minimum: Double
    let maximum: Double

    init(minimum: Double, maximum: Double) {
        self.minimum = Swift.min(minimum, maximum)
        self.maximum = Swift.max(minimum, maximum)
    }

    func contains(_ sampleRate: Double) -> Bool {
        sampleRate >= minimum && sampleRate <= maximum
    }
}

struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    typealias ID = String

    let deviceID: AudioDeviceID
    let uid: String
    let name: String
    let nominalSampleRate: Double
    let availableSampleRateRanges: [AudioSampleRateRange]
    let outputChannelCount: UInt32
    /// E15 S6: how the device is connected (`kAudioDevicePropertyTransportType`); `.unknown` where it cannot be read.
    let transport: OutputTransportKind
    /// E17 S4: the output streams' physical formats when the device was listed (empty where unreadable).
    let physicalFormats: [OutputStreamFormat]
    /// E39 S2: `kAudioDevicePropertyClockDomain` as listed. 0 means unknown or "no shared domain"; two devices share a
    /// clock only when both report the same non-zero value (design note 3).
    let clockDomain: UInt32

    init(
        deviceID: AudioDeviceID,
        uid: String,
        name: String,
        nominalSampleRate: Double,
        availableSampleRateRanges: [AudioSampleRateRange],
        outputChannelCount: UInt32 = 2,
        transport: OutputTransportKind = .unknown,
        physicalFormats: [OutputStreamFormat] = [],
        clockDomain: UInt32 = 0
    ) {
        self.clockDomain = clockDomain
        self.transport = transport
        self.physicalFormats = physicalFormats
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.nominalSampleRate = nominalSampleRate
        self.availableSampleRateRanges = availableSampleRateRanges
        self.outputChannelCount = outputChannelCount
    }

    var id: String { uid }

    func supports(sampleRate: Double) -> Bool {
        availableSampleRateRanges.contains { $0.contains(sampleRate) }
    }
}

struct AudioInputDevice: Identifiable, Equatable, Sendable {
    typealias ID = String

    let deviceID: AudioDeviceID
    let uid: String
    let name: String
    let nominalSampleRate: Double
    let availableSampleRateRanges: [AudioSampleRateRange]
    /// Input channels the device exposes; nil when unknown (readiness then does not check the channel).
    var inputChannelCount: Int? = nil

    var id: String { uid }

    func supports(sampleRate: Double) -> Bool {
        availableSampleRateRanges.contains { $0.contains(sampleRate) }
    }
}

// MARK: - Room Correction Calibration Session

enum RoomCorrectionCalibrationState: String, Codable, Equatable, Sendable {
    case idle
    case requestingPermission
    case enumeratingInputs
    case ready
    case arming
    case measuring
    case analyzing
    case reviewing
    case designing
    case deploying
    case failed
}

enum RoomCorrectionCalibrationSessionError: Error, Equatable, LocalizedError {
    case invalidTransition(from: RoomCorrectionCalibrationState, to: RoomCorrectionCalibrationState)
    case invalidSampleRate(Double)
    case unsupportedSampleRate(sampleRate: Double, outputName: String, inputName: String)

    var errorDescription: String? {
        switch self {
        case .invalidTransition(let from, let to):
            return "Room correction calibration cannot transition from \(from.rawValue) to \(to.rawValue)."
        case .invalidSampleRate(let sampleRate):
            return "Room correction calibration sample rate \(sampleRate) Hz is invalid."
        case .unsupportedSampleRate(let sampleRate, let outputName, let inputName):
            return "Room correction calibration requires both \(outputName) and \(inputName) to support \(sampleRate) Hz without sample-rate conversion."
        }
    }
}

struct RoomCorrectionCalibrationStateMachine: Sendable {
    private(set) var state: RoomCorrectionCalibrationState = .idle

    mutating func transition(to next: RoomCorrectionCalibrationState) throws {
        guard Self.canTransition(from: state, to: next) else {
            throw RoomCorrectionCalibrationSessionError.invalidTransition(from: state, to: next)
        }
        state = next
    }

    mutating func cancelToIdle() {
        state = .idle
    }

    mutating func fail() {
        state = .failed
    }

    static func canTransition(
        from: RoomCorrectionCalibrationState,
        to: RoomCorrectionCalibrationState
    ) -> Bool {
        if to == .failed {
            return from != .idle && from != .failed
        }
        switch (from, to) {
        case (.idle, .requestingPermission),
             (.idle, .enumeratingInputs),
             (.idle, .ready),
             (.requestingPermission, .enumeratingInputs),
             (.requestingPermission, .ready),
             (.enumeratingInputs, .ready),
             (.ready, .arming),
             (.ready, .designing),
             (.arming, .measuring),
             (.measuring, .analyzing),
             (.analyzing, .reviewing),
             (.reviewing, .arming),
             (.reviewing, .designing),
             (.designing, .reviewing),
             (.designing, .deploying),
             (.deploying, .reviewing),
             (.failed, .idle):
            return true
        default:
            return false
        }
    }
}

enum RoomCorrectionCalibrationTopology: Equatable, Sendable {
    case direct(deviceID: AudioDeviceID)
    case privateAggregate(
        outputDeviceID: AudioDeviceID,
        inputDeviceID: AudioDeviceID,
        driftCompensateInput: Bool
    )
}

enum RoomCorrectionCalibrationTopologyPlanner {
    static func topology(
        output: AudioOutputDevice,
        input: AudioInputDevice
    ) -> RoomCorrectionCalibrationTopology {
        if output.deviceID == input.deviceID {
            return .direct(deviceID: output.deviceID)
        }
        return .privateAggregate(
            outputDeviceID: output.deviceID,
            inputDeviceID: input.deviceID,
            driftCompensateInput: true
        )
    }

    static func validatedTopology(
        output: AudioOutputDevice,
        input: AudioInputDevice,
        sampleRate: Double
    ) throws -> RoomCorrectionCalibrationTopology {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw RoomCorrectionCalibrationSessionError.invalidSampleRate(sampleRate)
        }
        guard output.supports(sampleRate: sampleRate), input.supports(sampleRate: sampleRate) else {
            throw RoomCorrectionCalibrationSessionError.unsupportedSampleRate(
                sampleRate: sampleRate,
                outputName: output.name,
                inputName: input.name
            )
        }
        return topology(output: output, input: input)
    }
}
