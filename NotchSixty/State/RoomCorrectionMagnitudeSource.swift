import Foundation

/// E38 S3 (design note 10): a moving-mic Left and Right pair used as the room-correction magnitude source.
///
/// The pair is copied out of the measurement library, so deleting the records later does not change a project. It is
/// stored beside the project file (`magnitude-source.json` in the project's directory), so `RoomCorrectionProject`
/// itself, and every stored project, is unchanged: a project with no file reads as "Sweep positions".
/// Nothing here is realtime: it is design input, read and written on the main actor.
struct RoomCorrectionMagnitudeSource: Codable, Equatable, Sendable, Identifiable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    /// A new ID for every pair; designs and the aggregate record it, so a replaced pair makes them stale.
    var id: UUID = UUID()
    var leftRecordID: UUID
    var rightRecordID: UUID
    var sampleRate: Double
    /// Magnitude only, on the moving-mic records' 512-point log grid, unsmoothed (designs smooth it, note 5).
    var leftResponse: RoomCorrectionFrequencyResponse
    var rightResponse: RoomCorrectionFrequencyResponse
    /// The narrower of the two takes' usable ranges (cell SNR of at least 10 dB).
    var usableLowHz: Double
    var usableHighHz: Double
    var areaLabel: String
    var capturedAt: Date
    /// Output device and arrangement when the takes were captured (the E29 staleness rule); nil when unknown.
    var captureStamp: RoomCaptureStamp?
    /// The picker: true for "Moving-mic average", false for "Sweep positions" (the pair is kept either way).
    var active: Bool = true

    static let displayName = "Moving-mic average"

    /// Builds a source from a library pair. Both records must be moving-mic averages of the same pair and rate.
    static func make(left: MeasurementRecord, right: MeasurementRecord) throws -> RoomCorrectionMagnitudeSource {
        guard left.resolvedMethod == .movingMicrophone, right.resolvedMethod == .movingMicrophone,
              let leftSummary = left.movingMic, let rightSummary = right.movingMic,
              let leftResponse = left.response, let rightResponse = right.response else {
            throw RoomCorrectionMagnitudeSourceError.notMovingMicPair
        }
        guard left.id != right.id else { throw RoomCorrectionMagnitudeSourceError.notMovingMicPair }
        guard abs(left.sampleRate - right.sampleRate) < 0.5,
              leftResponse.frequenciesHz == rightResponse.frequenciesHz,
              leftResponse.frequenciesHz.count > 1,
              leftResponse.frequenciesHz.count == leftResponse.magnitudeDB.count,
              rightResponse.frequenciesHz.count == rightResponse.magnitudeDB.count,
              (leftResponse.magnitudeDB + rightResponse.magnitudeDB).allSatisfy(\.isFinite) else {
            throw RoomCorrectionMagnitudeSourceError.mismatchedPair
        }
        let low = max(leftSummary.usableLowHz, rightSummary.usableLowHz)
        let high = min(leftSummary.usableHighHz, rightSummary.usableHighHz)
        guard low.isFinite, high.isFinite, low > 0, high > low else {
            throw RoomCorrectionMagnitudeSourceError.noUsableRange
        }
        return RoomCorrectionMagnitudeSource(
            leftRecordID: left.id, rightRecordID: right.id, sampleRate: left.sampleRate,
            leftResponse: RoomCorrectionFrequencyResponse(
                frequenciesHz: leftResponse.frequenciesHz, magnitudeDB: leftResponse.magnitudeDB, phaseRadians: nil),
            rightResponse: RoomCorrectionFrequencyResponse(
                frequenciesHz: rightResponse.frequenciesHz, magnitudeDB: rightResponse.magnitudeDB, phaseRadians: nil),
            usableLowHz: low, usableHighHz: high, areaLabel: leftSummary.areaLabel,
            capturedAt: min(left.createdAt, right.createdAt),
            captureStamp: leftSummary.captureStamp ?? rightSummary.captureStamp)
    }

    /// The library's Left and Right takes of each saved pair, newest first. A pair needs both lanes.
    static func pairs(in records: [MeasurementRecord]) -> [(left: MeasurementRecord, right: MeasurementRecord)] {
        let grouped = Dictionary(grouping: records.filter { $0.resolvedMethod == .movingMicrophone && $0.movingMic?.pairID != nil }) {
            $0.movingMic?.pairID
        }
        return grouped.values.compactMap { takes -> (left: MeasurementRecord, right: MeasurementRecord)? in
            guard let left = takes.first(where: { $0.channel == "Left" }),
                  let right = takes.first(where: { $0.channel == "Right" }) else { return nil }
            return (left, right)
        }
        .sorted { $0.left.createdAt > $1.left.createdAt }
    }

    /// Why the source no longer describes the system (E29 rule: output device or arrangement changed), or nil.
    func staleReason(current: RoomCaptureStamp?) -> String? {
        guard let stored = captureStamp, let current else { return nil }
        if let then = stored.outputDeviceUID, let now = current.outputDeviceUID, then != now {
            return "The moving-mic average was measured on another output device. Measure it again."
        }
        if let then = stored.arrangementRevision, let now = current.arrangementRevision, then != now {
            return "The speaker arrangement changed after the moving-mic average was measured. Measure it again."
        }
        return nil
    }
}

enum RoomCorrectionMagnitudeSourceError: Error, Equatable, LocalizedError {
    case notMovingMicPair
    case mismatchedPair
    case noUsableRange
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .notMovingMicPair: "Choose the Left and Right takes of one moving-mic average."
        case .mismatchedPair: "The two moving-mic takes have different rates or frequency grids."
        case .noUsableRange: "The moving-mic takes have no usable frequency range."
        case .refused(let reason): reason
        }
    }
}

// MARK: - Split frequency (note 10)

/// Where the moving-mic pair hands over to the sweep positions: the subwoofer crossover, or 200 Hz with no sub.
struct RoomCorrectionSourceSplit: Equatable, Sendable {
    static let noSubwooferHz = 200.0

    var frequencyHz: Double
    var hasSubwoofer: Bool

    /// Bass management's crossover when it is on, else the routed sub way's low-pass corner, else 200 Hz with no sub.
    static func resolve(
        bassManagement: BassManagementConfiguration?, routing: SpeakerRoutingConfiguration?
    ) -> RoomCorrectionSourceSplit {
        if let bassManagement, bassManagement.enabled, bassManagement.frequencyHz.isFinite, bassManagement.frequencyHz > 0 {
            return RoomCorrectionSourceSplit(frequencyHz: bassManagement.frequencyHz, hasSubwoofer: true)
        }
        if let routing, routing.enabled {
            let subWays = routing.speakers.flatMap { speaker in
                speaker.ways.filter { speaker.source.kind == .sub || $0.role == .subwoofer }
            }
            if !subWays.isEmpty {
                let corner = subWays.compactMap { $0.lowPass?.cornerHz }.filter { $0.isFinite && $0 > 0 }.max()
                return RoomCorrectionSourceSplit(frequencyHz: corner ?? noSubwooferHz, hasSubwoofer: true)
            }
        }
        return RoomCorrectionSourceSplit(frequencyHz: noSubwooferHz, hasSubwoofer: false)
    }
}

// MARK: - Which designs a source allows (note 10)

enum RoomCorrectionSourceDesignKind: Equatable, Sendable {
    case minimumPhase, mixedPhase, jointBass
}

enum RoomCorrectionSourcePolicy {
    /// Mixed-phase takes its excess phase from the sweep positions; one position would make the coherence trivially 1.
    static let mixedPhaseMinimumPositions = 3

    /// Why a design of `kind` cannot use the moving-mic source with `sweepPositions` sweep positions, or nil.
    static func refusal(
        _ kind: RoomCorrectionSourceDesignKind, sweepPositions: Int, split: RoomCorrectionSourceSplit
    ) -> String? {
        if split.hasSubwoofer, sweepPositions == 0 {
            return String(format: "With a subwoofer, the moving-mic average needs at least one sweep position for the "
                          + "bass below %.0f Hz. Measure a position first.", split.frequencyHz)
        }
        switch kind {
        case .minimumPhase:
            return nil
        case .mixedPhase where sweepPositions < mixedPhaseMinimumPositions:
            return "Mixed-phase correction with a moving-mic average takes its phase from at least three sweep "
                + "positions (this project has \(sweepPositions)). Use minimum-phase, or measure more positions."
        case .mixedPhase:
            return nil
        case .jointBass where sweepPositions == 0:
            return "Joint-bass designs need sweep positions: a moving-mic average has no phase or timing."
        case .jointBass:
            return nil
        }
    }
}

// MARK: - Combining the pair with the sweep aggregate (note 10)

struct RoomCorrectionCombinedSource: Equatable, Sendable {
    var aggregate: RoomCorrectionAggregateResponse
    /// Mean of (pair - sweeps) in the crossfade octave, both channels; nil when the pair covers the whole band.
    var crossfadeLevelDifferenceDB: Double?

    static let levelWarningDB = 3.0

    var levelWarning: String? {
        guard let difference = crossfadeLevelDifferenceDB, abs(difference) > Self.levelWarningDB else { return nil }
        return String(format: "The moving-mic average is %.1f dB %@ than the sweep positions where they join. Check that "
                      + "both were measured at the same level and microphone gain.",
                      abs(difference), difference > 0 ? "louder" : "quieter")
    }
}

enum RoomCorrectionSourceCombiner {
    /// The pair's share of the power at `frequencyHz`: 0 an half octave below the split, 1 an half octave above, a
    /// raised cosine in log frequency between (a one-octave crossfade centred on the split). Monotonic.
    static func pairWeight(_ frequencyHz: Double, splitHz: Double) -> Double {
        n60_measure_log_crossfade_weight(frequencyHz, splitHz)
    }

    /// Power crossfade of `pairDB` (above the split) into `sweepDB` (below it), point by point on `frequenciesHz`
    /// (core n60_measure_log_crossfade_db, E21 S15 part 3k, G116).
    static func crossfade(pairDB: [Double], sweepDB: [Double], frequenciesHz: [Double], splitHz: Double) -> [Double] {
        let count = min(frequenciesHz.count, pairDB.count, sweepDB.count)
        var out = [Double](repeating: 0, count: count)
        pairDB.withUnsafeBufferPointer { p in
            sweepDB.withUnsafeBufferPointer { s in
                frequenciesHz.withUnsafeBufferPointer { f in
                    out.withUnsafeMutableBufferPointer {
                        n60_measure_log_crossfade_db(p.baseAddress, s.baseAddress, f.baseAddress, UInt64(count), splitHz, $0.baseAddress)
                    }
                }
            }
        }
        return out
    }

    /// Mean of `pairDB - sweepDB` over the points inside the crossfade octave, or nil when none falls there (or the
    /// mean is not finite).
    static func crossfadeDifference(pairDB: [Double], sweepDB: [Double], frequenciesHz: [Double], splitHz: Double) -> Double? {
        let count = min(frequenciesHz.count, pairDB.count, sweepDB.count)
        let mean = pairDB.withUnsafeBufferPointer { p in
            sweepDB.withUnsafeBufferPointer { s in
                frequenciesHz.withUnsafeBufferPointer { f in
                    n60_measure_log_crossfade_difference(p.baseAddress, s.baseAddress, f.baseAddress, UInt64(count), splitHz)
                }
            }
        }
        return mean.isNaN ? nil : mean
    }

    /// The design aggregate for a moving-mic source: the pair above the split, `sweep` below it. With no sweep
    /// aggregate the pair covers the whole band, which the policy allows only without a sub.
    static func combine(
        source: RoomCorrectionMagnitudeSource, sweep: RoomCorrectionAggregateResponse?,
        split: RoomCorrectionSourceSplit, generatedAt: Date
    ) throws -> RoomCorrectionCombinedSource {
        if let reason = RoomCorrectionSourcePolicy.refusal(
            .minimumPhase, sweepPositions: sweep?.includedPositionIDs.count ?? 0, split: split) {
            throw RoomCorrectionMagnitudeSourceError.refused(reason)
        }
        guard let sweep else {
            return RoomCorrectionCombinedSource(
                aggregate: RoomCorrectionAggregateResponse(
                    generatedAt: generatedAt, includedPositionIDs: [],
                    leftResponse: source.leftResponse, rightResponse: source.rightResponse),
                crossfadeLevelDifferenceDB: nil)
        }
        var differences: [Double] = []
        func channel(_ pair: RoomCorrectionFrequencyResponse, _ sweep: RoomCorrectionFrequencyResponse)
            -> RoomCorrectionFrequencyResponse {
            let grid = sweep.frequenciesHz
            let pairDB = MeasurementComparison.resample(pair.magnitudeDB, from: pair.frequenciesHz, to: grid)
            if let difference = crossfadeDifference(
                pairDB: pairDB, sweepDB: sweep.magnitudeDB, frequenciesHz: grid, splitHz: split.frequencyHz) {
                differences.append(difference)
            }
            return RoomCorrectionFrequencyResponse(
                frequenciesHz: grid,
                magnitudeDB: crossfade(pairDB: pairDB, sweepDB: sweep.magnitudeDB, frequenciesHz: grid, splitHz: split.frequencyHz),
                phaseRadians: nil)
        }
        let left = channel(source.leftResponse, sweep.leftResponse)
        let right = channel(source.rightResponse, sweep.rightResponse)
        return RoomCorrectionCombinedSource(
            aggregate: RoomCorrectionAggregateResponse(
                generatedAt: generatedAt, includedPositionIDs: sweep.includedPositionIDs,
                leftResponse: left, rightResponse: right),
            crossfadeLevelDifferenceDB: differences.isEmpty ? nil : differences.withUnsafeBufferPointer { n60_measure_mean($0.baseAddress, UInt64($0.count)) })
    }

    /// Q2 hybrid input for the multi-seat core: the pair (resampled to the correction grid) above the split and the
    /// seats' own measured magnitude below it, as `measured_db_override`. The core power-smooths it like a seat
    /// (`smoothing_octaves`, 1/6 octave by default), so the source reaches the design no finer than that (G3).
    static func coreOverride(
        pair: RoomCorrectionFrequencyResponse, seatMeasuredDB: [Double], gridFrequenciesHz: [Double],
        split: RoomCorrectionSourceSplit
    ) -> [Double] {
        let pairDB = MeasurementComparison.resample(pair.magnitudeDB, from: pair.frequenciesHz, to: gridFrequenciesHz)
        return crossfade(pairDB: pairDB, sweepDB: seatMeasuredDB, frequenciesHz: gridFrequenciesHz, splitHz: split.frequencyHz)
    }
}


extension RoomCorrectionCombinedSource {
    /// Prediction verification checks a design against the measurements it was made from, and the intelligent target
    /// reads its evidence from positions. With a moving-mic source the combined response stands in as one more
    /// position, under the source's ID (never stored in the project).
    func verificationPosition(for source: RoomCorrectionMagnitudeSource) -> RoomCorrectionMeasurementPosition {
        func channel(_ response: RoomCorrectionFrequencyResponse) -> RoomCorrectionChannelMeasurement {
            var quality = RoomCorrectionMeasurementQuality()
            quality.sweepComplete = true
            quality.usableLowHz = source.usableLowHz
            quality.usableHighHz = source.usableHighHz
            return RoomCorrectionChannelMeasurement(
                capturedAt: source.capturedAt, rawCapture: [], impulseResponse: [], transferFunction: response, quality: quality)
        }
        return RoomCorrectionMeasurementPosition(
            id: source.id, name: RoomCorrectionMagnitudeSource.displayName, sampleRate: source.sampleRate,
            left: channel(aggregate.leftResponse), right: channel(aggregate.rightResponse))
    }

}

// MARK: - Storage beside the project

extension RoomCorrectionProjectStore {
    static let magnitudeSourceFileName = "magnitude-source.json"

    func magnitudeSourceURL(for projectID: UUID) -> URL {
        projectDirectory(for: projectID).appendingPathComponent(Self.magnitudeSourceFileName, isDirectory: false)
    }

    /// The project's moving-mic source, or nil when it has none (every project made before E38 S3).
    func loadMagnitudeSource(projectID: UUID) throws -> RoomCorrectionMagnitudeSource? {
        let url = magnitudeSourceURL(for: projectID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let source = try JSONDecoder().decode(RoomCorrectionMagnitudeSource.self, from: Data(contentsOf: url))
        guard source.schemaVersion == RoomCorrectionMagnitudeSource.currentSchemaVersion else {
            throw RoomCorrectionProjectError.unsupportedVersion(source.schemaVersion)
        }
        return source
    }

    func saveMagnitudeSource(_ source: RoomCorrectionMagnitudeSource?, projectID: UUID) throws {
        let url = magnitudeSourceURL(for: projectID)
        guard let source else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try FileManager.default.createDirectory(at: projectDirectory(for: projectID), withIntermediateDirectories: true)
        try JSONEncoder().encode(source).write(to: url, options: .atomic)
    }
}

// MARK: - Multi-seat lane designs with the source (Q2 hybrid)

enum RoomCorrectionLaneSourceDesign {
    /// One lane of the guided setup's multi-seat design with the moving-mic source. The seats' unsmoothed power
    /// average is read first; the pair replaces it above the split (one-octave crossfade), and the result goes in as
    /// `measured_db_override`, so the core smooths it once, like a seat. Excess phase and coherence come from the
    /// seats alone, so a mixed-phase design keeps the sweep-only design's phase. Off-thread design maths.
    static func designGrid(
        seats: [RoomCorrectionCore.SeatImpulseResponse], sampleRate: Double, mode: RoomCorrectionLatencyMode,
        pair: RoomCorrectionFrequencyResponse, split: RoomCorrectionSourceSplit,
        pageOptions: RoomCorrectionCore.PageDesignOptions? = nil
    ) throws -> (design: RoomCorrectionGridDesign, overrideDB: [Double]) {
        let seatMeasured = try RoomCorrectionCore.designGridMeasuring(
            seats: seats, sampleRate: sampleRate, mainSeat: 0, mode: mode, smoothingOctaves: 0).measuredDB
        let overrideDB = RoomCorrectionSourceCombiner.coreOverride(
            pair: pair, seatMeasuredDB: seatMeasured, gridFrequenciesHz: try RoomCorrectionCore.gridFrequencies(),
            split: split)
        let design = try RoomCorrectionCore.designGrid(
            seats: seats, sampleRate: sampleRate, mainSeat: 0, mode: mode, measuredOverrideDB: overrideDB,
            pageOptions: pageOptions)
        return (design, overrideDB)
    }
}

extension RoomCorrectionProjectController {
    /// The moving-mic source the guided setup's lane designs use, with the split, or nil on "Sweep positions".
    /// A stale source is left out, with the reason as `notice`.
    func laneDesignSource() -> (use: (source: RoomCorrectionMagnitudeSource, split: RoomCorrectionSourceSplit)?, notice: String?) {
        guard project != nil, let source = magnitudeSource, source.active, magnitudeSourceAvailable() else { return (nil, nil) }
        if let stale = source.staleReason(current: captureStamp?()) { return (nil, stale) }
        return ((source, sourceSplit()), nil)
    }
}
