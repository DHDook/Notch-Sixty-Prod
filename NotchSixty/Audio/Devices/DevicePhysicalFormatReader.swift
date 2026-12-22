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
    /// The stream's physical sample rate in Hz (0 when unknown).
    var sampleRate: Double = 0

    /// True when the hardware word is a signed integer of 16 bits or fewer (Q5): the lanes that need dither.
    var needsDither: Bool { isSignedInteger && !isFloat && bitsPerChannel >= 8 && bitsPerChannel <= 16 }

    /// "16-bit integer", "24-bit integer" or "32-bit float".
    var label: String { isFloat ? "\(bitsPerChannel)-bit float" : "\(bitsPerChannel)-bit integer" }

    /// "24-bit integer · 96 kHz" (S6: the Outputs row shows the rate with the depth).
    var detailLabel: String {
        guard sampleRate > 0 else { return label }
        let khz = sampleRate / 1000
        let text = khz == khz.rounded() ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
        return "\(label) · \(text) kHz"
    }
}

/// E17 S6 (G20): one physical device inside an output route, and the graph lanes it carries. A single-device route has one
/// member at offset 0; a multi-device route (the aggregate) lists the devices in the aggregate's channel order.
struct OutputDitherMember: Equatable, Sendable {
    var deviceID: AudioDeviceID
    /// First graph lane (flattened aggregate channel) that belongs to this device.
    var laneOffset: Int
    /// Number of output channels the device contributes.
    var channelCount: Int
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
        accumulate(formats: formats, laneOffset: 0, deviceChannels: laneCount, laneCount: laneCount, into: &byBits)
        return sorted(byBits)
    }

    /// The stages for a route over several physical devices (E17 S6, G20). Each device's stream formats are mapped to its own
    /// lanes (`laneOffset` plus the device channel), so a 16-bit device in the aggregate dithers only its lanes.
    static func groups(devices: [(member: OutputDitherMember, formats: [OutputStreamFormat])], laneCount: Int) -> [OutputDitherGroup] {
        var byBits: [Int: UInt64] = [:]
        for device in devices {
            accumulate(formats: device.formats, laneOffset: device.member.laneOffset, deviceChannels: device.member.channelCount,
                       laneCount: laneCount, into: &byBits)
        }
        return sorted(byBits)
    }

    /// The members of a route: the plan's ordered devices with their lane offsets (the flattening `OutputDeviceProfile` uses).
    /// A UID with no listed device ends the list (its lanes and every later one get no dither, never a wrong one).
    static func members(orderedDeviceUIDs: [String], devices: [AudioOutputDevice]) -> [OutputDitherMember] {
        var offset = 0
        var members: [OutputDitherMember] = []
        for uid in orderedDeviceUIDs {
            guard let device = devices.first(where: { $0.uid == uid }) else { break }
            members.append(OutputDitherMember(deviceID: device.deviceID, laneOffset: offset, channelCount: Int(device.outputChannelCount)))
            offset += Int(device.outputChannelCount)
        }
        return members
    }

    private static func accumulate(
        formats: [OutputStreamFormat], laneOffset: Int, deviceChannels: Int, laneCount: Int, into byBits: inout [Int: UInt64]
    ) {
        for format in formats where format.needsDither {
            for channel in format.firstChannel..<(format.firstChannel + format.channelCount) where channel >= 0 && channel < deviceChannels {
                let lane = laneOffset + channel
                if lane < min(laneCount, 64) { byBits[format.bitsPerChannel, default: 0] |= UInt64(1) << UInt64(lane) }
            }
        }
    }

    private static func sorted(_ byBits: [Int: UInt64]) -> [OutputDitherGroup] {
        byBits.keys.sorted().map { OutputDitherGroup(bits: $0, laneMask: byBits[$0] ?? 0) }
    }

    /// The Outputs row and Diagnostics text, for example "16-bit integer · dither on (TPDF)"; nil when the formats are unknown.
    static func statusText(formats: [OutputStreamFormat], flagOn: Bool) -> String? {
        guard let first = formats.first else { return nil }
        let distinct = Set(formats.map(\.detailLabel))
        let name = distinct.count == 1 ? first.detailLabel : distinct.sorted().joined(separator: ", ")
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
                isFloat: asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                sampleRate: asbd.mSampleRate))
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
    private let members: [OutputDitherMember]
    private let laneCount: Int
    private weak var host: UnifiedGraphHost?
    private let queue = DispatchQueue(label: "com.notchsixty.dither-format", qos: .utility)
    private var listened: [(AudioObjectID, AudioObjectPropertyAddress, AudioPropertyListener)] = []
    private let reader: (AudioDeviceID) -> [OutputStreamFormat]
    private let listeners: AudioPropertyListeners
    private let streams: (AudioDeviceID) -> [AudioObjectID]

    /// Formats last read, all devices in member order (control-plane value for the UI).
    private(set) var formats: [OutputStreamFormat] = []

    /// Starts following when `e17.dither` is on. Returns the follower, or nil when the flag is off.
    @discardableResult
    static func attach(
        to host: UnifiedGraphHost, device: AudioOutputDevice, laneCount: Int,
        enabled: Bool = FeatureFlags.isEnabledProcessWide(.autoDither),
        reader: @escaping (AudioDeviceID) -> [OutputStreamFormat] = DevicePhysicalFormatReader.readOutputFormats
    ) -> OutputDitherFollower? {
        attach(to: host, members: [OutputDitherMember(deviceID: device.deviceID, laneOffset: 0, channelCount: laneCount)],
               laneCount: laneCount, enabled: enabled, reader: reader)
    }

    /// Follows every device of a route (E17 S6, G20): one device for a plain route, the plan's ordered devices for a
    /// multi-device aggregate. The device list is read once, off the audio thread.
    @discardableResult
    static func attach(
        to host: UnifiedGraphHost, routePlan: LiveNChannelOutputRoutePlan, selectedOutput: AudioOutputDevice,
        devices: () -> [AudioOutputDevice] = { (try? CoreAudioOutputDeviceCatalog().outputDevices()) ?? [] },
        enabled: Bool = FeatureFlags.isEnabledProcessWide(.autoDither),
        reader: @escaping (AudioDeviceID) -> [OutputStreamFormat] = DevicePhysicalFormatReader.readOutputFormats
    ) -> OutputDitherFollower? {
        guard enabled else { return nil }
        let laneCount = Int(host.outputChannels)
        guard routePlan.usesMultiplePhysicalDevices else {
            return attach(to: host, device: selectedOutput, laneCount: laneCount, enabled: enabled, reader: reader)
        }
        let members = OutputDitherPolicy.members(orderedDeviceUIDs: routePlan.orderedDeviceUIDs, devices: devices())
        return attach(to: host, members: members, laneCount: laneCount, enabled: enabled, reader: reader)
    }

    @discardableResult
    static func attach(
        to host: UnifiedGraphHost, members: [OutputDitherMember], laneCount: Int, enabled: Bool,
        reader: @escaping (AudioDeviceID) -> [OutputStreamFormat]
    ) -> OutputDitherFollower? {
        guard enabled else { return nil }
        let follower = OutputDitherFollower(host: host, members: members, laneCount: laneCount, reader: reader)
        host.ditherFollower = follower
        follower.refresh()
        follower.listen()
        return follower
    }

    init(
        host: UnifiedGraphHost, members: [OutputDitherMember], laneCount: Int,
        reader: @escaping (AudioDeviceID) -> [OutputStreamFormat], listeners: AudioPropertyListeners = .coreAudio,
        streams: @escaping (AudioDeviceID) -> [AudioObjectID] = DevicePhysicalFormatReader.outputStreams
    ) {
        self.listeners = listeners
        self.streams = streams
        self.host = host
        self.members = members
        self.laneCount = laneCount
        self.reader = reader
    }

    deinit { stop() }

    /// Reads the formats and republishes the stages when they differ.
    func refresh() {
        let perDevice = members.map { (member: $0, formats: reader($0.deviceID)) }
        formats = perDevice.flatMap(\.formats)
        try? host?.setDither(OutputDitherPolicy.groups(devices: perDevice, laneCount: laneCount))
    }

    /// Listens for a physical-format change on every output stream; the block runs on `queue`.
    func listen() {
        for stream in members.flatMap({ streams($0.deviceID) }) {
            let address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            let block = AudioPropertyListener { [weak self] _, _ in self?.refresh() }
            if listeners.add(stream, address, queue, block) == noErr {
                listened.append((stream, address, block))
            }
        }
    }

    func stop() {
        for (object, address, block) in listened {
            listeners.remove(object, address, queue, block)
        }
        listened.removeAll()
    }
}
