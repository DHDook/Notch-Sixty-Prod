import Foundation

// E8 S16 part 3 (G9): a user FIR per way, imported from a WAV or a text impulse response.
//
// The taps become the way's DRIVER_FIR stage (graph.h "Program FIR": at most 32,768 taps, latency 256 frames plus the
// declared group delay). Rules from the plan: the file's rate must equal the session rate (never resampled; a file at
// another rate is refused by name), the stage's latency counts in the latency alignment, and low-latency mode skips it
// with a visible notice. Control plane only: parsing and the response grid are never run on the audio thread.

/// An impulse response imported for one way. Stored with the routing (additive field `RoutedWay.importedFIR`).
struct RoutingImportedFIR: Codable, Equatable, Sendable {
    /// The most taps the stage takes (single band).
    static let maxTaps = Int(N60_CORRECT_STAGE_TAPS)
    /// The stage's own block latency in frames (graph.h: 256 plus the declared group delay).
    static let partitionLatencyFrames = 256
    /// Like a linearisation, an imported FIR may add at most this much latency to every output.
    static let maxLatencyMilliseconds = SpeakerRoutingCompiler.maxLinearisationLatencyMilliseconds

    /// The source file name, for display.
    var name: String
    /// The rate the taps were made for. Must equal the session rate; a file is never resampled.
    var sampleRate: Double
    var taps: [Float]
    /// The response in dB on `RoutingBoostGuard.grid(sampleRate:)` (the boost guard reads it without running the taps).
    var gridDB: [Float]

    /// The declared group delay: the position of the largest tap (the first one on a tie).
    var groupDelayFrames: Int {
        var best = 0
        var peak: Float = 0
        for (index, tap) in taps.enumerated() where abs(tap) > peak { peak = abs(tap); best = index }
        return best
    }
    var latencyFrames: Int { Self.partitionLatencyFrames + groupDelayFrames }
    var latencyMilliseconds: Double { Double(latencyFrames) / sampleRate * 1_000 }
    var peakGainDB: Double { Double(gridDB.max() ?? 0) }

    /// What is wrong with the taps for a session at `graphRate`, or nil. Names the file's rate when it differs.
    func problem(graphRate: Double) -> String? {
        if taps.isEmpty || taps.count > Self.maxTaps { return "\(taps.count) taps; the limit is \(Self.maxTaps)" }
        if !taps.allSatisfy(\.isFinite) { return "the taps are not all finite numbers" }
        if abs(sampleRate - graphRate) > 0.5 {
            return "\(name) is at \(Int(sampleRate.rounded())) Hz and the session runs at \(Int(graphRate.rounded())) Hz; files are never resampled"
        }
        return nil
    }

    /// E8 S16 (G29): the complex response at `hz` with the declared group delay removed (the graph pads every other output
    /// by that delay, so it is the shape the speaker sums with). Direct evaluation in double precision with a rotating
    /// phasor; 32,768 taps cost about a millisecond a point, so callers cache it (`SpeakerRoutingEditorModel`).
    func response(atHz hz: Double) -> (re: Double, im: Double) {
        guard hz > 0, sampleRate > 0, !taps.isEmpty else { return (1, 0) }
        let w = 2 * Double.pi * hz / sampleRate
        let peak = Double(groupDelayFrames)
        let stepRe = cos(w), stepIm = -sin(w)           // e^{-jw} per tap
        var rotRe = 1.0, rotIm = 0.0
        var re = 0.0, im = 0.0
        for tap in taps {
            let t = Double(tap)
            re += t * rotRe
            im += t * rotIm
            (rotRe, rotIm) = (rotRe * stepRe - rotIm * stepIm, rotRe * stepIm + rotIm * stepRe)
        }
        // e^{+jw peak}: take the declared delay out.
        let aRe = cos(w * peak), aIm = sin(w * peak)
        return (re * aRe - im * aIm, re * aIm + im * aRe)
    }

    /// The boost guard's value at grid point `index` of `count` (the peak when the grid is not the stored one).
    func guardDB(index: Int, count: Int) -> Double {
        gridDB.count == count && gridDB.indices.contains(index) ? Double(gridDB[index]) : peakGainDB
    }
}

enum RoutingFIRImportError: Error, Equatable, LocalizedError {
    case notReadable(String)
    case noTaps
    case tooManyTaps(Int)
    case notFinite
    case silent
    case rateMismatch(file: String, fileRate: Double, sessionRate: Double)
    case badLine(Int)

    var errorDescription: String? {
        switch self {
        case .notReadable(let why): return "The file cannot be read: \(why)."
        case .noTaps: return "The file has no samples."
        case .tooManyTaps(let n): return "The file has \(n) taps; the limit is \(RoutingImportedFIR.maxTaps)."
        case .notFinite: return "The file has samples that are not finite numbers."
        case .silent: return "Every sample in the file is zero."
        case .rateMismatch(let file, let fileRate, let sessionRate):
            return "\(file) is at \(Int(fileRate.rounded())) Hz and the session runs at \(Int(sessionRate.rounded())) Hz. Files are never resampled; export it at the session rate."
        case .badLine(let n): return "Line \(n) is not a single number."
        }
    }
}

enum RoutingFIRImport {
    static let textLimitBytes = 4_194_304

    /// Parses a WAV (first channel) or a text file (one number per line; `#`, `*`, `%` and `;` start comments) into taps
    /// for a session at `sessionRate`. Text carries no rate, so it is taken to be at the session rate.
    static func parse(_ data: Data, fileName: String, sessionRate: Double) throws -> RoutingImportedFIR {
        let lower = fileName.lowercased()
        var taps: [Float] = []
        var rate = sessionRate
        if lower.hasSuffix(".wav") || lower.hasSuffix(".wave") {
            do {
                let decoded = try MeasurementFormats.decodeWAV(data, name: fileName)
                taps = decoded.samples
                rate = decoded.sampleRate
            } catch {
                throw RoutingFIRImportError.notReadable(error.localizedDescription)
            }
        } else {
            guard data.count <= textLimitBytes else {
                throw RoutingFIRImportError.notReadable("the file is larger than \(textLimitBytes) bytes")
            }
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw RoutingFIRImportError.notReadable("it is not text")
            }
            for (number, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard let first = line.first, !["#", "*", "%", ";"].contains(first) else { continue }
                guard let value = Double(line.replacingOccurrences(of: ",", with: ".")) else {
                    throw RoutingFIRImportError.badLine(number + 1)
                }
                taps.append(Float(value))
                if taps.count > RoutingImportedFIR.maxTaps { throw RoutingFIRImportError.tooManyTaps(taps.count) }
            }
        }
        guard !taps.isEmpty else { throw RoutingFIRImportError.noTaps }
        guard taps.count <= RoutingImportedFIR.maxTaps else { throw RoutingFIRImportError.tooManyTaps(taps.count) }
        guard taps.allSatisfy(\.isFinite) else { throw RoutingFIRImportError.notFinite }
        guard taps.contains(where: { $0 != 0 }) else { throw RoutingFIRImportError.silent }
        guard abs(rate - sessionRate) <= 0.5 else {
            throw RoutingFIRImportError.rateMismatch(file: fileName, fileRate: rate, sessionRate: sessionRate)
        }
        let grid = RoutingBoostGuard.grid(sampleRate: rate)
        let response = (try? CrossoverCore.importedFIRMagnitudeDB(taps: taps, sampleRate: rate, atHz: grid)) ?? []
        return RoutingImportedFIR(name: fileName, sampleRate: rate, taps: taps, gridDB: response.map { Float($0) })
    }
}

extension CrossoverCore {
    /// Magnitude (dB) of a single-band DRIVER_FIR's taps at `frequencies` (the delay does not change a magnitude).
    static func importedFIRMagnitudeDB(taps: [Float], sampleRate: Double, atHz frequencies: [Double]) throws -> [Double] {
        var report = n60_xover_fir_report()
        report.two_band = 0
        report.decimation = 1
        report.extra_delay_frames = 0
        report.full_tap_count = UInt32(taps.count)
        report.low_tap_count = 0
        var out = [Double](repeating: 0, count: frequencies.count)
        let status = n60_xover_fir_magnitude_db(sampleRate, &report, taps, [0], frequencies, UInt32(frequencies.count), &out)
        guard status == N60_XOVER_OK else { throw CoreError.status(status) }
        return out
    }
}
