import CoreAudio
import Foundation

// E17 S6: let the user pick the device's physical format where the device offers a choice (bit depth, integer or float) at its
// current sample rate. Control plane only. Dither stays automatic (Q5, Q6): after a pick the format listener (S4) republishes
// the DITHER stages, so there is no dither control here.

/// One physical format a stream offers (`kAudioStreamPropertyAvailablePhysicalFormats`), reduced to what the picker needs.
struct OutputFormatOption: Equatable, Identifiable, Sendable {
    var streamID: UInt32
    var bitsPerChannel: Int
    var isFloat: Bool
    var isSignedInteger: Bool
    var channelsPerFrame: Int
    var bytesPerFrame: Int
    var formatFlags: UInt32
    var minimumRate: Double
    var maximumRate: Double

    var id: String { "\(streamID)-\(bitsPerChannel)-\(isFloat ? "f" : "i")-\(bytesPerFrame)" }
    var label: String { isFloat ? "\(bitsPerChannel)-bit float" : "\(bitsPerChannel)-bit integer" }

    /// True when this option is what `format` already is.
    func matches(_ format: OutputStreamFormat) -> Bool {
        format.bitsPerChannel == bitsPerChannel && format.isFloat == isFloat && format.isSignedInteger == isSignedInteger
    }
}

enum OutputFormatChoicePolicy {
    /// The options to offer for one device: the formats of the first stream that has a real choice, at `nominalRate`, one per
    /// bit depth and integer or float, 16-bit first and float last. Empty when the device offers no choice (nothing shows).
    static func choices(available: [OutputFormatOption], nominalRate: Double) -> [OutputFormatOption] {
        let usable = available.filter { $0.bitsPerChannel > 0 && nominalRate >= $0.minimumRate && nominalRate <= $0.maximumRate }
        var seen = Set<String>()
        let distinct = usable.filter { seen.insert("\($0.streamID)-\($0.bitsPerChannel)-\($0.isFloat)").inserted }
        let byStream = Dictionary(grouping: distinct, by: \.streamID)
        guard let stream = byStream.keys.sorted().first(where: { (byStream[$0] ?? []).count > 1 }) else { return [] }
        return (byStream[stream] ?? []).sorted {
            if $0.isFloat != $1.isFloat { return !$0.isFloat }
            return $0.bitsPerChannel < $1.bitsPerChannel
        }
    }

    /// The Outputs row line for the option in use, for example "Format: 24-bit integer". Nil when no option matches.
    static func selected(in choices: [OutputFormatOption], formats: [OutputStreamFormat]) -> OutputFormatOption? {
        guard let first = formats.first else { return nil }
        return choices.first { $0.matches(first) }
    }
}

/// Reads and writes the physical format through Core Audio. A protocol so the picker's tests inject a fake device.
protocol OutputFormatControlling {
    func options(deviceID: AudioDeviceID) -> [OutputFormatOption]
    /// Sets the option on its stream at `rate`. False when Core Audio refuses.
    func apply(_ option: OutputFormatOption, rate: Double) -> Bool
}

struct CoreAudioOutputFormatControl: OutputFormatControlling {
    func options(deviceID: AudioDeviceID) -> [OutputFormatOption] {
        var result: [OutputFormatOption] = []
        for stream in DevicePhysicalFormatReader.outputStreams(deviceID: deviceID) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyAvailablePhysicalFormats, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(stream, &address, 0, nil, &size) == noErr, size > 0 else { continue }
            var ranged = [AudioStreamRangedDescription](
                repeating: AudioStreamRangedDescription(), count: Int(size) / MemoryLayout<AudioStreamRangedDescription>.size)
            guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &ranged) == noErr else { continue }
            for item in ranged where item.mFormat.mFormatID == kAudioFormatLinearPCM {
                let flags = item.mFormat.mFormatFlags
                result.append(OutputFormatOption(
                    streamID: stream, bitsPerChannel: Int(item.mFormat.mBitsPerChannel),
                    isFloat: flags & kAudioFormatFlagIsFloat != 0, isSignedInteger: flags & kAudioFormatFlagIsSignedInteger != 0,
                    channelsPerFrame: Int(item.mFormat.mChannelsPerFrame), bytesPerFrame: Int(item.mFormat.mBytesPerFrame),
                    formatFlags: flags, minimumRate: item.mSampleRateRange.mMinimum, maximumRate: item.mSampleRateRange.mMaximum))
            }
        }
        return result
    }

    func apply(_ option: OutputFormatOption, rate: Double) -> Bool {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: option.formatFlags,
            mBytesPerPacket: UInt32(option.bytesPerFrame), mFramesPerPacket: 1, mBytesPerFrame: UInt32(option.bytesPerFrame),
            mChannelsPerFrame: UInt32(option.channelsPerFrame), mBitsPerChannel: UInt32(option.bitsPerChannel), mReserved: 0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(
            option.streamID, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &asbd) == noErr
    }
}
