import Foundation

/// E38 I13: the user's output buffer size. Auto (default) targets a fixed time; a fixed size is one of
/// `OutputBufferPolicy.fixedSizes`. Stored as frames, 0 meaning Auto.
enum OutputBufferPreference: Hashable, Sendable {
    case auto
    case fixed(UInt32)

    init(storedFrames: Int) {
        if storedFrames > 0, OutputBufferPolicy.fixedSizes.contains(UInt32(clamping: storedFrames)) {
            self = .fixed(UInt32(storedFrames))
        } else {
            self = .auto
        }
    }

    var storedFrames: Int {
        switch self {
        case .auto: return 0
        case let .fixed(frames): return Int(frames)
        }
    }
}

/// The sizing rule (pure; no audio is processed here). Auto aims at 512 frames at 48 kHz, 10.67 ms ("about
/// 10.7 ms"): the smallest power of two that holds at least that time, then clamped to the device range. That
/// gives 512 at 44.1/48 kHz, 1024 at 88.2/96, 2048 at 176.4/192 and 4096 at 352.8/384.
enum OutputBufferPolicy {
    static let fixedSizes: [UInt32] = [64, 128, 256, 512, 1024, 2048, 4096]
    /// Frames per second of the Auto target: 512 frames at 48 kHz is the same time as `rate / 93.75` frames.
    static let autoFramesPerHertz = 512.0 / 48_000.0

    struct Resolution: Equatable {
        /// What was asked for after Auto was resolved (before the device range was applied).
        var requested: UInt32
        /// The size to set.
        var frames: UInt32
        /// True when the device range moved the request.
        var clamped: Bool { requested != frames }
    }

    /// The sizes of `fixedSizes` the device accepts.
    static func availableSizes(range: ClosedRange<UInt32>) -> [UInt32] {
        fixedSizes.filter { range.contains($0) }
    }

    /// The Auto size before clamping.
    static func autoTarget(sampleRate: Double) -> UInt32 {
        guard sampleRate.isFinite, sampleRate > 0 else { return 512 }
        let wanted = sampleRate * autoFramesPerHertz * (1 - 1e-9)
        var frames: UInt32 = 1
        while Double(frames) < wanted, frames < (1 << 20) { frames <<= 1 }
        return frames
    }

    static func resolve(_ preference: OutputBufferPreference, sampleRate: Double, range: ClosedRange<UInt32>) -> Resolution {
        let requested: UInt32
        switch preference {
        case .auto: requested = autoTarget(sampleRate: sampleRate)
        case let .fixed(frames): requested = frames
        }
        return Resolution(requested: requested, frames: min(max(requested, range.lowerBound), range.upperBound))
    }

    /// Other sizes to try, nearest first (by ratio), when the device refuses `size`.
    static func fallbackOrder(from size: UInt32, range: ClosedRange<UInt32>) -> [UInt32] {
        availableSizes(range: range).filter { $0 != size }.sorted {
            let a = abs(log2(Double($0) / Double(size))), b = abs(log2(Double($1) / Double(size)))
            return a == b ? $0 < $1 : a < b
        }
    }

    static func milliseconds(frames: UInt32, sampleRate: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return Double(frames) / sampleRate * 1_000
    }

    /// "1024 · 10.7 ms"
    static func label(frames: UInt32, sampleRate: Double) -> String {
        String(format: "%u · %.1f ms", frames, milliseconds(frames: frames, sampleRate: sampleRate))
    }
}

/// What Settings shows for the selected output.
struct OutputBufferSettingsState: Equatable {
    var sampleRate: Double
    var choices: [UInt32]
    /// Size the Auto rule gives now.
    var autoFrames: UInt32
    /// Size in use on the device now, if known.
    var currentFrames: UInt32?
    /// Set when the size in use is not the one asked for.
    var note: String?
}
