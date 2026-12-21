import Foundation

/// E11 S5: the measurement library (design note 10). One folder per record under
/// `Application Support/NotchSixty/Measurements/` holding `record.json`, `ir.wav` and optionally
/// `raw.wav` (float32 mono), plus an `index.json` (schema 1). Off the audio thread only.

struct MeasurementRecord: Codable, Identifiable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var id: UUID = UUID()
    var name: String
    var notes: String = ""
    var group: String = ""
    var tags: [String] = []
    var createdAt: Date
    var sampleRate: Double
    var channel: String = ""
    var seat: String?
    var microphone: String?
    var sweep: RoomCorrectionSweepSettings?
    /// "loopback", "reference" or "none" (design note 4).
    var timingTier: String?
    var calibrationName: String?
    var quality: RoomCorrectionMeasurementQuality = RoomCorrectionMeasurementQuality()
    /// Stored with the record so overlays and A/B work without recomputing and for curve-only records.
    var response: RoomCorrectionFrequencyResponse?
    /// E17 S5 (G22): true when `response` is a dB re 1 ohm impedance (a ZMA import), false for dB SPL, nil when the record
    /// predates this field (treated as SPL, so a ZMA export refuses it).
    var responseIsImpedance: Bool?
    var hasImpulseResponse: Bool = true
    var hasRawCapture: Bool = false
    /// E38 S2 (design note 9): how the record was measured. nil (every record before E38) is worked out from
    /// `hasImpulseResponse`: a sweep when it has one, an imported curve when not.
    var method: MeasurementMethod?
    /// E38 S2: `.magnitudeOnly` records carry no impulse response and no phase. nil is `.complex` for a record with an
    /// impulse response and `.magnitudeOnly` for one without.
    var responseKind: MeasurementResponseKind?
    /// E38 S2: what a moving-mic take measured; nil for every other record.
    var movingMic: MovingMicCaptureSummary?
    /// E38 S38 (design note I16, 6): what a music take found: the confident ranges and the room-noise verdicts. nil for every
    /// other record; optional, so older readers and records decode unchanged.
    var confidence: MusicTakeConfidence?

    /// The method, with nil worked out from the stored waveforms.
    var resolvedMethod: MeasurementMethod { method ?? (hasImpulseResponse ? .sweep : .importedCurve) }

    /// True for a moving-mic average: magnitude only, with no phase or timing to analyse, align or correct with.
    var isMagnitudeOnly: Bool { responseKind == .magnitudeOnly || resolvedMethod == .movingMicrophone }

    /// The one refusal every impulse-response consumer gives for a moving-mic average (design note 9).
    static let magnitudeOnlyRefusal =
        "This moving-mic average has magnitude only: no phase or timing. Use sweeps for alignment, mixed-phase correction and decay views."
}

/// E38 S2: how a library record was measured.
enum MeasurementMethod: String, Codable, Sendable {
    case sweep
    case movingMicrophone
    case importedCurve
    /// E38 S38: measured with music or pink noise by the dual-channel FFT estimator; complex, with an impulse response.
    case music
}

/// E38 S2: whether a record has phase and timing (`.complex`) or magnitude only.
enum MeasurementResponseKind: String, Codable, Sendable {
    case complex
    case magnitudeOnly
}

/// E38 S2 (design note 9): what one moving-mic take measured, stored with its record.
struct MovingMicCaptureSummary: Codable, Equatable, Sendable {
    /// The excitation period, in frames at the record's rate.
    var periodFrames: Int
    var acceptedFrames: Int
    var rejectedFrames: Int
    /// Seconds of averaged signal (accepted frames times the period).
    var durationSeconds: Double
    /// Excitation RMS level, dBFS.
    var levelDBFS: Double
    var bandLowHz: Double
    var bandHighHz: Double
    /// The contiguous band around 1 kHz with a cell SNR of at least 10 dB.
    var usableLowHz: Double
    var usableHighHz: Double
    /// Spread of the accepted frames' in-band levels, dB.
    var frameSpreadDB: Double
    /// The user's name for the area the microphone moved through ("Sofa"); may be empty.
    var areaLabel: String
    /// Shared by the left and right takes of one pair; nil for a single-lane take.
    var pairID: UUID?
    /// E38 S3: output device and arrangement when the take was captured, so a correction source made from it can be
    /// judged stale by the E29 rule. Nil for takes saved before S3. Optional, so stored records decode unchanged.
    var captureStamp: RoomCaptureStamp? = nil
}

/// E38 S38 (design note I16, 2, 3 and 6): where a music take can be trusted, and what the room did during it.
struct MusicTakeConfidence: Codable, Equatable, Sendable {
    /// The confident frequency ranges, ascending: excitation within 40 dB of its peak, coherence at least 0.8 and SNR at
    /// least 10 dB.
    var confidentRanges: [MusicTakeRange]
    /// "Pink noise" or the file's name.
    var sourceName: String
    var durationSeconds: Double
    /// The Welch frame (and so the impulse response) length, in samples.
    var frameSize: Int
    var framesUsed: Int
    /// Bulk delay behind the played signal, samples; and the whole samples taken off the impulse response.
    var delaySamples: Double
    var removedSamples: Int
    var driftPPM: Double
    var driftCorrected: Bool
    /// "Noise during the take": incoherent output power beat the room noise for more than 2 s in some band.
    var noiseDuringTake: Bool
    var burstSeconds: Double
    /// Gain applied to the track to match the sweep's level, dB.
    var levelGainDB: Double
    /// Output device and arrangement when the take was captured (E29 staleness rule); nil when unknown.
    var captureStamp: RoomCaptureStamp? = nil

    struct MusicTakeRange: Codable, Equatable, Sendable {
        var lowHz: Double
        var highHz: Double
    }
}

enum MeasurementLibraryError: Error, Equatable, LocalizedError {
    case unsupportedSchema(found: Int, folder: String)
    case missingFile(String)
    case corruptWAV(String)
    case invalidName
    case notFound(UUID)
    case tooManyOverlays(limit: Int)
    case incompatible(String)
    case needsSampleRate(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let found, let folder): "Measurement \(folder) uses schema \(found), which this version cannot read."
        case .missingFile(let name): "Missing file \(name)."
        case .corruptWAV(let name): "\(name) is not a valid float32 WAV file."
        case .invalidName: "A measurement needs a name."
        case .notFound(let id): "No measurement \(id.uuidString) in the library."
        case .tooManyOverlays(let limit): "At most \(limit) overlays can be shown at once."
        case .incompatible(let why): why
        case .needsSampleRate(let name): "\(name) does not say what sample rate its curve was measured at; choose one."
        }
    }
}

/// Float32 mono WAV with bit-exact sample round trip.
enum MeasurementFloatWAV {
    static func encode(_ samples: [Float], sampleRate: Double) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let rate = UInt32(max(1, sampleRate.rounded()))
        let bytes = UInt32(samples.count * 4)
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(3); u16(1); u32(rate); u32(rate * 4); u16(4); u16(32)
        data.append(contentsOf: Array("data".utf8)); u32(bytes)
        for sample in samples { u32(sample.bitPattern) }
        return data
    }

    static func decode(_ data: Data, name: String) throws -> (samples: [Float], sampleRate: Double) {
        let bytes = [UInt8](data)
        func u32(_ at: Int) -> UInt32 {
            UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
        }
        func u16(_ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
        guard bytes.count >= 12, String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE" else { throw MeasurementLibraryError.corruptWAV(name) }
        var cursor = 12
        var rate: Double?
        while cursor + 8 <= bytes.count {
            let tag = String(decoding: bytes[cursor..<cursor + 4], as: UTF8.self)
            let size = Int(u32(cursor + 4))
            let body = cursor + 8
            guard body + size <= bytes.count else { throw MeasurementLibraryError.corruptWAV(name) }
            if tag == "fmt " {
                guard size >= 16, u16(body) == 3, u16(body + 2) == 1, u16(body + 14) == 32 else {
                    throw MeasurementLibraryError.corruptWAV(name)
                }
                rate = Double(u32(body + 4))
            } else if tag == "data" {
                guard let rate, size % 4 == 0 else { throw MeasurementLibraryError.corruptWAV(name) }
                let samples = (0..<size / 4).map { Float(bitPattern: u32(body + $0 * 4)) }
                return (samples, rate)
            }
            cursor = body + size + (size & 1)
        }
        throw MeasurementLibraryError.corruptWAV(name)
    }
}

struct MeasurementLibraryContents: Equatable {
    var records: [MeasurementRecord]
    /// One line per folder that was skipped.
    var errors: [String]
}

struct MeasurementLibrary: Sendable {
    static let indexSchemaVersion = 1

    private struct Index: Codable {
        var schemaVersion: Int
        var order: [UUID]
    }

    let root: URL

    init(root: URL) { self.root = root }

    static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("NotchSixty/Measurements", isDirectory: true)
    }

    private var indexURL: URL { root.appendingPathComponent("index.json") }
    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    private var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }

    /// Writes (or replaces) a record. The folder is staged and swapped in so a failure leaves the old one.
    @discardableResult
    func save(_ record: MeasurementRecord, impulseResponse: [Float]?, rawCapture: [Float]? = nil) throws -> MeasurementRecord {
        let name = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MeasurementLibraryError.invalidName }
        if record.isMagnitudeOnly, impulseResponse != nil || rawCapture != nil || record.response?.phaseRadians != nil {
            throw MeasurementLibraryError.incompatible(
                "A magnitude-only measurement cannot be saved with an impulse response, raw capture or phase.")
        }
        var stored = record
        stored.name = name
        stored.schemaVersion = MeasurementRecord.currentSchemaVersion
        stored.hasImpulseResponse = impulseResponse != nil
        stored.hasRawCapture = rawCapture != nil

        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".staging-\(stored.id.uuidString)", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try encoder.encode(stored).write(to: staging.appendingPathComponent("record.json"))
            if let impulseResponse {
                try MeasurementFloatWAV.encode(impulseResponse, sampleRate: stored.sampleRate)
                    .write(to: staging.appendingPathComponent("ir.wav"))
            }
            if let rawCapture {
                try MeasurementFloatWAV.encode(rawCapture, sampleRate: stored.sampleRate)
                    .write(to: staging.appendingPathComponent("raw.wav"))
            }
            let target = folder(stored.id)
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        var order = (try? readIndex().order) ?? []
        if !order.contains(stored.id) { order.append(stored.id) }
        try writeIndex(order)
        return stored
    }

    /// Updates metadata only (name, notes, group, tags), keeping the stored waveforms.
    func updateMetadata(id: UUID, _ change: (inout MeasurementRecord) -> Void) throws {
        var record = try loadRecord(id: id)
        change(&record)
        let name = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MeasurementLibraryError.invalidName }
        record.name = name
        try encoder.encode(record).write(to: folder(id).appendingPathComponent("record.json"), options: .atomic)
    }

    func delete(id: UUID) throws {
        let target = folder(id)
        guard FileManager.default.fileExists(atPath: target.path) else { throw MeasurementLibraryError.notFound(id) }
        try FileManager.default.removeItem(at: target)
        try writeIndex(((try? readIndex().order) ?? []).filter { $0 != id })
    }

    func loadRecord(id: UUID) throws -> MeasurementRecord {
        let url = folder(id).appendingPathComponent("record.json")
        guard let data = try? Data(contentsOf: url) else { throw MeasurementLibraryError.missingFile("record.json") }
        struct Probe: Decodable { var schemaVersion: Int }
        let found = try decoder.decode(Probe.self, from: data).schemaVersion
        guard found == MeasurementRecord.currentSchemaVersion else {
            throw MeasurementLibraryError.unsupportedSchema(found: found, folder: id.uuidString)
        }
        return try decoder.decode(MeasurementRecord.self, from: data)
    }

    func loadImpulseResponse(id: UUID) throws -> [Float] {
        try readWAV(id: id, file: "ir.wav").samples
    }

    func loadRawCapture(id: UUID) throws -> [Float] {
        try readWAV(id: id, file: "raw.wav").samples
    }

    private func readWAV(id: UUID, file: String) throws -> (samples: [Float], sampleRate: Double) {
        guard let data = try? Data(contentsOf: folder(id).appendingPathComponent(file)) else {
            throw MeasurementLibraryError.missingFile(file)
        }
        return try MeasurementFloatWAV.decode(data, name: file)
    }

    /// Records in index order. A folder that cannot be read is skipped and reported, never fatal.
    func load() throws -> MeasurementLibraryContents {
        guard FileManager.default.fileExists(atPath: root.path) else { return MeasurementLibraryContents(records: [], errors: []) }
        var order = (try? readIndex().order) ?? []
        if FileManager.default.fileExists(atPath: indexURL.path) {
            // A schema we cannot read is the one fatal case: do not overwrite what a newer build wrote.
            _ = try readIndex()
        }
        let onDisk = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in onDisk.sorted() {
            if let id = UUID(uuidString: name), !order.contains(id) { order.append(id) }
        }
        var records: [MeasurementRecord] = []
        var errors: [String] = []
        for id in order {
            guard FileManager.default.fileExists(atPath: folder(id).path) else { continue }
            do {
                let record = try loadRecord(id: id)
                if record.hasImpulseResponse {
                    guard FileManager.default.fileExists(atPath: folder(id).appendingPathComponent("ir.wav").path) else {
                        throw MeasurementLibraryError.missingFile("ir.wav")
                    }
                }
                records.append(record)
            } catch {
                errors.append("\(id.uuidString): \(error.localizedDescription)")
            }
        }
        return MeasurementLibraryContents(records: records, errors: errors)
    }

    private func readIndex() throws -> Index {
        guard let data = try? Data(contentsOf: indexURL) else { throw MeasurementLibraryError.missingFile("index.json") }
        let index = try decoder.decode(Index.self, from: data)
        guard index.schemaVersion == Self.indexSchemaVersion else {
            throw MeasurementLibraryError.unsupportedSchema(found: index.schemaVersion, folder: "index.json")
        }
        return index
    }

    private func writeIndex(_ order: [UUID]) throws {
        try encoder.encode(Index(schemaVersion: Self.indexSchemaVersion, order: order)).write(to: indexURL, options: .atomic)
    }
}

// MARK: - Overlays and A/B

/// Up to eight overlays and one reference for A/B.
struct MeasurementOverlaySet: Equatable, Sendable {
    static let limit = 8

    private(set) var overlayIDs: [UUID] = []
    private(set) var referenceID: UUID?

    mutating func add(_ id: UUID) throws {
        guard !overlayIDs.contains(id) else { return }
        guard overlayIDs.count < Self.limit else { throw MeasurementLibraryError.tooManyOverlays(limit: Self.limit) }
        overlayIDs.append(id)
    }

    mutating func remove(_ id: UUID) {
        overlayIDs.removeAll { $0 == id }
        if referenceID == id { referenceID = nil }
    }

    mutating func setReference(_ id: UUID?) { referenceID = id }
}

enum MeasurementSmoothing: String, CaseIterable, Identifiable, Sendable {
    case none = "None", octave12 = "1/12 octave", octave6 = "1/6 octave", octave3 = "1/3 octave", octave1 = "1 octave"
    var id: String { rawValue }
    /// Total window width in octaves.
    var widthOctaves: Double? {
        switch self {
        case .none: nil
        case .octave12: 1.0 / 12
        case .octave6: 1.0 / 6
        case .octave3: 1.0 / 3
        case .octave1: 1
        }
    }
}

enum MeasurementComparison {
    /// Fractional-octave smoothing of a magnitude curve, averaging power over a window centred in log frequency.
    static func smooth(_ response: RoomCorrectionFrequencyResponse, _ smoothing: MeasurementSmoothing) -> [Double] {
        guard let width = smoothing.widthOctaves, response.frequenciesHz.count > 1 else { return response.magnitudeDB }
        // E21 S15 part 3k (G116): the power-domain sliding window lives in the core.
        let count = min(response.frequenciesHz.count, response.magnitudeDB.count)
        var out = [Double](repeating: 0, count: count)
        response.frequenciesHz.withUnsafeBufferPointer { f in
            response.magnitudeDB.withUnsafeBufferPointer { db in
                out.withUnsafeMutableBufferPointer { _ = n60_measure_band_power_smooth(f.baseAddress, db.baseAddress, UInt64(count), width, $0.baseAddress) }
            }
        }
        return out
    }

    /// Magnitude of `response` at each of `frequencies`, linear in dB over log frequency, clamped at the ends.
    static func resample(_ magnitudeDB: [Double], from source: [Double], to frequencies: [Double]) -> [Double] {
        guard source.count == magnitudeDB.count, !source.isEmpty else { return [] }
        // E21 S15 part 3o (G122): the log-frequency interpolation lives in the core.
        var out = [Double](repeating: 0, count: frequencies.count)
        guard n60_measure_log_interp_clamped(
            source, magnitudeDB, UInt64(source.count), frequencies, UInt64(frequencies.count), &out) == N60_MEASURE_OK
        else { return [] }
        return out
    }

    /// `record - reference` in dB on the record's grid, after smoothing both.
    static func difference(
        _ record: RoomCorrectionFrequencyResponse, reference: RoomCorrectionFrequencyResponse, smoothing: MeasurementSmoothing
    ) -> RoomCorrectionFrequencyResponse {
        let a = smooth(record, smoothing)
        let b = resample(smooth(reference, smoothing), from: reference.frequenciesHz, to: record.frequenciesHz)
        let diff = zip(a, b).map { $0 - $1 }
        return RoomCorrectionFrequencyResponse(frequenciesHz: record.frequenciesHz, magnitudeDB: diff, phaseRadians: nil)
    }
}

// MARK: - Room Correction hand-off

extension MeasurementLibrary {
    /// "Use in Room Correction": a left and a right record become one measurement position (a copy).
    /// Both need their impulse response and response and must share the sample rate.
    func roomCorrectionAnalysis(left: MeasurementRecord, right: MeasurementRecord) throws -> RoomCorrectionMeasurementAnalysis {
        guard abs(left.sampleRate - right.sampleRate) < 0.5 else {
            throw MeasurementLibraryError.incompatible("The two measurements were taken at different sample rates.")
        }
        func channel(_ record: MeasurementRecord) throws -> RoomCorrectionChannelMeasurement {
            try record.requireImpulseResponse()
            if let reason = MusicTakeCoverage.refusal(for: record) { throw MeasurementLibraryError.incompatible(reason) }
            guard record.hasImpulseResponse, let response = record.response else {
                throw MeasurementLibraryError.incompatible("\(record.name) has no impulse response to copy.")
            }
            let raw = record.hasRawCapture ? try loadRawCapture(id: record.id) : []
            return RoomCorrectionChannelMeasurement(
                capturedAt: record.createdAt, rawCapture: raw, impulseResponse: try loadImpulseResponse(id: record.id),
                transferFunction: response, quality: record.quality)
        }
        return RoomCorrectionMeasurementAnalysis(sampleRate: left.sampleRate, left: try channel(left), right: try channel(right))
    }
}

extension MeasurementRecord {
    /// E38 S2: throws the magnitude-only refusal for a moving-mic average; every impulse-response consumer calls it first.
    func requireImpulseResponse() throws {
        if isMagnitudeOnly { throw MeasurementLibraryError.incompatible(Self.magnitudeOnlyRefusal) }
    }
}
