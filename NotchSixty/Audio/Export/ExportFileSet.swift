import Foundation

/// E17 S2: the files of one export, in memory (path relative to the export folder -> bytes). Writers return one of these
/// so tests read the result without a disk, and the sheet writes it once, atomically per file, under a user-chosen folder.
struct ExportFileSet: Equatable, Sendable {
    var files: [String: Data] = [:]

    var paths: [String] { files.keys.sorted() }
    func text(_ path: String) -> String? { files[path].map { String(decoding: $0, as: UTF8.self) } }

    enum WriteError: Error, Equatable { case unsafePath(String) }

    /// Writes every file under `folder` (created if missing). A path that climbs out of the folder is refused.
    func write(to folder: URL) throws {
        let fm = FileManager.default
        for path in paths {
            let parts = path.split(separator: "/").map(String.init)
            guard !parts.isEmpty, !parts.contains(".."), !path.hasPrefix("/") else { throw WriteError.unsafePath(path) }
            let url = parts.reduce(folder) { $0.appendingPathComponent($1) }
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files[path]!.write(to: url, options: .atomic)
        }
    }
}

/// E17 S2: channel names an export uses, in Equalizer APO's vocabulary (also the WAV set's file names).
enum ExportChannelNames {
    static func names(count: Int) -> [String] {
        switch count {
        case 1: return ["C"]
        case 2: return ["L", "R"]
        case 3: return ["L", "R", "SUB"]
        case 4: return ["L", "R", "RL", "RR"]
        case 5: return ["L", "R", "C", "RL", "RR"]
        case 6: return ["L", "R", "C", "SUB", "RL", "RR"]
        case 7: return ["L", "R", "C", "SUB", "RL", "RR", "SL"]
        case 8: return ["L", "R", "C", "SUB", "RL", "RR", "SL", "SR"]
        default: return (1...max(1, count)).map { "CH\($0)" }
        }
    }
}

/// E17 S2 (design note 4): other rates for a rendered impulse set. The impulses are resampled with the core's `n60/resample.h`
/// (precise kernel, flat to 0.01 dB at 0.9 x the lower Nyquist). Content above the source Nyquist is empty.
enum ExportRateConverter {
    /// Every rate an export offers (the eight standard rates plus the live one), live first.
    static func offeredRates(live: Double) -> [Double] {
        let standard: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
        return [live] + standard.filter { abs($0 - live) > 0.5 }
    }

    /// Resamples every path. The source is padded with zeros ahead of sample 0 by a whole number of "units" (source samples
    /// that map to a whole number of output frames) at least as long as the kernel's half width, so the band-limiting ring
    /// before an onset at sample 0 is kept instead of cut off (a cut loses part of the response). The output therefore
    /// starts `leadIn` frames early: `trimmedLatencyFrames` is reduced by that (it can go negative, meaning the files carry
    /// that many frames of lead-in and the latency to add back is zero).
    static func convert(_ set: ExportImpulseSet, to rate: Double) -> ExportImpulseSet? {
        if abs(rate - set.sampleRate) < 0.5 { return set }
        let s = Int(set.sampleRate.rounded()), d = Int(rate.rounded())
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let g = max(1, gcd(s, d))
        let unit = s / g
        let cutoff = 0.95 * min(1, rate / set.sampleRate)
        let halfWidth = 66 / cutoff
        let k = Int((halfWidth * 1.05 / Double(unit)).rounded(.up)) + 1
        let pad = k * unit
        let leadIn = k * (d / g)
        var signals: [[Float]] = []
        for i in 0..<set.inputCount {
            for o in 0..<set.outputCount { signals.append([Float](repeating: 0, count: pad) + set.impulses[i][o]) }
        }
        guard let out = AssetResampler.resample(signals, from: set.sampleRate, to: rate, quality: .precise) else { return nil }
        var result = set
        result.sampleRate = rate
        result.frames = out[0].count
        var n = 0
        for i in 0..<set.inputCount { for o in 0..<set.outputCount { result.impulses[i][o] = out[n]; n += 1 } }
        result.trimmedLatencyFrames = Int((Double(set.trimmedLatencyFrames) * rate / set.sampleRate).rounded()) - leadIn
        return result
    }

    /// The manifest line when the target rate is above the source's: nothing exists above the source Nyquist.
    static func emptyAboveNote(from source: Double, to target: Double) -> String? {
        guard target > source + 0.5 else { return nil }
        return String(format: "Resampled from %.1f kHz: nothing above %.1f kHz (the source Nyquist) is in this set.", source / 1_000, source / 2_000)
    }
}
