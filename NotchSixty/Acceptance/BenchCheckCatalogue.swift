import Foundation

// MARK: - E22 S0a: the bench check catalogue

/// Hardware classes of `docs/epics/E22.md` (design note 4).
enum BenchHardwareClass: String, Codable, CaseIterable, Sendable {
    case k0 = "K0", k1 = "K1", k2 = "K2", k3 = "K3", k4 = "K4"
    case k5 = "K5", k6 = "K6", k7 = "K7", k8 = "K8", k9 = "K9"
}

/// How a check is judged. The default limits are the table in E22 design note 2; a source number always wins.
enum BenchEvidenceType: String, Codable, CaseIterable, Sendable {
    case byEar, byEye, clickOnEdit, levelMatch, predictionMatch, latency, longRun, cpu, lifecycle
}

/// How a measured value is compared with the limit.
enum BenchLimitKind: String, Codable, Sendable {
    /// Owner passes it with a one-line written note; no number.
    case ownerNote
    /// Measured step in dBFS must be at or below `maxValue`.
    case maxStepDBFS
    /// Absolute deviation in dB must be at or below `maxValue`.
    case maxAbsDB
    /// Absolute latency difference in ms must be at or below `maxValue`.
    case maxAbsMS
    /// Event count (overloads plus ring under- and overruns) must be at or below `maxValue`; the run must last
    /// at least `minimumDurationSeconds`.
    case maxEvents
    /// The limit is a source figure the owner records with the result (`limitValue`); measured must not exceed it.
    case ownerNumber
}

struct BenchCheckLimit: Equatable, Codable, Sendable {
    var kind: BenchLimitKind
    var maxValue: Double?
    var unit: String?
    var minimumDurationSeconds: Double?
    /// The pass limit in words, shown beside the check and approved by the owner in the S0a PR.
    var text: String
}

struct BenchCheck: Identifiable, Equatable, Codable, Sendable {
    var id: String
    /// "S1" to "S14": the E22 slice that runs the check.
    var slice: String
    /// Epic, slice and gap the check comes from.
    var source: String
    var title: String
    var hardwareClass: BenchHardwareClass
    /// Sample rates the check runs at; empty means the check is not rate-bound.
    var rates: [Double]
    var evidenceType: BenchEvidenceType
    var limit: BenchCheckLimit

    var isRateBound: Bool { !rates.isEmpty }
}

enum BenchCheckCatalogueError: Error, Equatable, LocalizedError {
    case resourceMissing
    case corrupt
    case unsupportedSchema
    case duplicateID(String)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .resourceMissing: return "The bench check catalogue is missing from the app."
        case .corrupt: return "The bench check catalogue could not be read."
        case .unsupportedSchema: return "The bench check catalogue schema is unsupported."
        case .duplicateID(let id): return "Bench check ID \(id) appears twice."
        case .invalid(let id): return "Bench check \(id) needs an ID, source, title, limit text and a limit that fits its kind."
        }
    }
}

struct BenchCheckCatalogue: Equatable, Codable, Sendable {
    static let currentSchemaVersion = 1
    static let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    var schemaVersion: Int
    var checks: [BenchCheck]

    func check(_ id: String) -> BenchCheck? { checks.first { $0.id == id } }

    func validated() throws -> Self {
        guard schemaVersion == Self.currentSchemaVersion else { throw BenchCheckCatalogueError.unsupportedSchema }
        var seen = Set<String>()
        for check in checks {
            guard seen.insert(check.id).inserted else { throw BenchCheckCatalogueError.duplicateID(check.id) }
            let blank = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let numeric = check.limit.kind != .ownerNote && check.limit.kind != .ownerNumber
            guard !blank(check.id), !blank(check.source), !blank(check.title), !blank(check.slice),
                  !blank(check.limit.text),
                  !numeric || (check.limit.maxValue?.isFinite ?? false),
                  check.rates.allSatisfy({ $0.isFinite && $0 > 0 }),
                  Set(check.rates).count == check.rates.count
            else { throw BenchCheckCatalogueError.invalid(check.id) }
        }
        return self
    }

    static func decode(_ data: Data) throws -> BenchCheckCatalogue {
        do {
            return try JSONDecoder().decode(BenchCheckCatalogue.self, from: data).validated()
        } catch let error as BenchCheckCatalogueError {
            throw error
        } catch {
            throw BenchCheckCatalogueError.corrupt
        }
    }

    /// The catalogue shipped in the app bundle.
    static func loadBundled(bundle: Bundle? = nil) throws -> BenchCheckCatalogue {
        let bundle = bundle ?? Bundle(for: BundleToken.self)
        guard let url = bundle.url(forResource: "BenchCheckCatalogue", withExtension: "json") else {
            throw BenchCheckCatalogueError.resourceMissing
        }
        return try decode(Data(contentsOf: url))
    }

    private final class BundleToken {}

    // MARK: Evaluation

    /// What the limit says about one recorded value.
    enum Verdict: Equatable, Sendable {
        case pass
        case fail(String)
        /// The check is judged by the owner (note required) or the value is missing.
        case needsJudgement(String)
    }

    /// Compares a recorded result with the check's limit. The source number wins; the rate must be one the check names.
    static func verdict(for check: BenchCheck, measuredValue: Double?, limitValue: Double? = nil,
                        durationSeconds: Double? = nil, sampleRate: Double? = nil) -> Verdict {
        if check.isRateBound {
            guard let sampleRate, check.rates.contains(sampleRate) else {
                return .needsJudgement("Record the result at one of the rates this check names.")
            }
        }
        switch check.limit.kind {
        case .ownerNote:
            return .needsJudgement("Passed by the owner with a written note.")
        case .ownerNumber:
            guard let measuredValue, let limitValue, measuredValue.isFinite, limitValue.isFinite else {
                return .needsJudgement("Record the measured value and the source limit.")
            }
            return measuredValue <= limitValue ? .pass : .fail("\(measuredValue) is above the limit \(limitValue).")
        case .maxStepDBFS, .maxAbsDB, .maxAbsMS, .maxEvents:
            guard let measuredValue, measuredValue.isFinite, let max = check.limit.maxValue else {
                return .needsJudgement("Record the measured value.")
            }
            let value = check.limit.kind == .maxStepDBFS ? measuredValue : abs(measuredValue)
            if value > max {
                return .fail("\(measuredValue) \(check.limit.unit ?? "") is beyond the limit \(max).")
            }
            if let minimum = check.limit.minimumDurationSeconds {
                guard let durationSeconds, durationSeconds >= minimum else {
                    return .fail("The run must last at least \(Int(minimum)) s.")
                }
            }
            return .pass
        }
    }
}

// MARK: - Results

enum BenchCheckOutcome: String, Codable, CaseIterable, Sendable {
    case passed, failed, waived, blocked
}

/// One recorded run of a catalogue check. Append-only, like H01-H08 observations.
struct BenchCheckResult: Identifiable, Equatable, Codable, Sendable {
    var id: UUID = UUID()
    var recordedAt: Date = Date()
    var checkID: String
    var outcome: BenchCheckOutcome
    var measuredValue: Double?
    /// The source figure for `ownerNumber` checks.
    var limitValue: Double?
    var durationSeconds: Double?
    var sampleRate: Double?
    var deviceUID: String
    /// App version, build and commit the check ran on.
    var build: String
    var note: String
    var waiverText: String?

    func validated() throws -> Self {
        let blank = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !blank(checkID), !blank(build),
              sampleRate.map({ $0.isFinite && $0 > 0 }) ?? true,
              measuredValue?.isFinite ?? true,
              limitValue?.isFinite ?? true,
              durationSeconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              outcome == .waived || !blank(deviceUID),
              outcome != .waived || !blank(waiverText ?? ""),
              outcome == .waived || waiverText == nil
        else { throw HardwareAcceptanceError.invalidObservation }
        return self
    }
}

enum BenchCheckStatus: Equatable, Sendable {
    case missing
    case partial(missingRates: [Double])
    case blocked
    case failed
    case passed
    case waived

    var isDone: Bool { self == .passed || self == .waived }
}

enum BenchCheckRecordingError: Error, Equatable, LocalizedError {
    case unknownCheck
    case rateNotInCheck
    case limitNotMet(String)
    case noteRequired
    case measuredValueRequired

    var errorDescription: String? {
        switch self {
        case .unknownCheck: return "That check is not in the catalogue."
        case .rateNotInCheck: return "Record this check at one of the sample rates it names."
        case .limitNotMet(let why): return "This result cannot be recorded as passed: \(why)"
        case .noteRequired: return "A passed by-ear or by-eye check needs a one-line written note."
        case .measuredValueRequired: return "Record the measured value (and the source limit where the check asks for one)."
        }
    }
}

extension BenchCheckCatalogue {
    /// Refuses a result that cannot be true: an unknown check, a rate the check does not name, a pass beyond the limit.
    func checkRecording(_ result: BenchCheckResult) throws {
        guard let check = check(result.checkID) else { throw BenchCheckRecordingError.unknownCheck }
        if let rate = result.sampleRate, check.isRateBound, !check.rates.contains(rate) {
            throw BenchCheckRecordingError.rateNotInCheck
        }
        if check.isRateBound, result.sampleRate == nil, result.outcome != .waived {
            throw BenchCheckRecordingError.rateNotInCheck
        }
        guard result.outcome == .passed else { return }
        switch Self.verdict(for: check, measuredValue: result.measuredValue, limitValue: result.limitValue,
                            durationSeconds: result.durationSeconds, sampleRate: result.sampleRate) {
        case .pass: return
        case .fail(let why): throw BenchCheckRecordingError.limitNotMet(why)
        case .needsJudgement:
            if check.limit.kind == .ownerNote {
                if result.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw BenchCheckRecordingError.noteRequired
                }
            } else if check.isRateBound, result.sampleRate == nil {
                throw BenchCheckRecordingError.rateNotInCheck
            } else {
                throw BenchCheckRecordingError.measuredValueRequired
            }
        }
    }

    /// The state of one check from its recorded results: the newest result per rate decides, and a rate-bound check
    /// is passed only when every rate it names is passed or waived.
    func status(of check: BenchCheck, in results: [BenchCheckResult]) -> BenchCheckStatus {
        let mine = results.filter { $0.checkID == check.id }
        func newest(_ rate: Double?) -> BenchCheckResult? {
            // A waiver without a rate waives a rate-bound check at every rate it names.
            mine.filter { $0.sampleRate == rate || ($0.sampleRate == nil && $0.outcome == .waived) }.max {
                ($0.recordedAt, $0.id.uuidString) < ($1.recordedAt, $1.id.uuidString)
            }
        }
        let keys: [Double?] = check.isRateBound ? check.rates.map { Optional($0) } : [nil]
        var missing: [Double] = []
        var blocked = false, failed = false, waived = 0
        for key in keys {
            guard let latest = newest(key) else {
                missing.append(key ?? 0)
                continue
            }
            switch latest.outcome {
            case .failed: failed = true
            case .blocked: blocked = true
            case .waived: waived += 1
            case .passed: break
            }
        }
        if failed { return .failed }
        if blocked { return .blocked }
        if missing.count == keys.count { return .missing }
        if !missing.isEmpty { return .partial(missingRates: missing) }
        return waived == keys.count ? .waived : .passed
    }
}
