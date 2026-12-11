import Foundation

/// Local user-supplied headphone frequency-response measurements, not a
/// licensed/bundled measurement database. A measured model curve is *not* a
/// personalized fit for an individual seal or ear canal.
struct HeadphoneModelFrequencyPoint: Codable, Equatable, Sendable {
    var frequencyHz: Double
    var leftMagnitudeDB: Double
    var rightMagnitudeDB: Double
    var targetMagnitudeDB: Double
}

struct HeadphoneModelMeasurement: Codable, Equatable, Sendable, Identifiable {
    var schemaVersion: Int
    var id: UUID
    var headphoneModel: String
    var sourceName: String
    var sourceAttribution: String
    var sourceLicense: String
    var acquisitionNotes: String
    var points: [HeadphoneModelFrequencyPoint]

    func validate(sampleRate: Double) throws {
        guard schemaVersion == 1,
              sampleRate.isFinite, (44_100...384_000).contains(sampleRate),
              !headphoneModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sourceAttribution.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sourceLicense.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              acquisitionNotes.count <= 2_000,
              (16...256).contains(points.count) else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
        var previous = 0.0
        for point in points {
            guard point.frequencyHz.isFinite,
                  point.frequencyHz >= 20,
                  point.frequencyHz <= min(20_000, sampleRate * 0.45),
                  point.frequencyHz > previous,
                  point.leftMagnitudeDB.isFinite,
                  point.rightMagnitudeDB.isFinite,
                  point.targetMagnitudeDB.isFinite,
                  abs(point.leftMagnitudeDB) <= 50,
                  abs(point.rightMagnitudeDB) <= 50,
                  abs(point.targetMagnitudeDB) <= 30 else {
                throw OptionalAcousticResearchError.invalidEvidence
            }
            previous = point.frequencyHz
        }
    }
}

struct HeadphoneModelFitResult: Sendable {
    var headphoneModel: String
    var proposal: HeadphoneCorrectionProposal
    var leftRMSEBeforeDB: Double
    var rightRMSEBeforeDB: Double
    var leftRMSEAfterDB: Double
    var rightRMSEAfterDB: Double
    var worstFrequencyRegressionDB: Double
    var recommendedHeadroomDB: Double
    var warnings: [String]
    var canApply: Bool { false }
    var isIndividualCalibration: Bool { false }
    var isMeasuredVerification: Bool { false }
}

/// Finite, deterministic greedy PEQ fitting against an explicitly sourced
/// model measurement. This only prepares HeadphoneCorrectionProposal; the
/// existing manual Stage/Apply + digital attenuation gate remains authoritative.
/// Comparisons use the same production float biquad-design transfer as the
/// device's headphone PEQ, not a hand-wavy parametric surrogate.
struct HeadphoneModelCorrectionDesigner: Sendable {
    func fit(
        measurement: HeadphoneModelMeasurement,
        sampleRate: Double,
        maximumBandsPerEar: Int = 8
    ) throws -> HeadphoneModelFitResult {
        try measurement.validate(sampleRate: sampleRate)
        guard (1...16).contains(maximumBandsPerEar) else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
        let grid = measurement.points
        let frequencies = grid.map(\.frequencyHz)
        // E21 S15 part 3g (G107): the greedy fit runs in the core (`n60_eq_fit_peq`): peaking bands only, Q 0.5, 1 and
        // 2 at the 12 worst points, gains held to -12 to +6 dB, every point weighted, no target alignment and no
        // refinement, evaluated with the float coefficients the headphone PEQ plays.
        var options = n60_eq_fit_options()
        options.flags = N60_EQ_FIT_FLOAT
        options.maxBands = UInt32(maximumBandsPerEar)
        options.refinementSweeps = 0
        options.fitUpperHz = .infinity
        options.candidateTopHz = sampleRate / 2
        options.improvementDb = 0.035
        options.minGainDb = -12
        options.maxBoostDb = 6
        options.maxBoostHighDb = 6
        options.highBoostAboveHz = .infinity
        func fitEar(_ key: KeyPath<HeadphoneModelFrequencyPoint, Double>) throws
            -> (bands: [HeadphoneCorrectionEQBand], before: Double, after: Double, worst: Double) {
            guard let result = RoutingResponseCore.fitPEQ(
                frequencies: frequencies, response: grid.map { $0[keyPath: key] },
                target: grid.map(\.targetMagnitudeDB), sampleRate: sampleRate, options: options)
            else { throw OptionalAcousticResearchError.invalidEvidence }
            let bands = RoutingResponseCore.bands(of: result).map { RoutingResponseCore.headphoneBand($0, id: UUID()) }
            return (bands, result.rmseBeforeDb, result.rmseAfterDb, result.worstRegressionDb)
        }
        let left = try fitEar(\.leftMagnitudeDB)
        let right = try fitEar(\.rightMagnitudeDB)
        let proposal = HeadphoneCorrectionProposal(
            schemaVersion: 1,
            headphoneModel: measurement.headphoneModel,
            sourceName: measurement.sourceName,
            sourceAttribution: measurement.sourceAttribution,
            sourceLicense: measurement.sourceLicense,
            referenceSampleRate: sampleRate,
            leftBands: left.bands,
            rightBands: right.bands
        )
        try proposal.validate(sampleRate: sampleRate)
        var draft = HeadphoneDeviceProfileConfiguration()
        try draft.stageLocalProposal(proposal, sampleRate: sampleRate)
        let headroom = draft.conservativeRequiredHeadroomDB
        let worst = max(left.worst, right.worst)
        var warnings = [String]()
        if worst > 2 {
            warnings.append("At least one measured frequency would regress by over 2 dB; review the proposed bands manually.")
        }
        if headroom > 6 {
            warnings.append("Conservative positive gains require more than 6 dB digital attenuation.")
        }
        if left.after >= left.before || right.after >= right.before {
            warnings.append("At least one ear received no modeled target-error improvement.")
        }
        warnings.append("Model-based response fitting is not individual ear calibration. Verify actual seal, coupling, licensing and safe listening levels.")
        return HeadphoneModelFitResult(
            headphoneModel: measurement.headphoneModel,
            proposal: proposal,
            leftRMSEBeforeDB: left.before,
            rightRMSEBeforeDB: right.before,
            leftRMSEAfterDB: left.after,
            rightRMSEAfterDB: right.after,
            worstFrequencyRegressionDB: worst,
            recommendedHeadroomDB: headroom,
            warnings: warnings
        )
    }
}

/// Local App Support library only. Does not fetch, index third-party web
/// sources, bundle user profiles into the shipped app, or assert data rights.
/// Storage is bounded; raw imported data keeps the supplied attribution.
struct HeadphoneModelMeasurementLibrary: Sendable {
    var rootURL: URL

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            self.rootURL = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            )[0]
                .appendingPathComponent("Notch Sixty", isDirectory: true)
                .appendingPathComponent("Headphone Model Measurements", isDirectory: true)
        }
    }

    func importFile(_ url: URL, sampleRate: Double) throws
        -> HeadphoneModelMeasurement {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let bytes = (attrs[.size] as? NSNumber)?.intValue,
              (1...128_000).contains(bytes) else {
            throw OptionalAcousticResearchError.excessiveFileSize
        }
        var model = try JSONDecoder().decode(
            HeadphoneModelMeasurement.self,
            from: Data(contentsOf: url)
        )
        try model.validate(sampleRate: sampleRate)
        model.id = UUID() // Never let untrusted uploaded IDs overwrite storage.
        try save(model, sampleRate: sampleRate)
        return model
    }

    func save(_ model: HeadphoneModelMeasurement, sampleRate: Double) throws {
        try model.validate(sampleRate: sampleRate)
        let data = try JSONEncoder().encode(model)
        guard data.count <= 128_000 else {
            throw OptionalAcousticResearchError.excessiveFileSize
        }
        try FileManager.default.createDirectory(
            at: rootURL, withIntermediateDirectories: true
        )
        try data.write(to: rootURL.appendingPathComponent(
            model.id.uuidString + ".n60headphonemodel"), options: .atomic)
    }

    func list(sampleRate: Double) throws -> [HeadphoneModelMeasurement] {
        guard FileManager.default.fileExists(atPath: rootURL.path) else {
            return []
        }
        let urls = try FileManager.default.contentsOfDirectory(
            at: rootURL, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "n60headphonemodel" }
        guard urls.count <= 256 else {
            throw OptionalAcousticResearchError.invalidEvidence
        }
        return try urls.compactMap { url in
            let attrs = try FileManager.default.attributesOfItem(
                atPath: url.path
            )
            guard let bytes = (attrs[.size] as? NSNumber)?.intValue,
                  (1...128_000).contains(bytes) else {
                throw OptionalAcousticResearchError.excessiveFileSize
            }
            let model = try JSONDecoder().decode(
                HeadphoneModelMeasurement.self,
                from: Data(contentsOf: url)
            )
            try model.validate(sampleRate: sampleRate)
            return model
        }.sorted { $0.headphoneModel < $1.headphoneModel }
    }
}
