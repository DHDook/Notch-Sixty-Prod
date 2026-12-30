import CoreAudio
import Foundation
import Security

// E36 S3b: how a transport session takes its programme from the virtual driver's ring instead of a process tap (design notes
// 2, 7 and 9). Control plane only. The sessions call `DriverCaptureSelection.shared.current` while they are built, so a source
// change is "stop the session, set the selection, build a new session" and the existing fade-out (`stop(fadeOut: true)`) and
// output-gate fade-in (`AudioStartupGatePolicy`) are the fades.
//
// Realtime: nothing here runs in a callback. The DAC callback is `N60VirtualRingOutputIOProc` (allocation: none; locks: none;
// latency: the ring prime, two callbacks or 1024 frames; rates: the DAC's, any to 384 kHz; channels: the layout's, 2 to 16;
// reset: the reader re-primes on attach, epoch change and underrun).

/// What a session needs to build the ring source. Nil `current` means the process tap, which is the default.
/// `@unchecked Sendable`: `lock` guards the request and the open source, the only state.
final class DriverCaptureSelection: @unchecked Sendable {
    struct Request {
        var plugIn: AudioObjectID
        var appGroupID: String
        var access: any DriverPluginAccess
        var mapper: any VirtualRingMapper = SystemVirtualRingMapper()
        var scheduler: any LeaseScheduler = DispatchLeaseScheduler()
        /// The rates the DAC offers; the default reads Core Audio.
        var dacRates: (AudioDeviceID, Double) -> [Double] = DriverCaptureAttachment.availableRates
        /// Whether automatic rate following is on, read at each open (a session rebuild reuses the request).
        var followsPlayerRate: () -> Bool = { false }
        /// Told of each source that opens, so a later switch of rate following reaches it.
        var didOpen: (VirtualDeviceCaptureSource) -> Void = { _ in }
    }

    static let shared = DriverCaptureSelection()

    private let lock = NSLock()
    private var request: Request?
    private weak var openSource: VirtualDeviceCaptureSource?

    var current: Request? {
        lock.lock(); defer { lock.unlock() }
        return request
    }

    func set(_ request: Request?) {
        lock.lock(); defer { lock.unlock() }
        self.request = request
    }

    func opened(_ source: VirtualDeviceCaptureSource) {
        lock.lock(); defer { lock.unlock() }
        openSource = source
    }

    /// Automatic rate following was switched: the open session's source, if any, rewrites the driver's rate list.
    func setFollowsPlayerRate(_ follows: Bool) {
        lock.lock()
        let source = openSource
        lock.unlock()
        source?.setFollowsPlayerRate(follows)
    }
}

enum DriverCaptureError: Error, LocalizedError, Equatable {
    /// The session shape cannot read the ring (a tap on another device as the programme, or a multi-device aggregate output).
    case unsupportedSession(String)
    /// E36 S12: a group of DACs the satellite path cannot serve; the driver path has no aggregate to fall back to.
    case unsupportedGroup(String)
    case unsupportedChannelCount(Int)
    /// The installed driver predates this program layout (E36 S15, G83), named so the message says which.
    case driverNeedsUpdate(String)
    case appGroupUnavailable
    case open(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedSession(let what): return "The virtual audio driver cannot feed \(what)."
        case .unsupportedGroup(let reason): return "The virtual audio driver cannot play to this group of DACs: \(reason)."
        case .driverNeedsUpdate(let name):
            return "The installed virtual audio driver is too old for a \(name) program. Update the driver, or use the default capture path for \(name)."
        case .unsupportedChannelCount(let count): return "The virtual audio driver has no \(count)-channel layout."
        case .appGroupUnavailable: return "This build has no app group for the virtual audio driver."
        case .open(let message): return "The virtual audio driver ring could not be opened: \(message)"
        }
    }
}

extension VirtualDeviceLayout {
    /// The layout that carries exactly this program's speakers, by role and never by channel count (G82).
    static func layout(carrying program: N60ProgramChannelLayout) -> VirtualDeviceLayout? {
        var program = program
        return allCases.first { candidate in
            candidate.channelCount == Int(program.channelCount) && candidate.channelLabels.allSatisfy {
                N60ProgramChannelLayoutIndexOfRole(&program, N60ProgramChannelRoleFromAudioChannelLabel($0)) >= 0
            }
        }
    }

    /// The program layout this code carries.
    var programLayout: OutputProgramLayout {
        switch self {
        case .stereo: return .stereo
        case .surround31: return .threeOne
        case .surround51: return .fiveOne
        case .surround71: return .sevenOne
        case .surround512: return .fiveOneTwo
        case .surround514: return .fiveOneFour
        case .surround714: return .sevenOneFour
        case .surround916: return .nineOneSix
        }
    }

    /// Ring channel order (protocol spec): SMPTE-style, front pair, centre, LFE, side surrounds, rear surrounds, wide pair, then
    /// top front, top middle and top rear pairs. Each is the app's own role order for the layout. The N-channel and binaural sessions resolve their program map from these labels instead of reading
    /// a device layout.
    var channelLabels: [AudioChannelLabel] {
        let base: [AudioChannelLabel] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right]
        let bed = [kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        let rear = [kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight]
        let topFront = [kAudioChannelLabel_LeftTopFront, kAudioChannelLabel_RightTopFront]
        let topMiddle = [kAudioChannelLabel_LeftTopMiddle, kAudioChannelLabel_RightTopMiddle]
        let topRear = [kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear]
        let wide = [kAudioChannelLabel_LeftWide, kAudioChannelLabel_RightWide]
        switch self {
        case .stereo: return base
        case .surround51: return base + bed
        case .surround71: return base + bed + rear
        case .surround514: return base + bed + topFront + topRear
        case .surround714: return base + bed + rear + topFront + topRear
        case .surround31: return base + [kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen]
        case .surround512: return base + bed + topMiddle
        case .surround916: return base + bed + rear + wide + topFront + topMiddle + topRear
        }
    }

    var channelDescriptions: [AudioChannelDescription] {
        channelLabels.map { label in
            var description = AudioChannelDescription()
            description.mChannelLabel = label
            return description
        }
    }

    /// What the capture IOProc is handed: interleaved Float32 at the DAC's rate. Stands in for the tap's format.
    func streamFormat(sampleRate: Double) -> AudioStreamFormatDescription {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = sampleRate
        asbd.mFormatID = kAudioFormatLinearPCM
        asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        asbd.mChannelsPerFrame = UInt32(channelCount)
        asbd.mBitsPerChannel = 32
        asbd.mBytesPerFrame = UInt32(channelCount) * 4
        asbd.mFramesPerPacket = 1
        asbd.mBytesPerPacket = asbd.mBytesPerFrame
        return AudioStreamFormatDescription(asbd)
    }
}

/// The ring and its pump for one session. The session owns the IOProcs; this owns the mapping and the steering timer.
final class DriverCaptureAttachment {
    /// The app-group id the driver and the app share (`<TeamID>.group.n60vd`), read from the app's own entitlements so no
    /// team id is written in source. Nil when the build has no such group.
    static func appGroupID(entitlementGroups: [String]? = DriverCaptureAttachment.readEntitlementGroups()) -> String? {
        entitlementGroups?.first { $0.hasSuffix("group.\(VirtualRingNaming.objectName)") && VirtualRingNaming.shmName(appGroupID: $0) != nil }
    }

    static func readEntitlementGroups() -> [String]? {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) else { return nil }
        return value as? [String]
    }

    static func availableRates(device: AudioDeviceID, current: Double) -> [Double] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [current] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ranges) == noErr else { return [current] }
        let standard: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
        var rates = Set<Double>([current])
        for range in ranges {
            if range.mMinimum == range.mMaximum { rates.insert(range.mMinimum) }
            else { for rate in standard where rate >= range.mMinimum && rate <= range.mMaximum { rates.insert(rate) } }
        }
        return rates.sorted()
    }

    let source: VirtualDeviceCaptureSource
    let layout: VirtualDeviceLayout
    /// The client data for `N60VirtualRingOutputIOProc` on the DAC.
    let outputClientData: UnsafeMutableRawPointer
    /// E31 S3: the ring prime the reader holds, in DAC frames (part of the delay the app adds on this path). Read live:
    /// it rises when the driver writes blocks larger than the base covers (E36 S9).
    var primeFrames: UInt32 { source.heldPrimeFrames ?? basePrimeFrames }
    private let basePrimeFrames: UInt32

    private init(source: VirtualDeviceCaptureSource, layout: VirtualDeviceLayout, pump: OpaquePointer, primeFrames: UInt32) {
        self.source = source
        self.layout = layout
        self.basePrimeFrames = primeFrames
        self.outputClientData = UnsafeMutableRawPointer(pump)
    }

    /// Maps the ring, moves the driver to the DAC's rate and layout, and starts steering. `clientData`, `captureProc` and
    /// `outputProc` are the session's own bridge and IOProcs; `outputClientData` is the output proc's own pointer when it is
    /// not `clientData` (the satellite tee of a DAC group, E36 S12).
    static func open(
        _ request: DriverCaptureSelection.Request, outputUID: String, outputDeviceID: AudioDeviceID, dacRate: Double,
        maxCallbackFrames: UInt32, layout: VirtualDeviceLayout, clientData: UnsafeMutableRawPointer, captureProc: AudioDeviceIOProc,
        outputProc: AudioDeviceIOProc, outputClientData: UnsafeMutableRawPointer? = nil
    ) throws -> DriverCaptureAttachment {
        let source = VirtualDeviceCaptureSource(mapper: request.mapper, access: request.access)
        let callbackFrames = Swift.max(maxCallbackFrames, 64)
        let configuration = VirtualDeviceCaptureSource.Configuration(
            outputUID: outputUID, dacRate: dacRate, dacRates: request.dacRates(outputDeviceID, dacRate), layout: layout,
            maxCallbackFrames: callbackFrames, appGroupID: request.appGroupID, plugIn: request.plugIn,
            followsPlayerRate: request.followsPlayerRate())
        do {
            try source.open(configuration, clientData: clientData, captureProc: captureProc, outputProc: outputProc,
                            outputClientData: outputClientData)
        } catch VirtualDeviceCaptureSource.OpenError.layoutNeedsDriverUpdate {
            throw DriverCaptureError.driverNeedsUpdate(layout.programLayout.displayName)
        } catch {
            throw DriverCaptureError.open(String(describing: error))
        }
        guard let pump = source.pump else { throw DriverCaptureError.open("no pump") }
        source.startSteering(scheduler: request.scheduler)
        request.didOpen(source)
        return DriverCaptureAttachment(
            source: source, layout: layout, pump: pump,
            primeFrames: VirtualDeviceCaptureSource.primeFrames(maxCallbackFrames: callbackFrames))
    }

    /// E36 S8: see `VirtualDeviceCaptureSource.setForwardGain`.
    func setForwardGain(_ gain: Double?) { source.setForwardGain(gain) }

    /// E36 S8b (G30): the forward follows the session's output channel map. Call before the DAC IOProc starts.
    func setForwardRoutes(_ routes: [n60_vd_forward_route]) { source.setForwardRoutes(routes) }

    /// The session has already stopped its IOProc.
    func close() { source.close() }

    /// Forward routes for a stereo or headphone session (core `n60_vd_forward_routes_speaker`): the full-range left and
    /// right routes of `map`, or the front pair to channels 0 and 1 of `outputChannels` without one.
    static func speakerForwardRoutes(map: N60SameDeviceOutputMap?, outputChannels: UInt32) -> [n60_vd_forward_route] {
        var routes = [n60_vd_forward_route](repeating: n60_vd_forward_route(), count: Int(N60_VD_FORWARD_MAX_ROUTES))
        let count = routes.withUnsafeMutableBufferPointer { buffer -> UInt32 in
            if var map {
                return n60_vd_forward_routes_speaker(&map, outputChannels, buffer.baseAddress!, UInt32(buffer.count))
            }
            return n60_vd_forward_routes_speaker(nil, outputChannels, buffer.baseAddress!, UInt32(buffer.count))
        }
        return Array(routes.prefix(Int(count)))
    }

    /// Keeps the routes into one DAC's channels of a flattened group, renumbered from 0 (core `n60_vd_forward_routes_window`).
    static func forwardRoutes(_ routes: [n60_vd_forward_route], window firstChannel: UInt32,
                              channelCount: UInt32) -> [n60_vd_forward_route] {
        var routes = routes
        let count = routes.withUnsafeMutableBufferPointer { buffer -> UInt32 in
            guard let base = buffer.baseAddress else { return 0 }
            return n60_vd_forward_routes_window(base, UInt32(buffer.count), firstChannel, channelCount)
        }
        return Array(routes.prefix(Int(count)))
    }

    /// Forward routes for an N-channel session (core `n60_vd_forward_routes_nchannel`): each ring role to the physical
    /// channel the graph maps it to; roles split into ways and sub outputs get nothing.
    static func nChannelForwardRoutes(ringLayout: N60ProgramChannelLayout, programLayout: N60ProgramChannelLayout,
                                      map: N60LiveNChannelOutputMap) -> [n60_vd_forward_route] {
        var ring = ringLayout, program = programLayout, outputMap = map
        var routes = [n60_vd_forward_route](repeating: n60_vd_forward_route(), count: Int(N60_VD_FORWARD_MAX_ROUTES))
        let count = routes.withUnsafeMutableBufferPointer { buffer in
            n60_vd_forward_routes_nchannel(&ring, &program, &outputMap, buffer.baseAddress!, UInt32(buffer.count))
        }
        return Array(routes.prefix(Int(count)))
    }
}
