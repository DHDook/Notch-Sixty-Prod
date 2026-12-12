import Foundation

// MARK: - Optional research errors

enum OptionalAcousticResearchError: Error, Equatable, LocalizedError {
    case invalidEvidence
    case unsupportedRate
    case insufficientCoverage
    case excessiveFileSize
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .invalidEvidence: return "Research input is unqualified, malformed, or non-finite."
        case .unsupportedRate: return "Sample rate must be 44.1–384 kHz and must match the selected device."
        case .insufficientCoverage: return "Measured directions do not cover the requested HRTF position."
        case .excessiveFileSize: return "Research document exceeds the bounded import size."
        case .unsupportedFormat: return "Unsupported research document schema or filter format."
        }
    }
}

// MARK: - Optional binaural: measured directional coverage + interpolation

struct HRTFResearchPreview: Sendable {
    var azimuthDegrees: Double
    var elevationDegrees: Double
    var nearestAngularDistanceDegrees: Double
    var sourceMeasurementCount: Int
    var leftIR: [Float]
    var rightIR: [Float]
    var maximumAbsoluteTap: Double
    var notes: [String]
    var canDeploy: Bool { false }
    var personalizedAccuracyVerified: Bool { false }
}

struct HRTFDirectionalResearchDesigner: Sendable {
    func interpolate(
        asset: BinauralProfileAsset,
        azimuthDegrees: Double,
        elevationDegrees: Double,
        maximumGapDegrees: Double = 30
    ) throws -> HRTFResearchPreview {
        try asset.validate()
        guard azimuthDegrees.isFinite, elevationDegrees.isFinite,
              (-180...180).contains(azimuthDegrees),
              (-90...90).contains(elevationDegrees),
              maximumGapDegrees.isFinite,
              (1...60).contains(maximumGapDegrees),
              asset.measurements.count <= 8192 else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
        // Great-circle distance and the onset-aligned blend live in the core (E21 S15 part 3k, G116).
        let entries = asset.measurements.map { m -> (m: BinauralMeasurement, distance: Double) in
            (m, n60_measure_angular_distance_deg(azimuthDegrees, elevationDegrees, m.azimuthDegrees, m.elevationDegrees))
        }.sorted { $0.distance < $1.distance }
        guard let closest = entries.first,
              closest.distance <= maximumGapDegrees else {
            throw OptionalAcousticResearchError.insufficientCoverage
        }
        if closest.distance < 0.000001 {
            return HRTFResearchPreview(
                azimuthDegrees: azimuthDegrees,
                elevationDegrees: elevationDegrees,
                nearestAngularDistanceDegrees: closest.distance,
                sourceMeasurementCount: 1,
                leftIR: closest.m.leftIR, rightIR: closest.m.rightIR,
                maximumAbsoluteTap: Double((closest.m.leftIR + closest.m.rightIR)
                    .map { abs($0) }.max() ?? 0),
                notes: ["Exact recorded direction. Perceptual suitability is not verified."]
            )
        }
        let selected = Array(entries.prefix(3).filter {
            $0.distance <= maximumGapDegrees
        })
        // If only one measurement covers this direction, use the original
        // unmodified sample; no invented spatial detail can fill a hole.
        if selected.count == 1 {
            return HRTFResearchPreview(
                azimuthDegrees: azimuthDegrees,
                elevationDegrees: elevationDegrees,
                nearestAngularDistanceDegrees: closest.distance,
                sourceMeasurementCount: 1,
                leftIR: closest.m.leftIR, rightIR: closest.m.rightIR,
                maximumAbsoluteTap: Double((closest.m.leftIR + closest.m.rightIR)
                    .map { abs($0) }.max() ?? 0),
                notes: ["Only one measured direction covers this request; nearest neighbor used."]
            )
        }
        let distances = selected.map(\.distance)
        func blend(_ ear: KeyPath<BinauralMeasurement,[Float]>) -> [Float] {
            // Each ear is aligned to the weighted onset (inverse-square angular weights); no invented HRTF cues.
            let irs = selected.map { $0.m[keyPath: ear] }
            let flat = irs.flatMap { $0 }
            let lengths = irs.map { UInt64($0.count) }
            var taps = [Float](repeating: 0, count: asset.tapCount)
            flat.withUnsafeBufferPointer { base in
                var offset = 0
                let pointers: [UnsafePointer<Float>?] = irs.map { ir in
                    defer { offset += ir.count }
                    return base.baseAddress.map { $0 + offset }
                }
                _ = taps.withUnsafeMutableBufferPointer { out in
                    n60_measure_onset_blend(pointers, lengths, distances, UInt32(irs.count), out.baseAddress, UInt64(out.count))
                }
            }
            return taps
        }
        let left = blend(\.leftIR), right = blend(\.rightIR)
        let peak = Double((left+right).map { abs($0) }.max() ?? 0)
        guard peak.isFinite, peak <= 8,
              left.allSatisfy(\.isFinite), right.allSatisfy(\.isFinite) else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
        return HRTFResearchPreview(
            azimuthDegrees: azimuthDegrees,
            elevationDegrees: elevationDegrees,
            nearestAngularDistanceDegrees: closest.distance,
            sourceMeasurementCount: selected.count,
            leftIR: left, rightIR: right,
            maximumAbsoluteTap: peak,
            notes: [
                "Offline direction interpolation only; no realtime HRTF replacement.",
                "Onset alignment and angular proximity do not establish individual localization accuracy.",
                "Listener audition and independent headphone SPL testing remain required."
            ]
        )
    }
}

/// Non-personal biometric preference: a human listens and picks their own
/// locally imported SOFA profile. The preference is not an ear-shape model.
struct HRTFAuditionRecord: Codable, Equatable, Sendable {
    var assetID: UUID
    var sourceName: String
    var listenerRating: Int
    var notes: String
    var createdAt: Date

    func validate() throws {
        guard (1...5).contains(listenerRating),
              !sourceName.isEmpty,
              notes.count <= 1000 else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
    }
}


/// Minimal, offline and private preference journal. This records a listener's
/// explicit audition rating, not geometry, biometric identity or measured HRTF
/// compatibility. No sync/upload, no automatic DSP Apply.
struct HRTFAuditionPreferenceStore: Sendable {
    var rootURL: URL

    init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
            .appendingPathComponent("Notch Sixty", isDirectory: true)
            .appendingPathComponent("HRTF Auditions", isDirectory: true)
    }

    func save(_ record: HRTFAuditionRecord) throws {
        try record.validate()
        try FileManager.default.createDirectory(
            at: rootURL, withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(record)
        try data.write(to: rootURL.appendingPathComponent(
            record.assetID.uuidString + ".json"
        ), options: .atomic)
    }

    func load(assetID: UUID) throws -> HRTFAuditionRecord? {
        let url = rootURL.appendingPathComponent(assetID.uuidString + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attrs[.size] as? NSNumber)?.intValue,
              size <= 8_192 else {
            throw OptionalAcousticResearchError.excessiveFileSize
        }
        let record = try JSONDecoder().decode(
            HRTFAuditionRecord.self, from: Data(contentsOf: url)
        )
        try record.validate()
        guard record.assetID == assetID else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
        return record
    }
}
