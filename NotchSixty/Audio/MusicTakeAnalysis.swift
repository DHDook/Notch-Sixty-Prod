import AVFoundation
import Foundation

/// E38 S38 (design note I16): Swift shells over the core's music-take maths. Swift gathers the inputs (file decoding is I/O),
/// calls `n60_measure_*` and shows the result; the mixing, resampling, level matching and the dual-channel FFT estimate all
/// run in the core.

/// Why a music take was refused, in words a person can act on.
enum MusicTakeRefusal: Error, Equatable, LocalizedError {
    case noDelay
    case tooNoisy(noisyBands: Int, validBands: Int)
    case fileUnreadable(name: String)
    case fileOutsideGrant(name: String)
    case fileSilent(name: String)
    case fileTooShort(name: String, seconds: Double)
    case coreFailure(Int32)

    var errorDescription: String? {
        switch self {
        case .noDelay:
            "The microphone did not pick up the music loudly enough to find its delay. Turn the microphone up, move it closer to the speaker, or measure when the room is quieter."
        case .tooNoisy(let noisy, let valid):
            "The room is too noisy for a music measurement: the microphone signal sat within 10 dB of the room noise in \(noisy) of \(valid) bands. Measure when the room is quieter or raise the level."
        case .fileUnreadable(let name): "\(name) could not be read as audio."
        case .fileOutsideGrant(let name):
            "Notch Sixty is not allowed to read \(name). Choose the file again with the Choose file button so macOS grants access."
        case .fileSilent(let name): "\(name) is silent in the chosen section."
        case .fileTooShort(let name, let seconds):
            "\(name) has only \(String(format: "%.1f", seconds)) s from the chosen start; a music take needs at least \(Int(MusicTakeSettings.minimumSeconds)) s."
        case .coreFailure(let code): "The analysis failed (core code \(code))."
        }
    }
}

enum MusicTakeSource: Equatable, Sendable {
    case pink
    case file(URL)

    var displayName: String {
        switch self {
        case .pink: "Pink noise"
        case .file(let url): url.lastPathComponent
        }
    }
}

struct MusicTakeSettings: Equatable, Sendable {
    static let minimumSeconds = 10.0
    static let maximumSeconds = 60.0
    static let defaultSeconds = 30.0
    /// Silence before the take: 3 s of room noise for the noise spectrum (design note I16, 3).
    static let prerollSeconds = 3.0
    /// Room decay left after the track ends.
    static let tailSeconds = 1.5
    /// The series cap (design note I16, 4).
    static let peakCapDBFS = -6.0
    static let pinkSeed: UInt64 = 0x4E36_3053

    var source: MusicTakeSource = .pink
    var startSeconds = 0.0
    var durationSeconds = defaultSeconds
    /// The room measurement's sweep level, dBFS peak; the track's RMS is matched to that sweep's RMS.
    var sweepLevelDBFS = -18.0
}

/// A decoded section of a file: interleaved float32.
struct MusicFileSection: Equatable, Sendable {
    var interleaved: [Float]
    var channels: Int
    var sampleRate: Double
}

protocol MusicFileReading: Sendable {
    /// Reads `durationSeconds` from `startSeconds`, or fewer when the file ends first. Throws `MusicTakeRefusal`.
    func read(url: URL, startSeconds: Double, durationSeconds: Double) throws -> MusicFileSection
}

/// AVAudioFile decoding. A file chosen with the open panel carries a security scope; one outside the sandbox grant is refused.
struct AVMusicFileReader: MusicFileReading {
    func read(url: URL, startSeconds: Double, durationSeconds: Double) throws -> MusicFileSection {
        let name = url.lastPathComponent
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw MusicTakeRefusal.fileOutsideGrant(name: name) }
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true) } catch {
            throw MusicTakeRefusal.fileUnreadable(name: name)
        }
        let format = file.processingFormat
        let rate = format.sampleRate
        let first = AVAudioFramePosition(max(0, startSeconds) * rate)
        guard first < file.length else { throw MusicTakeRefusal.fileTooShort(name: name, seconds: 0) }
        let wanted = AVAudioFrameCount(min(Double(file.length - first), durationSeconds * rate))
        file.framePosition = first
        guard wanted > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: wanted) else {
            throw MusicTakeRefusal.fileUnreadable(name: name)
        }
        do { try file.read(into: buffer, frameCount: wanted) } catch { throw MusicTakeRefusal.fileUnreadable(name: name) }
        let channels = Int(format.channelCount)
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { throw MusicTakeRefusal.fileUnreadable(name: name) }
        let count = Int(buffer.frameLength) * channels
        return MusicFileSection(
            interleaved: Array(UnsafeBufferPointer(start: data[0], count: count)), channels: channels, sampleRate: rate)
    }
}

/// The buffer a take plays, and what was done to it.
struct MusicTakeProgram: Equatable, Sendable {
    var samples: [Float]
    var sampleRate: Double
    var levelGainDB: Double
    var sourceName: String
}

enum MusicTakeSourceBuilder {
    /// Builds the exact played reference: the source at the device rate, mono, level-matched and peak-capped, by the core.
    static func build(settings: MusicTakeSettings, deviceRate: Double, reader: MusicFileReading) throws -> MusicTakeProgram {
        let name = settings.source.displayName
        var samples: [Float]
        switch settings.source {
        case .pink:
            let count = Int((deviceRate * settings.durationSeconds).rounded(.down))
            samples = [Float](repeating: 0, count: count)
            var produced: UInt64 = 0
            let status = samples.withUnsafeMutableBufferPointer {
                n60_measure_music_pink(deviceRate, settings.durationSeconds, MusicTakeSettings.pinkSeed, $0.baseAddress,
                                       UInt64(count), &produced)
            }
            guard status == N60_MEASURE_OK else { throw MusicTakeRefusal.coreFailure(status) }
        case .file(let url):
            let section = try reader.read(url: url, startSeconds: settings.startSeconds, durationSeconds: settings.durationSeconds)
            let frames = section.interleaved.count / max(1, section.channels)
            if Double(frames) / section.sampleRate < MusicTakeSettings.minimumSeconds {
                throw MusicTakeRefusal.fileTooShort(name: name, seconds: Double(frames) / section.sampleRate)
            }
            var mono = [Float](repeating: 0, count: frames)
            var status = section.interleaved.withUnsafeBufferPointer { input in
                mono.withUnsafeMutableBufferPointer {
                    n60_measure_mix_to_mono(input.baseAddress, UInt64(frames), UInt32(section.channels), $0.baseAddress)
                }
            }
            guard status == N60_MEASURE_OK else { throw MusicTakeRefusal.coreFailure(status) }
            let capacity = n60_measure_resample_count(UInt64(frames), section.sampleRate, deviceRate)
            samples = [Float](repeating: 0, count: Int(capacity))
            var produced: UInt64 = 0
            status = mono.withUnsafeBufferPointer { input in
                samples.withUnsafeMutableBufferPointer {
                    n60_measure_resample(input.baseAddress, UInt64(frames), section.sampleRate, deviceRate, $0.baseAddress,
                                         capacity, &produced)
                }
            }
            guard status == N60_MEASURE_OK else { throw MusicTakeRefusal.coreFailure(status) }
            samples.removeLast(samples.count - Int(produced))
        }
        var gain = 0.0
        let status = samples.withUnsafeMutableBufferPointer {
            n60_measure_music_level_match($0.baseAddress, UInt64($0.count), settings.sweepLevelDBFS,
                                          MusicTakeSettings.peakCapDBFS, &gain)
        }
        if status == N60_MEASURE_ERR_ARGUMENT, case .file = settings.source { throw MusicTakeRefusal.fileSilent(name: name) }
        guard status == N60_MEASURE_OK else { throw MusicTakeRefusal.coreFailure(status) }
        return MusicTakeProgram(samples: samples, sampleRate: deviceRate, levelGainDB: gain, sourceName: name)
    }
}

/// The estimate a music take gives.
struct MusicTakeAnalysis: Equatable, Sendable {
    /// The response on a 1/24-octave grid (the core reduces the Welch bins onto it); the phase is in the impulse response.
    var frequenciesHz: [Double]
    var magnitudeDB: [Double]
    var impulseResponse: [Float]
    var confidence: MusicTakeConfidence
}

enum MusicTakeAnalyzer {
    /// Runs the core's dual-channel FFT estimator. `capture` is the whole microphone capture, whose first `prerollFrames`
    /// are the silent pre-roll; `knownDelaySamples` is the loopback delay when a loopback reference is wired (G141), nil to
    /// search. Maps the core's refusals to `MusicTakeRefusal`. Off the main actor.
    static func analyse(
        program: MusicTakeProgram, capture: [Float], prerollFrames: Int, knownDelaySamples: Double?,
        microphoneCalibration: RoomCorrectionMicrophoneCalibration?
    ) throws -> MusicTakeAnalysis {
        var params = n60_measure_dualfft_params()
        n60_measure_dualfft_defaults(program.sampleRate, &params)
        var handle: OpaquePointer?
        let status = program.samples.withUnsafeBufferPointer { reference in
            capture.withUnsafeBufferPointer { mic in
                n60_measure_dualfft_analyse(
                    &params, reference.baseAddress, UInt64(reference.count), mic.baseAddress, UInt64(mic.count),
                    UInt64(prerollFrames), knownDelaySamples ?? -1, &handle)
            }
        }
        defer { if let handle { n60_measure_dualfft_destroy(handle) } }
        var info = n60_measure_dualfft_info()
        info.struct_size = UInt32(MemoryLayout<n60_measure_dualfft_info>.size)
        if let handle { _ = n60_measure_dualfft_info_get(handle, &info) }
        switch status {
        case N60_MEASURE_OK: break
        case N60_MEASURE_ERR_NO_DELAY: throw MusicTakeRefusal.noDelay
        case N60_MEASURE_ERR_TOO_NOISY:
            throw MusicTakeRefusal.tooNoisy(noisyBands: Int(info.noisy_bands), validBands: Int(info.valid_bands))
        default: throw MusicTakeRefusal.coreFailure(status)
        }
        guard let handle else { throw MusicTakeRefusal.coreFailure(status) }
        let bins = Int(info.bins)
        var hz = [Double](repeating: 0, count: bins)
        var db = [Double](repeating: 0, count: bins)
        let responseStatus = hz.withUnsafeMutableBufferPointer { h in
            db.withUnsafeMutableBufferPointer { d in
                n60_measure_dualfft_response(handle, h.baseAddress, d.baseAddress, nil, nil, nil, UInt64(bins))
            }
        }
        guard responseStatus == N60_MEASURE_OK else { throw MusicTakeRefusal.coreFailure(responseStatus) }
        var ir = [Float](repeating: 0, count: Int(info.frame_size))
        let irStatus = ir.withUnsafeMutableBufferPointer { n60_measure_dualfft_ir(handle, $0.baseAddress, UInt64($0.count)) }
        guard irStatus == N60_MEASURE_OK else { throw MusicTakeRefusal.coreFailure(irStatus) }
        // Reduce the dense Welch bins to a 1/24-octave grid from 20 Hz to the lower of 20 kHz and 0.45 fs (the core's grid).
        let top = min(20_000.0, 0.45 * program.sampleRate)
        let grid = [Double](unsafeUninitializedCapacity: Int(n60_measure_log_grid(20, top, 24, nil, 0))) { buffer, count in
            count = Int(n60_measure_log_grid(20, top, 24, buffer.baseAddress, UInt64(buffer.count)))
        }
        var gridDB = [Double](repeating: 0, count: grid.count)
        var gridHz = [Double](repeating: 0, count: grid.count)
        let written = hz.withUnsafeBufferPointer { f in
            db.withUnsafeBufferPointer { m in
                grid.withUnsafeBufferPointer { g in
                    gridHz.withUnsafeMutableBufferPointer { outF in
                        gridDB.withUnsafeMutableBufferPointer { outM in
                            n60_measure_reduce_to_grid(
                                f.baseAddress, m.baseAddress, UInt64(bins), g.baseAddress, UInt64(g.count), 24, outF.baseAddress,
                                outM.baseAddress)
                        }
                    }
                }
            }
        }
        guard written == UInt64(grid.count) else { throw MusicTakeRefusal.coreFailure(N60_MEASURE_ERR_ARGUMENT) }
        if let microphoneCalibration {
            for index in gridHz.indices {
                do { gridDB[index] += try microphoneCalibration.gainDB(at: gridHz[index]) } catch {
                    throw MusicTakeRefusal.coreFailure(N60_MEASURE_ERR_ARGUMENT)
                }
            }
        }
        let ranges = withUnsafeBytes(of: info.ranges) { raw in
            raw.bindMemory(to: n60_measure_dualfft_range.self).prefix(Int(info.range_count))
                .map { MusicTakeConfidence.MusicTakeRange(lowHz: $0.low_hz, highHz: $0.high_hz) }
        }
        let confidence = MusicTakeConfidence(
            confidentRanges: ranges, sourceName: program.sourceName,
            durationSeconds: Double(program.samples.count) / program.sampleRate, frameSize: Int(info.frame_size),
            framesUsed: Int(info.frames_used), delaySamples: info.delay_samples, removedSamples: Int(info.removed_samples),
            driftPPM: info.drift_ppm, driftCorrected: info.drift_corrected != 0,
            noiseDuringTake: info.verdict & UInt32(N60_DUALFFT_VERDICT_NOISE_DURING) != 0, burstSeconds: info.burst_seconds,
            levelGainDB: program.levelGainDB)
        return MusicTakeAnalysis(
            frequenciesHz: gridHz, magnitudeDB: gridDB, impulseResponse: ir, confidence: confidence)
    }
}
