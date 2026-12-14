import Foundation

/// E17 S1: a dependency-free WAV writer for the export sets. Float 32 (the default) or PCM 24 with TPDF dither at the
/// 24-bit LSB; `WAVE_FORMAT_EXTENSIBLE` with a channel mask above two channels; refuses files over 4 GiB (RIFF's limit).
/// Pure, deterministic and off the audio thread: the dither generator is seeded, so one input gives one file.
enum WAVFileWriter {
    enum SampleFormat: Equatable, Sendable {
        case float32
        case pcm24
    }

    enum WriteError: Error, Equatable {
        case noChannels
        case lengthMismatch
        case invalidSampleRate
        case tooLarge(bytes: UInt64)
    }

    /// RIFF sizes are 32-bit: the whole file must stay below 4 GiB.
    static let maxFileBytes: UInt64 = 0xFFFF_FFFF

    /// The size of the file `data` would write; throws `tooLarge` above 4 GiB (checked before any sample is converted).
    static func fileBytes(frames: Int, channelCount: Int, format: SampleFormat) throws -> UInt64 {
        let bytesPerSample: UInt64 = format == .float32 ? 4 : 3
        let dataBytes = UInt64(frames).multipliedReportingOverflow(by: UInt64(channelCount))
        let scaled = dataBytes.partialValue.multipliedReportingOverflow(by: bytesPerSample)
        let header: UInt64 = channelCount > 2 ? 68 : 44
        guard !dataBytes.overflow, !scaled.overflow, scaled.partialValue <= maxFileBytes - header - 1 else {
            throw WriteError.tooLarge(bytes: scaled.overflow ? .max : scaled.partialValue + header)
        }
        return header + scaled.partialValue + (scaled.partialValue & 1)
    }

    /// The bytes of a WAV file for planar `channels` (all the same length).
    /// - Parameters:
    ///   - channelMask: speaker position bits for `WAVE_FORMAT_EXTENSIBLE`; nil uses the first N positions of the
    ///     standard order. Ignored for one or two channels, which use the plain format.
    ///   - seed: seed of the TPDF generator (PCM 24 only).
    static func data(
        channels: [[Float]], sampleRate: Int, format: SampleFormat = .float32,
        channelMask: UInt32? = nil, seed: UInt32 = 0x4E36_3031
    ) throws -> Data {
        guard let first = channels.first else { throw WriteError.noChannels }
        guard sampleRate > 0 else { throw WriteError.invalidSampleRate }
        let frames = first.count
        guard channels.allSatisfy({ $0.count == frames }) else { throw WriteError.lengthMismatch }
        let count = channels.count
        let bytesPerSample = format == .float32 ? 4 : 3
        let dataBytes = UInt64(frames) * UInt64(count) * UInt64(bytesPerSample)
        let extensible = count > 2
        let total = try fileBytes(frames: frames, channelCount: count, format: format)

        var out = Data()
        out.reserveCapacity(Int(total))
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        out.append(contentsOf: Array("RIFF".utf8)); put32(UInt32(total - 8)); out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("fmt ".utf8)); put32(extensible ? 40 : 16)
        let isFloat = format == .float32
        put16(extensible ? 0xFFFE : (isFloat ? 3 : 1))
        put16(UInt16(count)); put32(UInt32(sampleRate))
        put32(UInt32(sampleRate * count * bytesPerSample)); put16(UInt16(count * bytesPerSample))
        put16(UInt16(bytesPerSample * 8))
        if extensible {
            put16(22); put16(UInt16(bytesPerSample * 8))
            put32(channelMask ?? (count >= 32 ? 0xFFFF_FFFF : (UInt32(1) << UInt32(count)) - 1))
            put16(isFloat ? 3 : 1)
            // The rest of the sub-format GUID (KSDATAFORMAT_SUBTYPE_*): 0000-0010-8000-00AA00389B71.
            out.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
        }
        out.append(contentsOf: Array("data".utf8)); put32(UInt32(dataBytes))

        if isFloat {
            for frame in 0..<frames {
                for channel in channels { put32(channel[frame].bitPattern) }
            }
        } else if frames > 0 {
            // 24-bit TPDF dither and quantisation are the core's (n60_export_pcm24_tpdf, E21 S16).
            var pcm = [UInt8](repeating: 0, count: frames * count * 3)
            let flat = channels.flatMap { $0 }
            let ok: Int32 = flat.withUnsafeBufferPointer { all in
                let base = all.baseAddress!
                let pointers: [UnsafePointer<Float>?] = (0..<count).map { base + $0 * frames }
                return pointers.withUnsafeBufferPointer { p in
                    pcm.withUnsafeMutableBufferPointer {
                        n60_export_pcm24_tpdf(p.baseAddress, UInt32(count), UInt64(frames), seed, $0.baseAddress)
                    }
                }
            }
            guard ok == 1 else { throw WriteError.lengthMismatch }
            out.append(contentsOf: pcm)
        }
        if dataBytes & 1 == 1 { out.append(0) }
        return out
    }

    /// Writes the file atomically to `url` (a user-selected location; the sandbox entitlement covers it).
    static func write(
        channels: [[Float]], sampleRate: Int, format: SampleFormat = .float32,
        channelMask: UInt32? = nil, to url: URL
    ) throws {
        try data(channels: channels, sampleRate: sampleRate, format: format, channelMask: channelMask)
            .write(to: url, options: .atomic)
    }
}
