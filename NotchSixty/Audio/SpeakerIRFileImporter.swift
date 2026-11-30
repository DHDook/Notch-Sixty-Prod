import Foundation

/// E17 S8 (G2, behind `e17.export`): reads a WAV or AIFF speaker impulse response into a `SpeakerIRFilter` that carries the
/// file's own sample rate, so E7's rate adaptation (`SpeakerIRRateAdapter`) reaches an imported file.
///
/// - One channel: both speakers use it (`rightTaps` nil). Two or more: channels 1 and 2 are left and right; the rest are
///   reported and ignored.
/// - WAV: PCM 16/24/32-bit, float 32/64, also `WAVE_FORMAT_EXTENSIBLE`. AIFF and AIFC: big-endian PCM 8/16/24/32-bit,
///   `fl32`, `fl64` and little-endian `sowt`.
/// - The declared latency is the index of the left channel's peak, so a delayed main lobe is compensated like the
///   built-in validation filter's.
/// Pure value code; the caller hands the filter to the engine (`replaceSpeakerIRConfiguration`).
enum SpeakerIRFileImporter {
    struct Imported: Equatable {
        var filter: SpeakerIRFilter
        var notes: [String]
    }

    enum ImportError: Error, Equatable, LocalizedError {
        case notAudioFile
        case unsupported(String)
        case empty
        case tooManyTaps(Int)
        case nonFinite

        var errorDescription: String? {
            switch self {
            case .notAudioFile: "The file is not a WAV or AIFF file."
            case .unsupported(let what): "The file format is not supported (\(what))."
            case .empty: "The file has no samples."
            case .tooManyTaps(let n): "The impulse response has \(n) samples; the limit is \(Int(N60_CONVOLUTION_MAX_TAPS))."
            case .nonFinite: "The file contains samples that are not finite numbers."
            }
        }
    }

    struct Decoded: Equatable {
        var channels: [[Float]]
        var sampleRate: Double
    }

    static func importFile(_ data: Data, name: String) throws -> Imported {
        let decoded = try decode(data)
        guard let left = decoded.channels.first, !left.isEmpty else { throw ImportError.empty }
        guard left.count <= Int(N60_CONVOLUTION_MAX_TAPS) else { throw ImportError.tooManyTaps(left.count) }
        guard decoded.channels.allSatisfy({ $0.allSatisfy(\.isFinite) }) else { throw ImportError.nonFinite }
        var notes: [String] = []
        let right = decoded.channels.count >= 2 ? decoded.channels[1] : nil
        if decoded.channels.count > 2 { notes.append("The file has \(decoded.channels.count) channels; only the first two (left and right) were used.") }
        if right == nil { notes.append("Mono file: the same response is used for both speakers.") }
        var peak = 0
        for (n, v) in left.enumerated() where abs(v) > abs(left[peak]) { peak = n }
        let filter = SpeakerIRFilter(
            name: (name as NSString).deletingPathExtension, sampleRate: decoded.sampleRate, leftTaps: left, rightTaps: right,
            declaredLatencyFrames: UInt32(min(peak, left.count - 1)))
        return Imported(filter: filter, notes: notes)
    }

    static func decode(_ data: Data) throws -> Decoded {
        let b = [UInt8](data)
        guard b.count >= 12 else { throw ImportError.notAudioFile }
        if b[0..<4].elementsEqual("RIFF".utf8), b[8..<12].elementsEqual("WAVE".utf8) { return try decodeWAV(b) }
        if b[0..<4].elementsEqual("FORM".utf8), b[8..<12].elementsEqual("AIFF".utf8) || b[8..<12].elementsEqual("AIFC".utf8) {
            return try decodeAIFF(b)
        }
        throw ImportError.notAudioFile
    }

    // MARK: WAV

    private static func decodeWAV(_ b: [UInt8]) throws -> Decoded {
        func u32(_ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 | Int(b[at + 2]) << 16 | Int(b[at + 3]) << 24 }
        func u16(_ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
        var cursor = 12
        var tag = 0, channels = 0, bits = 0, rate = 0
        while cursor + 8 <= b.count {
            let id = String(decoding: b[cursor..<cursor + 4], as: UTF8.self)
            let size = u32(cursor + 4)
            let body = cursor + 8
            if id == "fmt " {
                guard size >= 16, body + size <= b.count else { throw ImportError.notAudioFile }
                tag = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
                if tag == 0xFFFE, size >= 26 { tag = u16(body + 24) }
            } else if id == "data" {
                guard channels >= 1, rate > 0 else { throw ImportError.notAudioFile }
                let end = min(b.count, body + size)   // a truncated data chunk keeps what is there
                guard (tag == 1 && [16, 24, 32].contains(bits)) || (tag == 3 && [32, 64].contains(bits)) else {
                    throw ImportError.unsupported("WAV format \(tag), \(bits) bits")
                }
                let bytes = bits / 8, stride = bytes * channels
                let frames = (end - body) / stride
                var out = [[Float]](repeating: [Float](repeating: 0, count: frames), count: channels)
                for n in 0..<frames {
                    for c in 0..<channels {
                        let p = body + n * stride + c * bytes
                        switch (tag, bits) {
                        case (1, 16): out[c][n] = Float(Int16(truncatingIfNeeded: u16(p))) / 32_768
                        case (1, 24):
                            let v = Int32(truncatingIfNeeded: (Int(b[p]) | Int(b[p + 1]) << 8 | Int(b[p + 2]) << 16) << 8) >> 8
                            out[c][n] = Float(v) / 8_388_608
                        case (1, 32): out[c][n] = Float(Int32(truncatingIfNeeded: u32(p))) / 2_147_483_648
                        case (3, 32): out[c][n] = Float(bitPattern: UInt32(truncatingIfNeeded: u32(p)))
                        default:
                            var v: UInt64 = 0
                            for k in 0..<8 { v |= UInt64(b[p + k]) << UInt64(8 * k) }
                            out[c][n] = Float(Double(bitPattern: v))
                        }
                    }
                }
                return Decoded(channels: out, sampleRate: Double(rate))
            }
            cursor = body + size + (size & 1)
        }
        throw ImportError.notAudioFile
    }

    // MARK: AIFF and AIFC

    private static func decodeAIFF(_ b: [UInt8]) throws -> Decoded {
        func be32(_ at: Int) -> Int { Int(b[at]) << 24 | Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3]) }
        func be16(_ at: Int) -> Int { Int(b[at]) << 8 | Int(b[at + 1]) }
        let isAIFC = b[8..<12].elementsEqual("AIFC".utf8)
        var cursor = 12
        var channels = 0, bits = 0
        var rate = 0.0
        var compression = "NONE"
        while cursor + 8 <= b.count {
            let id = String(decoding: b[cursor..<cursor + 4], as: UTF8.self)
            let size = be32(cursor + 4)
            let body = cursor + 8
            if id == "COMM" {
                guard size >= 18, body + size <= b.count else { throw ImportError.notAudioFile }
                channels = be16(body); bits = be16(body + 6)
                rate = extended80(Array(b[(body + 8)..<(body + 18)]))
                if isAIFC, size >= 22 { compression = String(decoding: b[(body + 18)..<(body + 22)], as: UTF8.self) }
            } else if id == "SSND" {
                guard channels >= 1, rate > 0, size >= 8 else { throw ImportError.notAudioFile }
                let offset = be32(body)
                let start = body + 8 + offset
                let end = min(b.count, body + size)
                let little = compression == "sowt"
                let isFloat = compression == "fl32" || compression == "FL32" || compression == "fl64" || compression == "FL64"
                guard ["NONE", "none", "sowt"].contains(compression) && [8, 16, 24, 32].contains(bits)
                        || (isFloat && [32, 64].contains(bits)) else {
                    throw ImportError.unsupported("AIFF compression \(compression), \(bits) bits")
                }
                let bytes = (bits + 7) / 8, stride = bytes * channels
                guard start <= end else { throw ImportError.notAudioFile }
                let frames = (end - start) / stride
                var out = [[Float]](repeating: [Float](repeating: 0, count: frames), count: channels)
                for n in 0..<frames {
                    for c in 0..<channels {
                        let p = start + n * stride + c * bytes
                        // Assemble the sample's bytes most significant first.
                        var raw: UInt64 = 0
                        for k in 0..<bytes { raw = raw << 8 | UInt64(b[little ? p + bytes - 1 - k : p + k]) }
                        if isFloat {
                            out[c][n] = bits == 32 ? Float(bitPattern: UInt32(truncatingIfNeeded: raw)) : Float(Double(bitPattern: raw))
                        } else {
                            let shift = UInt64(64 - bits)
                            let signed = Int64(bitPattern: raw << shift) >> Int64(shift)
                            out[c][n] = Float(Double(signed) / Double(UInt64(1) << UInt64(bits - 1)))
                        }
                    }
                }
                return Decoded(channels: out, sampleRate: rate)
            }
            cursor = body + size + (size & 1)
        }
        throw ImportError.notAudioFile
    }

    /// An 80-bit IEEE extended number (AIFF's sample rate), big-endian.
    private static func extended80(_ e: [UInt8]) -> Double {
        let exponent = (Int(e[0] & 0x7F) << 8) | Int(e[1])
        var mantissa: UInt64 = 0
        for k in 2..<10 { mantissa = mantissa << 8 | UInt64(e[k]) }
        guard exponent != 0 || mantissa != 0 else { return 0 }
        let value = Double(mantissa) * pow(2, Double(exponent - 16_383 - 63))
        return e[0] & 0x80 != 0 ? -value : value
    }
}
