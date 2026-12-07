import Foundation

// E35 S3 part 4 (G5, `e35.speaker-3d`): measured mode. Two in-ear microphones (two channels of one interface, so one
// clock) record a sweep from each speaker in turn; the four speaker-to-ear impulse responses go to the core's measured
// design (`n60_xtc_design_measured`) as the canceller's plant.
//
// One time base across both speakers. The relative timing between the speakers is part of the plant: trimming each
// speaker's pass to its own onset (what the E13 BRIR capture does) breaks the canceller. Each pass is a separate
// measurement transport, so the output-to-input latency may differ between the two passes. Every pass therefore plays
// the E24 timing chirp on the front-left speaker just before its sweep (`SeparateDeviceTiming`, the same slot the
// separate-microphone room measurement uses); the left ear hears it over the same acoustic path in both passes, so the
// difference between the two chirp arrivals is the change of latency between the passes, a whole number of frames on
// one clock. The right speaker's pass is shifted by it, and then all four responses are cut from one common start.
//
// Control plane only: this file allocates and runs on the main actor or a task, never on an audio callback. Rates: any
// device rate to 384 kHz; every length is derived from the rate. Channels: two speakers, two ears. Owner decisions
// (5 Dec 2026): the design keeps its constant regularisation; nothing here models a head.

/// The four speaker-to-ear responses of one measurement, at one rate, on one time base.
struct Speaker3DMeasurement: Equatable, Sendable, Identifiable {
    var id: UUID
    var createdAt: Date
    var sampleRate: Double
    var leftSpeakerLeftEar: [Float]
    var leftSpeakerRightEar: [Float]
    var rightSpeakerLeftEar: [Float]
    var rightSpeakerRightEar: [Float]
    /// How much the second pass's latency differed from the first, in frames (shown in the review; 0 is typical).
    var passOffsetFrames: Int

    var reference: Speaker3DMeasurementReference {
        Speaker3DMeasurementReference(id: id, sampleRate: sampleRate, createdAt: createdAt)
    }

    func validate() throws {
        let lengths = [leftSpeakerLeftEar.count, leftSpeakerRightEar.count, rightSpeakerLeftEar.count, rightSpeakerRightEar.count]
        guard sampleRate.isFinite, (44_100...384_000).contains(sampleRate),
              Set(lengths).count == 1, let length = lengths.first, length > 0,
              length <= Int(N60_XTC_MAX_RESPONSE_FRAMES),
              [leftSpeakerLeftEar, leftSpeakerRightEar, rightSpeakerLeftEar, rightSpeakerRightEar]
                .allSatisfy({ $0.allSatisfy(\.isFinite) && $0.contains { $0 != 0 } })
        else { throw Speaker3DMeasurementError.unusable }
    }

    /// The canceller designed from these responses (strength 1; the stage's live strength mixes it).
    func design() throws -> CrosstalkCancellerDesign {
        try CrosstalkCancellerDesign.measured(
            sampleRate: sampleRate, leftToLeft: leftSpeakerLeftEar, leftToRight: leftSpeakerRightEar,
            rightToLeft: rightSpeakerLeftEar, rightToRight: rightSpeakerRightEar, strength: 1)
    }
}

/// What the settings store: which measurement, and its rate (so a rate mismatch is named without reading the file).
struct Speaker3DMeasurementReference: Codable, Equatable, Sendable {
    var id: UUID
    var sampleRate: Double
    var createdAt: Date
}

enum Speaker3DMeasurementError: Error, Equatable, LocalizedError {
    case invalidMicrophones
    case unusable
    case earsSwapped
    case sampleRateChanged
    case notFound

    var errorDescription: String? {
        switch self {
        case .invalidMicrophones:
            return "Choose two different channels of one audio interface, one for each ear."
        case .unusable:
            return "The in-ear measurement is empty, too long or too quiet to design from. Measure again."
        case .earsSwapped:
            return "The ear microphones look swapped: the left speaker reached the right ear first. Swap the left and right ear channels and measure again."
        case .sampleRateChanged:
            return "The output rate changed during the measurement. Cancel and measure again."
        case .notFound:
            return "The in-ear measurement is missing. Measure at your ears again, or design from the speaker angle."
        }
    }
}

/// One speaker's pass: the two ear responses from the start of the sweep (positive time only), where each direct
/// sound arrives, and where the left ear heard the front-left timing chirp.
struct Speaker3DSpeakerPass: Equatable, Sendable {
    var leftEar: [Float]
    var rightEar: [Float]
    var leftArrivalFrames: Double
    var rightArrivalFrames: Double
    /// The timing chirp's arrival at the left ear, in frames from the start of the chirp slot.
    var referenceArrivalFrames: Double
}

enum Speaker3DMeasurementAssembler {
    /// Pre-onset margin kept before the earliest arrival. The core removes its own common onset (less 1 ms) after this.
    static let preRollSeconds = 0.002
    /// Response kept after the pre-roll. The 40 ms filters cannot invert a longer room tail, and a long tail only adds
    /// noise to the plant.
    static let responseSeconds = 0.05
    /// A direct arrival this much earlier at the far ear, in both passes, means the ear channels are swapped.
    static let swapToleranceSeconds = 0.00005

    static func frames(_ seconds: Double, _ sampleRate: Double) -> Int { Int((seconds * sampleRate).rounded()) }

    /// One pass from its two ear records (left ear first) and its chirp arrival. Keeps the positive-time part of each
    /// circular response up to the later arrival plus the response length.
    static func pass(records: [MultiMicSeatRecord], referenceArrivalFrames: Double, sampleRate: Double) throws -> Speaker3DSpeakerPass {
        guard records.count == 2, sampleRate > 0, referenceArrivalFrames.isFinite else { throw Speaker3DMeasurementError.unusable }
        let keep = Int(max(records[0].directArrivalFrames, records[1].directArrivalFrames).rounded(.up))
            + frames(preRollSeconds + responseSeconds, sampleRate)
        func positive(_ record: MultiMicSeatRecord) throws -> [Float] {
            let half = record.impulseResponse.count / 2
            guard half > 0, record.directArrivalFrames.isFinite, record.directArrivalFrames >= 0 else {
                throw Speaker3DMeasurementError.unusable
            }
            return Array(record.impulseResponse[0..<min(half, keep)])
        }
        return Speaker3DSpeakerPass(
            leftEar: try positive(records[0]), rightEar: try positive(records[1]),
            leftArrivalFrames: records[0].directArrivalFrames, rightArrivalFrames: records[1].directArrivalFrames,
            referenceArrivalFrames: referenceArrivalFrames)
    }

    /// The four responses on one time base. `alignOnReference` false keeps each pass's own clock (tests show what the
    /// shared reference is for).
    static func combine(
        left: Speaker3DSpeakerPass, right: Speaker3DSpeakerPass, sampleRate: Double,
        id: UUID = UUID(), createdAt: Date = Date(), alignOnReference: Bool = true
    ) throws -> Speaker3DMeasurement {
        guard sampleRate.isFinite, sampleRate > 0 else { throw Speaker3DMeasurementError.unusable }
        let tolerance = swapToleranceSeconds * sampleRate
        if left.leftArrivalFrames > left.rightArrivalFrames + tolerance, right.rightArrivalFrames > right.leftArrivalFrames + tolerance {
            throw Speaker3DMeasurementError.earsSwapped
        }
        // Latency changes come in whole frames on one clock; rounding removes the sub-frame noise of the two arrivals.
        let offset = alignOnReference ? Int((right.referenceArrivalFrames - left.referenceArrivalFrames).rounded()) : 0
        let arrivals = [left.leftArrivalFrames, left.rightArrivalFrames,
                        right.leftArrivalFrames - Double(offset), right.rightArrivalFrames - Double(offset)]
        guard let earliest = arrivals.min(), earliest.isFinite else { throw Speaker3DMeasurementError.unusable }
        let preRoll = frames(preRollSeconds, sampleRate)
        let start = max(0, Int(earliest.rounded(.down)) - preRoll)
        let length = preRoll + frames(responseSeconds, sampleRate)
        func cut(_ response: [Float], shift: Int) -> [Float] {
            var out = [Float](repeating: 0, count: length)
            for i in 0..<length {
                let source = start + shift + i
                if source >= 0, source < response.count { out[i] = response[source] }
            }
            // The same window on all four keeps their relative timing.
            BRIRCaptureProcessor.applyWindow(&out, preRollFrames: preRoll)
            return out
        }
        let measurement = Speaker3DMeasurement(
            id: id, createdAt: createdAt, sampleRate: sampleRate,
            leftSpeakerLeftEar: cut(left.leftEar, shift: 0), leftSpeakerRightEar: cut(left.rightEar, shift: 0),
            rightSpeakerLeftEar: cut(right.leftEar, shift: offset), rightSpeakerRightEar: cut(right.rightEar, shift: offset),
            passOffsetFrames: offset)
        try measurement.validate()
        return measurement
    }
}

/// Runs one speaker's pass of the in-ear measurement through the E11 multi-microphone runner.
enum Speaker3DMeasurementCapture {
    /// The pass layout for `role`: the front-left speaker's own output carries the chirp ahead of its sweep; the right
    /// speaker's pass plays the chirp on the front-left channel and starts its sweep after the slot.
    static func layout(
        role: OutputProgramRole, pass: MultichannelSeatPass, frontLeftChannel: UInt32
    ) throws -> (pass: MultichannelSeatPass, timing: SeparateDeviceTiming, program: RoomCorrectionSweepProgram) {
        let program = pass.program
        let timing = try SeparateDeviceTiming(program: program)
        var laidOut = pass
        if role == .frontLeft {
            laidOut.outputSweepSamples = timing.outputSweep(program)
        } else {
            laidOut.program = timing.extendedProgram(program)
            laidOut.referenceProgram = timing.referenceProgram(outputChannel: frontLeftChannel)
        }
        return (laidOut, timing, program)
    }

    /// The raw ear captures of one pass (left ear first) to the pass and its quality verdict.
    static func process(
        captures: [[Float]], timing: SeparateDeviceTiming, program: RoomCorrectionSweepProgram, sampleRate: Double
    ) throws -> (pass: Speaker3DSpeakerPass, quality: BRIRPassQuality) {
        guard captures.count == 2 else { throw Speaker3DMeasurementError.unusable }
        let reference = try timing.chirpArrivals(in: captures)[0]
        let normal = captures.map { timing.removeSlot(from: $0) }
        let seats = [MultiMicSeat(id: 0, label: "Left ear"), MultiMicSeat(id: 1, label: "Right ear")]
        let layout = MultiMicPass(
            sweep: program.singleSweep, sweepStartFrame: program.leadInFrames, referenceChirp: nil, chirpStartFrame: 0)
        let records = try MeasurementCore.processMultiMic(
            captures: normal.map { Optional($0) }, seats: seats, mode: .sharedClock, pass: layout, sampleRate: sampleRate)
        let quality = BRIRPassQualityAssessor.assess(captures: normal, records: records)
        return (try Speaker3DMeasurementAssembler.pass(records: records, referenceArrivalFrames: reference, sampleRate: sampleRate), quality)
    }

    /// Captures one pass: builds the transport with `makeTransport`, records both ears and processes them.
    static func run(
        ears: MeasurementSeatPlan, timing: SeparateDeviceTiming, program: RoomCorrectionSweepProgram, sampleRate: Double,
        timeoutMarginSeconds: Double = 15, dropouts: MeasurementDropoutWatcher, makeTransport: MultiMicTransportFactory
    ) async throws -> (pass: Speaker3DSpeakerPass, quality: BRIRPassQuality) {
        guard ears.seats.count == 2, ears.mode == .sharedClock else { throw Speaker3DMeasurementError.invalidMicrophones }
        let timeout = Double(timing.extendedFrameCount(of: program)) / sampleRate + timeoutMarginSeconds
        let take = try await MultiMicMeasurementRunner.captureTake(
            plan: ears, timeoutSeconds: timeout, dropouts: dropouts, makeTransport: makeTransport)
        var result = try process(captures: take.captures, timing: timing, program: program, sampleRate: sampleRate)
        result.quality.dropoutWarning = take.dropoutWarning
        return result
    }
}

/// The saved measurements, one file each under Application Support (inside the sandbox container).
final class Speaker3DMeasurementStore: Sendable {
    private let rootURL: URL

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.rootURL = support
                .appendingPathComponent("Notch Sixty", isDirectory: true)
                .appendingPathComponent("3D Sound Measurements", isDirectory: true)
        }
    }

    private func url(for id: UUID) -> URL { rootURL.appendingPathComponent("\(id.uuidString).json") }

    @discardableResult
    func save(_ measurement: Speaker3DMeasurement) throws -> Speaker3DMeasurementReference {
        try measurement.validate()
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try JSONEncoder().encode(StoredMeasurement(measurement)).write(to: url(for: measurement.id), options: .atomic)
        return measurement.reference
    }

    /// Removes one saved measurement (a missing file is not an error).
    func delete(_ reference: Speaker3DMeasurementReference) throws {
        do { try FileManager.default.removeItem(at: url(for: reference.id)) } catch CocoaError.fileNoSuchFile {}
    }

    /// The ids of the saved measurement files.
    func savedIDs() -> [UUID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? []
        return names.compactMap { $0.hasSuffix(".json") ? UUID(uuidString: String($0.dropLast(5))) : nil }
    }

    /// Deletes every saved measurement not in `keeping` (a file no profile refers to any more). Returns how many went.
    @discardableResult
    func prune(keeping: Set<UUID>) -> Int {
        var removed = 0
        for id in savedIDs() where !keeping.contains(id) {
            if (try? FileManager.default.removeItem(at: url(for: id))) != nil { removed += 1 }
        }
        return removed
    }

    func load(_ reference: Speaker3DMeasurementReference) throws -> Speaker3DMeasurement {
        guard let data = try? Data(contentsOf: url(for: reference.id)) else { throw Speaker3DMeasurementError.notFound }
        let measurement = try JSONDecoder().decode(StoredMeasurement.self, from: data).measurement
        guard measurement.id == reference.id, measurement.sampleRate == reference.sampleRate else {
            throw Speaker3DMeasurementError.notFound
        }
        try measurement.validate()
        return measurement
    }

    /// The file format: the responses as little-endian Float32 bytes (a JSON number list would be several times larger).
    private struct StoredMeasurement: Codable {
        static let currentSchemaVersion = 1
        var schemaVersion: Int
        var id: UUID
        var createdAt: Date
        var sampleRate: Double
        var passOffsetFrames: Int
        var responses: [Data]

        init(_ m: Speaker3DMeasurement) {
            schemaVersion = Self.currentSchemaVersion
            id = m.id
            createdAt = m.createdAt
            sampleRate = m.sampleRate
            passOffsetFrames = m.passOffsetFrames
            responses = [m.leftSpeakerLeftEar, m.leftSpeakerRightEar, m.rightSpeakerLeftEar, m.rightSpeakerRightEar].map { taps in
                var data = Data(capacity: taps.count * 4)
                for t in taps { withUnsafeBytes(of: t.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
                return data
            }
        }

        var measurement: Speaker3DMeasurement {
            get throws {
                guard schemaVersion == Self.currentSchemaVersion, responses.count == 4,
                      responses.allSatisfy({ $0.count % 4 == 0 }) else { throw Speaker3DMeasurementError.unusable }
                let taps = responses.map { data -> [Float] in
                    let bytes = [UInt8](data)
                    return stride(from: 0, to: bytes.count, by: 4).map { i in
                        Float(bitPattern: UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24)
                    }
                }
                return Speaker3DMeasurement(
                    id: id, createdAt: createdAt, sampleRate: sampleRate, leftSpeakerLeftEar: taps[0],
                    leftSpeakerRightEar: taps[1], rightSpeakerLeftEar: taps[2], rightSpeakerRightEar: taps[3],
                    passOffsetFrames: passOffsetFrames)
            }
        }
    }
}
