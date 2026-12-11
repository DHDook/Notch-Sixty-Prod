import Foundation

// E13 S2: bring-your-own headphone responses, the extended PEQ fitter, Equalizer APO preset import and the
// one-click "Fit and apply" session. Control plane only: nothing here runs on an audio thread. The fitter uses the
// production biquad design (`HeadphoneEQResponsePreview`), so the predicted response is the response the HEADPHONE
// stage renders. References: RBJ Audio EQ Cookbook (biquad shelves and peaks, via `N60BiquadDesign`).

// MARK: - Stored response

struct HeadphoneResponseCurve: Codable, Equatable, Sendable {
    var frequenciesHz: [Double]
    var db: [Double]

    var isValid: Bool {
        guard frequenciesHz.count == db.count, frequenciesHz.count >= 2, frequenciesHz.count <= 4_096 else { return false }
        var previous = 0.0
        for (f, v) in zip(frequenciesHz, db) {
            guard f.isFinite, v.isFinite, f > previous else { return false }
            previous = f
        }
        return true
    }
}

enum HeadphoneResponseError: Error, Equatable, LocalizedError {
    case invalid(String)
    case pairingFailed
    case tooMany

    var errorDescription: String? {
        switch self {
        case .invalid(let why): "Invalid headphone response: \(why)"
        case .pairingFailed:
            "Two files need names that differ only by a trailing L or R (or left or right); choose one file for both ears."
        case .tooMany: "The headphone response library holds at most 256 responses."
        }
    }
}

/// A user's own headphone response, stored independent of sample rate. Local data only.
struct HeadphoneResponseRecord: Codable, Equatable, Sendable, Identifiable {
    static let schemaVersion = 1
    static let defaultAttribution = "User-supplied file"
    static let defaultLicence = "Local use"
    /// 1/24-octave fitting grid, 20 Hz upward, at most 240 points.
    static let gridPointsPerOctave = 24.0

    var schema = HeadphoneResponseRecord.schemaVersion
    var id: UUID
    var name: String
    var left: HeadphoneResponseCurve
    var right: HeadphoneResponseCurve
    var sourceName: String
    var attribution: String?
    var licence: String?
    var importDate: String

    init(id: UUID = UUID(), name: String, left: HeadphoneResponseCurve, right: HeadphoneResponseCurve,
         sourceName: String? = nil, attribution: String? = nil, licence: String? = nil, importDate: Date = Date()) {
        self.id = id; self.name = name; self.left = left; self.right = right
        self.sourceName = sourceName ?? name; self.attribution = attribution; self.licence = licence
        self.importDate = ISO8601DateFormatter().string(from: importDate)
    }

    func validate() throws {
        guard schema == Self.schemaVersion else { throw HeadphoneResponseError.invalid("schema \(schema) is not supported") }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw HeadphoneResponseError.invalid("name is empty") }
        guard left.isValid, right.isValid else { throw HeadphoneResponseError.invalid("a curve is not finite and increasing") }
    }

    /// Builds a record from one file (both ears) or two named L/R files.
    static func make(from curves: [ImportedCurve], name: String? = nil, attribution: String? = nil) throws -> Self {
        guard let pair = FrequencyResponseImporter.stereo(curves) else { throw HeadphoneResponseError.pairingFailed }
        func curve(_ c: ImportedCurve) -> HeadphoneResponseCurve {
            let r = FrequencyResponseImporter.reduced(frequenciesHz: c.frequenciesHz, db: c.db)
            return HeadphoneResponseCurve(frequenciesHz: r.frequenciesHz, db: r.db)
        }
        let base = FrequencyResponseImporter.pairKey(pair.left.sourceName).map { _ in
            (pair.left.sourceName as NSString).deletingPathExtension
        } ?? pair.left.sourceName
        let record = HeadphoneResponseRecord(
            name: name ?? (curves.count == 2 ? trimmedPairName(base) : base),
            left: curve(pair.left), right: curve(pair.right), sourceName: pair.left.sourceName, attribution: attribution)
        try record.validate()
        return record
    }

    private static func trimmedPairName(_ stem: String) -> String {
        guard let key = FrequencyResponseImporter.pairKey(stem) else { return stem }
        // `pairKey` lower-cases; trim the same trailing token from the original spelling.
        let lowerStem = stem.lowercased()
        for suffix in ["left", "right", "l", "r"] where lowerStem.hasSuffix(suffix) {
            return String(stem.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " _-.("))
        }
        return key.base
    }

    /// The fitting grid for a rate: 1/24 octave from 20 Hz to min(20 kHz, 0.45 fs).
    static func fittingGrid(sampleRate: Double) -> [Double] {
        RoutingResponseCore.octaveGrid(sampleRate: sampleRate, perOctave: gridPointsPerOctave)
    }

    /// Resamples the response and a target (nil means flat) onto the fitting grid. The common level of both ears
    /// is removed (mean over 250 Hz to 2.5 kHz) so the evidence stays within the measurement limits; the
    /// left/right difference is kept.
    func measurement(target: RoomCorrectionTargetCurve?, sampleRate: Double) throws -> HeadphoneModelMeasurement {
        try validate()
        let grid = Self.fittingGrid(sampleRate: sampleRate)
        func resample(_ c: HeadphoneResponseCurve) -> [Double] {
            grid.map { FrequencyResponseImporter.interpolate(c.frequenciesHz, c.db, at: $0) }
        }
        let l = resample(left), r = resample(right)
        // The level, the band mean of both ears, and its removal are the core's (E21 S15 part 3h, G112).
        let level = n60_measure_band_mean_db(grid, l, r, UInt64(grid.count), 250, 2_500)
        var levelledLeft = [Double](repeating: 0, count: grid.count)
        var levelledRight = [Double](repeating: 0, count: grid.count)
        _ = n60_measure_sum_db(l, nil, 0, level, UInt64(grid.count), &levelledLeft)
        _ = n60_measure_sum_db(r, nil, 0, level, UInt64(grid.count), &levelledRight)
        var t = [Double](repeating: 0, count: grid.count)
        if let target, target.points.count >= 2 {
            let tf = target.points.map(\.frequencyHz), tv = target.points.map(\.gainDB)
            t = grid.map { FrequencyResponseImporter.interpolate(tf, tv, at: $0) }
        }
        let points = grid.indices.map {
            HeadphoneModelFrequencyPoint(frequencyHz: grid[$0], leftMagnitudeDB: levelledLeft[$0],
                                         rightMagnitudeDB: levelledRight[$0], targetMagnitudeDB: t[$0])
        }
        func nonBlank(_ s: String?, _ fallback: String) -> String {
            guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
            return s
        }
        let measurement = HeadphoneModelMeasurement(
            schemaVersion: 1, id: id, headphoneModel: name, sourceName: sourceName,
            sourceAttribution: nonBlank(attribution, Self.defaultAttribution),
            sourceLicense: nonBlank(licence, Self.defaultLicence), acquisitionNotes: "", points: points)
        try measurement.validate(sampleRate: sampleRate)
        return measurement
    }
}

/// `Application Support/NotchSixty/HeadphoneResponses/<uuid>.json`. Off the audio thread only.
struct HeadphoneResponseStore: Sendable {
    let directory: URL
    static let maximumRecords = 256
    static let maximumBytes = 512 * 1_024

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.directory = base.appendingPathComponent("NotchSixty/HeadphoneResponses", isDirectory: true)
        }
    }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }

    func save(_ record: HeadphoneResponseRecord) throws {
        try record.validate()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = (try? fm.contentsOfDirectory(atPath: directory.path))?.filter { $0.hasSuffix(".json") } ?? []
        if existing.count >= Self.maximumRecords, !existing.contains("\(record.id.uuidString).json") {
            throw HeadphoneResponseError.tooMany
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        guard data.count <= Self.maximumBytes else { throw HeadphoneResponseError.invalid("record is too large") }
        try data.write(to: url(record.id), options: .atomic)
    }

    func delete(_ id: UUID) throws { try FileManager.default.removeItem(at: url(id)) }

    /// Valid records sorted by name; files that cannot be read are reported and skipped.
    func loadAll() -> (records: [HeadphoneResponseRecord], skipped: [String]) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return ([], []) }
        var records: [HeadphoneResponseRecord] = [], skipped: [String] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let file = directory.appendingPathComponent(name)
            do {
                let data = try Data(contentsOf: file)
                guard data.count <= Self.maximumBytes else { throw HeadphoneResponseError.invalid("file is too large") }
                let record = try JSONDecoder().decode(HeadphoneResponseRecord.self, from: data)
                try record.validate()
                records.append(record)
            } catch { skipped.append(name) }
        }
        return (records.sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }, skipped)
    }
}

// MARK: - Fitter

struct HeadphoneAutoFitOptions: Equatable, Sendable {
    /// 1 to 16; the default is 10 per ear.
    var maximumBandsPerEar = 10
    /// The fit uses 20 Hz up to this frequency (10 kHz default, up to 16 kHz); zero weight above.
    var fitUpperHz = 10_000.0
}

struct HeadphoneAutoFitResult: Sendable {
    var headphoneModel: String
    var proposal: HeadphoneCorrectionProposal
    var leftRMSEBeforeDB: Double
    var rightRMSEBeforeDB: Double
    var leftRMSEAfterDB: Double
    var rightRMSEAfterDB: Double
    var worstFrequencyRegressionDB: Double
    /// Conservative required headroom rounded up to 0.5 dB.
    var recommendedHeadroomDB: Double
    var warnings: [String]
}

enum HeadphoneAutoFitter {
    // The candidate Q ladder (0.5, 1, 2), the refinement ladder, the 105 Hz and 10 kHz shelves at Q 0.7 and the 0.25 dB
    // gain step live in the core fit (`n60_eq_fit_peq`). These limits are the shell's policy, passed in.
    static let minimumGainDB = -12.0
    static let maximumBoostDB = 6.0
    static let maximumBoostAbove10kHzDB = 3.0
    static let refinementSweeps = 3

    private static func bandID(ear: Int, index: Int) -> UUID {
        UUID(uuid: (0x4E, 0x31, 0x33, 0x53, 0x32, UInt8(ear), UInt8(index >> 8), UInt8(index & 0xFF),
                    0, 0, 0, 0, 0, 0, 0, 1))
    }

    static func fit(measurement: HeadphoneModelMeasurement, sampleRate: Double,
                    options: HeadphoneAutoFitOptions = .init()) throws -> HeadphoneAutoFitResult {
        try measurement.validate(sampleRate: sampleRate)
        guard (1 ... 16).contains(options.maximumBandsPerEar), (1_000.0 ... 16_000.0).contains(options.fitUpperHz) else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
        let freqs = measurement.points.map(\.frequencyHz)
        let target = measurement.points.map(\.targetMagnitudeDB)
        let left = try fitEar(ear: 0, freqs: freqs, response: measurement.points.map(\.leftMagnitudeDB),
                              target: target, sampleRate: sampleRate, options: options)
        let right = try fitEar(ear: 1, freqs: freqs, response: measurement.points.map(\.rightMagnitudeDB),
                               target: target, sampleRate: sampleRate, options: options)
        let proposal = HeadphoneCorrectionProposal(
            schemaVersion: 1, headphoneModel: measurement.headphoneModel, sourceName: measurement.sourceName,
            sourceAttribution: measurement.sourceAttribution, sourceLicense: measurement.sourceLicense,
            referenceSampleRate: sampleRate, leftBands: left.bands, rightBands: right.bands)
        try proposal.validate(sampleRate: sampleRate)
        var draft = HeadphoneDeviceProfileConfiguration()
        draft.left.eqBands = left.bands
        draft.right.eqBands = right.bands
        let headroom = roundedUpHeadroom(draft.conservativeRequiredHeadroomDB)
        let worst = max(left.worst, right.worst)
        var warnings: [String] = []
        if worst > 2 {
            warnings.append("At least one measured frequency would regress by over 2 dB; review the bands.")
        }
        if headroom > 6 {
            warnings.append("The boosts need \(headroom) dB of digital attenuation, so playback will be quieter.")
        }
        if left.after >= left.before || right.after >= right.before {
            warnings.append("At least one ear received no modelled improvement.")
        }
        warnings.append("A response fit is not an individual ear calibration. Check seal, coupling and safe listening levels.")
        return HeadphoneAutoFitResult(
            headphoneModel: measurement.headphoneModel, proposal: proposal,
            leftRMSEBeforeDB: left.before, rightRMSEBeforeDB: right.before,
            leftRMSEAfterDB: left.after, rightRMSEAfterDB: right.after,
            worstFrequencyRegressionDB: worst, recommendedHeadroomDB: headroom, warnings: warnings)
    }

    static func roundedUpHeadroom(_ requiredDB: Double) -> Double {
        max(0, (requiredDB * 2 - 1e-9).rounded(.up) / 2)
    }

    /// Magnitude of one band in dB from the RBJ cookbook coefficients in double precision, which is what the
    /// HEADPHONE stage designs and runs (`designBiquad` in the core). E21 S15 part 3g (G107): evaluated by the core
    /// (`n60_eq_bands_response`, STRICT); nil when the band or the frequency is outside (0, fs / 2) or the design fails.
    static func bandMagnitudeDB(_ band: HeadphoneCorrectionEQBand, frequencyHz hz: Double, sampleRate: Double) -> Double? {
        var enabled = band
        enabled.enabled = true
        return RoutingResponseCore.bandsDB([RoutingResponseCore.band(enabled)], sampleRate: sampleRate,
                                           frequencies: [hz], options: N60_EQ_BANDS_STRICT)?.first
    }

    private struct EarFit {
        var bands: [HeadphoneCorrectionEQBand]
        var before: Double, after: Double, worst: Double
    }

    /// The fit options for `n60_eq_fit_peq`: target aligned over 250 Hz to 2.5 kHz, peaks and shelves, three
    /// refinement sweeps, in double (the stage's own design).
    static func coreOptions(_ options: HeadphoneAutoFitOptions, sampleRate: Double) -> n60_eq_fit_options {
        var o = n60_eq_fit_options()
        o.flags = N60_EQ_FIT_ALIGN_TARGET | N60_EQ_FIT_SHELVES
        o.maxBands = UInt32(options.maximumBandsPerEar)
        o.refinementSweeps = UInt32(refinementSweeps)
        o.fitUpperHz = options.fitUpperHz
        o.candidateTopHz = min(20_000.0, sampleRate * 0.45)
        o.improvementDb = 0.02
        o.minGainDb = minimumGainDB
        o.maxBoostDb = maximumBoostDB
        o.maxBoostHighDb = maximumBoostAbove10kHzDB
        o.highBoostAboveHz = 10_000
        return o
    }

    /// E21 S15 part 3g (G107): the greedy fit and its coordinate refinement run in the core (`n60_eq_fit_peq`; the
    /// rule is documented there). This names the bands and sorts them by frequency.
    private static func fitEar(ear: Int, freqs: [Double], response: [Double], target: [Double],
                               sampleRate: Double, options: HeadphoneAutoFitOptions) throws -> EarFit {
        guard let result = RoutingResponseCore.fitPEQ(
            frequencies: freqs, response: response, target: target, sampleRate: sampleRate,
            options: coreOptions(options, sampleRate: sampleRate)) else { throw OptionalAcousticResearchError.invalidEvidence }
        let bands = RoutingResponseCore.bands(of: result).enumerated().map {
            RoutingResponseCore.headphoneBand($0.element, id: bandID(ear: ear, index: $0.offset))
        }
        let sorted = bands.sorted { ($0.frequencyHz, $0.id.uuidString) < ($1.frequencyHz, $1.id.uuidString) }
        return EarFit(bands: sorted, before: result.rmseBeforeDb, after: result.rmseAfterDb,
                      worst: result.worstRegressionDb)
    }
}

// MARK: - Equalizer APO preset

struct EqualizerAPOPreset: Equatable, Sendable {
    var preampDB: Double?
    var bands: [HeadphoneCorrectionEQBand]
    var issues: [String]
}

enum EqualizerAPOImportError: Error, Equatable, LocalizedError {
    case tooLarge
    case noFilters
    case tooManyFilters(Int)

    var errorDescription: String? {
        switch self {
        case .tooLarge: "The preset is larger than 64 KB."
        case .noFilters: "No usable peak or shelf filters were found."
        case .tooManyFilters(let n): "The preset has \(n) filters; the headphone profile holds \(N60_HEADPHONE_MAX_EQ_SECTIONS) per ear."
        }
    }
}

/// Reads the public Equalizer APO `ParametricEQ.txt` lines: `Preamp: -6 dB` and
/// `Filter 1: ON PK Fc 105 Hz Gain -2.5 dB Q 0.7` (PK; LS or LSC; HS or HSC). Other filter types and filters
/// marked OFF are skipped and reported.
enum EqualizerAPOPresetImporter {
    static func parse(_ data: Data) throws -> EqualizerAPOPreset {
        guard data.count <= 64 * 1_024 else { throw EqualizerAPOImportError.tooLarge }
        return try parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ text: String) throws -> EqualizerAPOPreset {
        var preamp: Double?
        var bands: [HeadphoneCorrectionEQBand] = []
        var issues: [String] = []
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        for (number, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            let tokens = lower.replacingOccurrences(of: ":", with: " ").replacingOccurrences(of: ",", with: ".")
                .split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let head = tokens.first else { continue }
            if head == "preamp" {
                preamp = tokens.dropFirst().compactMap(Double.init).first
                continue
            }
            guard head == "filter" else { continue }
            if tokens.contains("off") { issues.append("line \(number + 1): filter is off, skipped"); continue }
            func value(after key: String) -> Double? {
                guard let i = tokens.firstIndex(of: key), i + 1 < tokens.count else { return nil }
                return Double(tokens[i + 1])
            }
            let type: HeadphoneCorrectionFilterType?
            if tokens.contains(where: { ["pk", "peq", "peak"].contains($0) }) { type = .peaking }
            else if tokens.contains(where: { ["ls", "lsc"].contains($0) }) { type = .lowShelf }
            else if tokens.contains(where: { ["hs", "hsc"].contains($0) }) { type = .highShelf }
            else { type = nil }
            guard let type, let fc = value(after: "fc"), let gain = value(after: "gain") else {
                issues.append("line \(number + 1): unsupported filter, skipped"); continue
            }
            guard let q = value(after: "q") ?? (type == .peaking ? nil : 0.707) else {
                issues.append("line \(number + 1): peak filter without Q, skipped"); continue
            }
            let clampedQ = min(12.0, max(0.2, q))
            if clampedQ != q { issues.append("line \(number + 1): Q \(q) limited to \(clampedQ)") }
            bands.append(HeadphoneCorrectionEQBand(enabled: true, type: type, frequencyHz: fc, gainDB: gain, q: clampedQ))
        }
        guard !bands.isEmpty else { throw EqualizerAPOImportError.noFilters }
        guard bands.count <= Int(N60_HEADPHONE_MAX_EQ_SECTIONS) else { throw EqualizerAPOImportError.tooManyFilters(bands.count) }
        return EqualizerAPOPreset(preampDB: preamp, bands: bands, issues: issues)
    }

    /// A proposal staging the same filters on both ears (fresh band IDs per ear).
    static func proposal(from preset: EqualizerAPOPreset, name: String, sampleRate: Double) throws -> HeadphoneCorrectionProposal {
        func fresh() -> [HeadphoneCorrectionEQBand] {
            preset.bands.map { var b = $0; b.id = UUID(); return b }
        }
        let proposal = HeadphoneCorrectionProposal(
            schemaVersion: 1, headphoneModel: name, sourceName: name,
            sourceAttribution: HeadphoneResponseRecord.defaultAttribution,
            sourceLicense: HeadphoneResponseRecord.defaultLicence,
            referenceSampleRate: sampleRate, leftBands: fresh(), rightBands: fresh())
        try proposal.validate(sampleRate: sampleRate)
        return proposal
    }
}

// MARK: - One click

extension HeadphoneDeviceProfileConfiguration {
    /// The profile with a fit applied: bands on both ears, headroom set to the conservative requirement rounded
    /// up to 0.5 dB, the target recorded, and the profile enabled. Throws if the result does not validate.
    func applyingFit(left leftBands: [HeadphoneCorrectionEQBand], right rightBands: [HeadphoneCorrectionEQBand],
                     targetID: UUID?, targetName: String?, sampleRate: Double) throws -> Self {
        var next = self
        next.left.eqBands = leftBands
        next.right.eqBands = rightBands
        let required = next.conservativeRequiredHeadroomDB
        guard required.isFinite, required <= 30 else {
            throw HeadphoneDeviceProfileError.insufficientHeadroom(requiredDB: required, configuredDB: headroomAttenuationDB)
        }
        next.headroomAttenuationDB = HeadphoneAutoFitter.roundedUpHeadroom(required)
        next.targetCurve = .custom
        next.fittedTargetID = targetID
        next.fittedTargetName = targetName
        next.enabled = true
        try next.validateStructure(sampleRate: sampleRate)
        return next
    }
}

/// Holds one level of Undo for "Fit and apply".
struct HeadphoneOneClickSession: Equatable, Sendable {
    private(set) var previous: HeadphoneDeviceProfileConfiguration?
    var canUndo: Bool { previous != nil }

    mutating func apply(_ result: HeadphoneAutoFitResult, to profile: HeadphoneDeviceProfileConfiguration,
                        targetID: UUID?, targetName: String?, sampleRate: Double) throws
        -> HeadphoneDeviceProfileConfiguration {
        let next = try profile.applyingFit(left: result.proposal.leftBands, right: result.proposal.rightBands,
                                           targetID: targetID, targetName: targetName, sampleRate: sampleRate)
        previous = profile
        return next
    }

    mutating func apply(preset proposal: HeadphoneCorrectionProposal, to profile: HeadphoneDeviceProfileConfiguration,
                        sampleRate: Double) throws -> HeadphoneDeviceProfileConfiguration {
        let next = try profile.applyingFit(left: proposal.leftBands, right: proposal.rightBands,
                                           targetID: nil, targetName: nil, sampleRate: sampleRate)
        previous = profile
        return next
    }

    /// The profile from before the last apply, exactly; one level only.
    mutating func undo() -> HeadphoneDeviceProfileConfiguration? {
        defer { previous = nil }
        return previous
    }
}
