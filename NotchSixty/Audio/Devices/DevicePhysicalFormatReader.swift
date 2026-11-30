import CoreAudio
import Foundation

// E17 S4 (design note 11): what the device's output streams really are, so the output can dither when the hardware takes
// 16-bit integers (or fewer). Control plane only; nothing here runs on an audio thread.

/// One output stream's physical format (`kAudioStreamPropertyPhysicalFormat`) and the device channels it carries.
struct OutputStreamFormat: Equatable, Sendable {
    /// Zero-based device channel of the stream's first channel (`kAudioStreamPropertyStartingChannel` minus one).
    var firstChannel: Int
    var channelCount: Int
    var bitsPerChannel: Int
    var isSignedInteger: Bool
    var isFloat: Bool

    /// True when the hardware word is a signed integer of 16 bits or fewer (Q5): the lanes that need dither.
    var needsDither: Bool { isSignedInteger && !isFloat && bitsPerChannel >= 8 && bitsPerChannel <= 16 }

    /// "16-bit integer", "24-bit integer" or "32-bit float".
    var label: String { isFloat ? "\(bitsPerChannel)-bit float" : "\(bitsPerChannel)-bit integer" }
}

/// One DITHER stage to publish: the bit depth and the output lanes it covers.
struct OutputDitherGroup: Equatable, Sendable {
    var bits: Int
    var laneMask: UInt64
}

enum OutputDitherPolicy {
    /// First stage id for DITHER stages; one per distinct bit depth (a device rarely mixes depths).
    static let stageIdBase: UInt32 = 0x4449_0000

    /// The stages for a device. A lane gets dither when its device channel (lane c = device channel c) sits on a stream
    /// that `needsDither`. Lanes beyond 64 and channels no stream covers are left alone. Sorted by bit depth.
    static func groups(formats: [OutputStreamFormat], laneCount: Int) -> [OutputDitherGroup] {
        var byBits: [Int: UInt64] = [:]
        for format in formats where format.needsDither {
            for channel in format.firstChannel..<(format.firstChannel + format.channelCount) where channel >= 0 && channel < min(laneCount, 64) {
                byBits[format.bitsPerChannel, default: 0] |= UInt64(1) << UInt64(channel)
            }
        }
        return byBits.keys.sorted().map { OutputDitherGroup(bits: $0, laneMask: byBits[$0] ?? 0) }
    }

    /// The Outputs row and Diagnostics text, for example "16-bit integer · dither on (TPDF)"; nil when the formats are unknown.
    static func statusText(formats: [OutputStreamFormat], flagOn: Bool) -> String? {
        guard let first = formats.first else { return nil }
        let distinct = Set(formats.map(\.label))
        let name = distinct.count == 1 ? first.label : distinct.sorted().joined(separator: ", ")
        let dithered = formats.contains(where: \.needsDither) && flagOn
        return dithered ? "\(name) · dither on (TPDF)" : name
    }
}

enum DevicePhysicalFormatReader {
    /// Reads every output stream of `deviceID`. Never throws: an unreadable property gives an empty list (no dither).
    static func readOutputFormats(deviceID: AudioDeviceID) -> [OutputStreamFormat] {
        var formats: [OutputStreamFormat] = []
        for stream in outputStreams(deviceID: deviceID) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &asbd) == noErr else { continue }
            var startAddress = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyStartingChannel, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var start: UInt32 = 1
            var startSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(stream, &startAddress, 0, nil, &startSize, &start)
            guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBitsPerChannel > 0 else { continue }
            formats.append(OutputStreamFormat(
                firstChannel: Int(max(start, 1)) - 1, channelCount: Int(asbd.mChannelsPerFrame),
                bitsPerChannel: Int(asbd.mBitsPerChannel),
                isSignedInteger: asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                isFloat: asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0))
        }
        return formats
    }

    static func outputStreams(deviceID: AudioDeviceID) -> [AudioStreamID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
}

/// Keeps one graph host's DITHER stages in step with the device it plays to. A change of a stream's physical format
/// rebuilds the snapshot through `UnifiedGraphHost.setDither` (a faded publish); the transport is not restarted.
/// Owned by the host (`UnifiedGraphHost.ditherFollower`), so it ends when the host is released.
final class OutputDitherFollower {
    private let deviceID: AudioDeviceID
    private let laneCount: Int
    private weak var host: UnifiedGraphHost?
    private let queue = DispatchQueue(label: "com.notchsixty.dither-format", qos: .utility)
    private var listened: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let reader: (AudioDeviceID) -> [OutputStreamFormat]

    /// Formats last read (control-plane value for the UI).
    private(set) var formats: [OutputStreamFormat] = []

    /// Starts following when `e17.dither` is on. Returns the follower, or nil when the flag is off.
    @discardableResult
    static func attach(
        to host: UnifiedGraphHost, device: AudioOutputDevice, laneCount: Int,
        enabled: Bool = FeatureFlags.isEnabledProcessWide(.autoDither),
        reader: @escaping (AudioDeviceID) -> [OutputStreamFormat] = DevicePhysicalFormatReader.readOutputFormats
    ) -> OutputDitherFollower? {
        guard enabled else { return nil }
        let follower = OutputDitherFollower(host: host, deviceID: device.deviceID, laneCount: laneCount, reader: reader)
        host.ditherFollower = follower
        follower.refresh()
        follower.listen()
        return follower
    }

    init(host: UnifiedGraphHost, deviceID: AudioDeviceID, laneCount: Int, reader: @escaping (AudioDeviceID) -> [OutputStreamFormat]) {
        self.host = host
        self.deviceID = deviceID
        self.laneCount = laneCount
        self.reader = reader
    }

    deinit { stop() }

    /// Reads the formats and republishes the stages when they differ.
    func refresh() {
        let read = reader(deviceID)
        formats = read
        try? host?.setDither(OutputDitherPolicy.groups(formats: read, laneCount: laneCount))
    }

    private func listen() {
        for stream in DevicePhysicalFormatReader.outputStreams(deviceID: deviceID) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
            if AudioObjectAddPropertyListenerBlock(stream, &address, queue, block) == noErr {
                listened.append((stream, address, block))
            }
        }
    }

    func stop() {
        for (object, address, block) in listened {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
        listened.removeAll()
    }
}
