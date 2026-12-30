import CoreAudio
import Foundation

// E36 S3: the app side of the driver's programme transport (transport A, G1 closed 23 Nov 2026): a read-only mapping of the
// driver's shared-memory ring, read from the DAC's own callback. There is no input stream, so macOS shows no capture
// indicator and asks for no microphone permission. Everything in this file is control plane: it maps, attaches, writes the
// protocol properties and steers the clock on a timer. The realtime part is `N60VirtualRingPump` and `n60/vd_ring.h`.
//
// Rates: the source follows the DAC's rate (any, to 384 kHz). The driver keeps its rate while that rate is in the list it is
// given, so open first writes the DAC's rate alone (which moves it there), and offers the DAC's other rates only while
// automatic rate following is on. A ring at another rate than the DAC's plays as silence (N60VirtualRingPump).
// Channels: the ring carries the layout's channels; the stereo bridge takes the first two (surround folding is S6b).
// Reset: `close()` stops steering, destroys the pump, then unmaps, in that order.

/// The layouts the driver offers, as the codes in the protocol header. Two have eight channels (7.1 and 5.1.2), so a layout
/// is always passed as itself, never chosen from a channel count.
enum VirtualDeviceLayout: UInt32, CaseIterable, Sendable {
    case stereo = 1, surround51, surround71, surround514, surround714
    case surround31, surround512, surround916

    /// E36 S15 (G83): the codes added after the first installed drivers, which refuse them.
    var needsNewerDriver: Bool { rawValue > N60_VD_LAYOUT_7_1_4 }

    var channelCount: Int {
        switch self {
        case .stereo: return 2
        case .surround51: return 6
        case .surround71: return 8
        case .surround514: return 10
        case .surround714: return 12
        case .surround31: return 4
        case .surround512: return 8
        case .surround916: return 16
        }
    }
}

/// Where the ring lives. POSIX shared-memory names are limited to 31 characters, and a sandboxed app may only open names
/// that start with its app-group id, so the id has to be short (`<TeamID>.group.n60vd` is 22).
enum VirtualRingNaming {
    static let objectName = "n60vd"
    static let maxLength = 31

    static func shmName(appGroupID: String) -> String? {
        let name = "\(appGroupID)/\(objectName)"
        return !appGroupID.isEmpty && name.utf8.count <= maxLength ? name : nil
    }
}

/// The virtual device must never be the app's own output: the app would play into the device it reads from.
enum VirtualDeviceOutputGuard {
    static func refuses(outputUID: String, virtualDeviceUID: String = N60_VD_DEVICE_UID) -> Bool {
        outputUID == virtualDeviceUID
    }
}

/// A mapped ring. Production maps shared memory; tests hand over plain memory.
protocol VirtualRingMapping: AnyObject {
    var base: UnsafeRawPointer { get }
    var bytes: Int { get }
}

enum VirtualRingMapError: Error, Equatable {
    /// errno from the mapping call. ENOENT means no driver is publishing a ring.
    case unavailable(Int32)
}

protocol VirtualRingMapper {
    func map(name: String) -> Result<any VirtualRingMapping, VirtualRingMapError>
}

struct SystemVirtualRingMapper: VirtualRingMapper {
    private final class Mapping: VirtualRingMapping {
        let base: UnsafeRawPointer
        let bytes: Int
        init(base: UnsafeRawPointer, bytes: Int) { self.base = base; self.bytes = bytes }
        deinit { N60VirtualRingUnmap(base, bytes) }
    }

    func map(name: String) -> Result<any VirtualRingMapping, VirtualRingMapError> {
        var base: UnsafeRawPointer?
        var bytes = 0
        let code = N60VirtualRingMapShm(name, &base, &bytes)
        guard code == 0, let base else { return .failure(.unavailable(code)) }
        return .success(Mapping(base: base, bytes: bytes))
    }
}

/// Writes the protocol properties of E36 S3 (value encodings in `docs/VIRTUAL_DEVICE_PROTOCOL.md`).
struct DriverControlWriter {
    let access: any DriverPluginAccess

    /// The scalar is clamped to 1 +- 0.001 before it is written.
    @discardableResult
    func writeClockScalar(plugIn: AudioObjectID, _ scalar: Double) -> OSStatus {
        let limit = Double(N60_VD_CLOCK_SCALAR_MAX_PPM) * 1e-6
        var value = Swift.min(Swift.max(scalar, 1 - limit), 1 + limit)
        return access.writeData(object: plugIn, selector: N60_VD_PROP_CLOCK_SCALAR, data: withUnsafeBytes(of: &value) { Data($0) })
    }

    /// Ascending, at most `N60_VD_MAX_DAC_RATES` entries. A one-entry list pins the device to that rate.
    @discardableResult
    func writeDACRates(plugIn: AudioObjectID, _ rates: [Double]) -> OSStatus {
        let list = Array(Set(rates.filter { $0 > 0 }).sorted().prefix(Int(N60_VD_MAX_DAC_RATES)))
        guard !list.isEmpty else { return kAudioHardwareIllegalOperationError }
        let data = list.withUnsafeBytes { Data($0) }
        return access.writeData(object: plugIn, selector: N60_VD_PROP_DAC_RATES, data: data)
    }

    @discardableResult
    func writeLayout(plugIn: AudioObjectID, _ layout: VirtualDeviceLayout) -> OSStatus {
        var code = layout.rawValue
        return access.writeData(object: plugIn, selector: N60_VD_PROP_LAYOUT, data: withUnsafeBytes(of: &code) { Data($0) })
    }
}

/// The driver path's capture source. It has no capture device: the DAC's callback reads the ring directly, so
/// `captureDeviceID` is always unknown.
/// `@unchecked Sendable`: `lock` guards every mutable field (the steering timer runs on its own queue); `mapper` and `control`
/// are immutable and hold no state.
final class VirtualDeviceCaptureSource: CaptureSource, @unchecked Sendable {
    enum OpenError: Error, Equatable {
        /// The selected output is the virtual device itself.
        case outputIsVirtualDevice
        case ringNameInvalid
        case ringUnavailable(Int32)
        case ringInvalid(Int32)
        case controlFailed(OSStatus)
        /// The installed driver predates this layout's code.
        case layoutNeedsDriverUpdate
        case alreadyOpen
    }

    struct Configuration {
        var outputUID: String
        /// The DAC's current rate and every rate it offers (`offeredRates` is what the driver is left with).
        var dacRate: Double
        var dacRates: [Double]
        var layout: VirtualDeviceLayout = .stereo
        /// Largest callback the DAC asks for; the reader prime level is two of these or 1024 frames, whichever is more.
        var maxCallbackFrames: UInt32 = 4096
        var appGroupID: String
        var plugIn: AudioObjectID
        /// Automatic rate following: on offers players every DAC rate, off only the DAC's current one.
        var followsPlayerRate = false

        /// The list the driver is left with. Rates above the supported maximum are not offered.
        var offeredRates: [Double] {
            guard followsPlayerRate else { return [dacRate] }
            return dacRates.filter { $0 <= RateCapacity.supportedMaximumSampleRate } + [dacRate]
        }
    }

    private let mapper: any VirtualRingMapper
    private let control: DriverControlWriter
    private let lock = NSLock()
    private var mapping: (any VirtualRingMapping)?
    private var plugIn = AudioObjectID(kAudioObjectUnknown)
    private var steerTimer: (any LeaseTimer)?
    private var steer = n60_vd_steer()
    private var previousSum: UInt64 = 0
    private var previousSamples: UInt64 = 0
    private var openPump: OpaquePointer?
    private var clockScalar = 1.0
    private var clockScalarStatus: OSStatus = noErr
    private var openConfiguration: Configuration?

    /// The ring reader while the source is open (the IOProc's client data). It lives until `close`.
    var pump: OpaquePointer? { lock.lock(); defer { lock.unlock() }; return openPump }
    /// The last clock scalar steered to, and what the driver answered.
    var lastScalar: Double { lock.lock(); defer { lock.unlock() }; return clockScalar }
    var lastScalarStatus: OSStatus { lock.lock(); defer { lock.unlock() }; return clockScalarStatus }

    var captureDeviceID: AudioDeviceID { AudioDeviceID(kAudioObjectUnknown) }

    /// The base fill the ring reader holds: two of the largest callbacks or 1024 frames, whichever is more. The reader raises
    /// it to one read plus one driver write block when that is more (E36 S9); `heldPrimeFrames` is the value in force.
    static func primeFrames(maxCallbackFrames: UInt32) -> UInt32 { Swift.max(UInt32(1024), maxCallbackFrames.multipliedReportingOverflow(by: 2).overflow ? .max : maxCallbackFrames * 2) }

    init(mapper: any VirtualRingMapper = SystemVirtualRingMapper(), access: any DriverPluginAccess) {
        self.mapper = mapper
        self.control = DriverControlWriter(access: access)
    }

    /// The fill the reader holds now, which the steering targets (E31 S3: part of the delay the app adds on the driver
    /// path). It can rise above the base while the source is open. Nil when closed.
    var heldPrimeFrames: UInt32? {
        lock.lock(); defer { lock.unlock() }
        return openPump.map { n60_vd_ring_reader_prime_frames(N60VirtualRingPumpReader($0)) }
    }

    var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return openPump != nil
    }

    /// Maps the ring, moves the driver to the DAC's rate and layout, and attaches the reader to the bridge. The IOProc to
    /// register on the DAC is `N60VirtualRingOutputIOProc` with `pump` as its client data.
    func open(_ configuration: Configuration, bridge: OpaquePointer) throws {
        try open(configuration, clientData: UnsafeMutableRawPointer(bridge), captureProc: N60CaptureIOProc, outputProc: N60OutputIOProc,
                 pumpChannels: 2)
    }

    /// The general form (E36 S3b): the N-channel and binaural sessions pass their own IOProcs and bridge. The pump reads
    /// `pumpChannels` (default: the layout's) ring channels and hands them to `captureProc` interleaved. `outputClientData`
    /// (default: `clientData`) is what `outputProc` takes when it differs: the satellite tee of a DAC group (E36 S12).
    func open(_ configuration: Configuration, clientData: UnsafeMutableRawPointer, captureProc: AudioDeviceIOProc,
              outputProc: AudioDeviceIOProc, outputClientData: UnsafeMutableRawPointer? = nil, pumpChannels: Int? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        guard openPump == nil else { throw OpenError.alreadyOpen }
        guard !VirtualDeviceOutputGuard.refuses(outputUID: configuration.outputUID) else { throw OpenError.outputIsVirtualDevice }
        guard let name = VirtualRingNaming.shmName(appGroupID: configuration.appGroupID) else { throw OpenError.ringNameInvalid }

        // The driver changes rate only when its own is not in the list: the DAC's rate alone first, then what stays offered.
        var status = control.writeDACRates(plugIn: configuration.plugIn, [configuration.dacRate])
        if status == noErr, configuration.followsPlayerRate {
            status = control.writeDACRates(plugIn: configuration.plugIn, configuration.offeredRates)
        }
        if status == noErr {
            status = control.writeLayout(plugIn: configuration.plugIn, configuration.layout)
            // Only a refused value on a newer code means an old driver (G83); any other failure is reported as itself.
            if status == kAudioHardwareIllegalOperationError, configuration.layout.needsNewerDriver {
                throw OpenError.layoutNeedsDriverUpdate
            }
        }
        guard status == noErr else { throw OpenError.controlFailed(status) }

        let mapped: any VirtualRingMapping
        switch mapper.map(name: name) {
        case .success(let value): mapped = value
        case .failure(.unavailable(let code)): throw OpenError.ringUnavailable(code)
        }
        let prime = Self.primeFrames(maxCallbackFrames: configuration.maxCallbackFrames)
        guard let created = N60VirtualRingPumpCreateWithProcs(
            clientData, captureProc, outputProc, UInt32(pumpChannels ?? configuration.layout.channelCount), mapped.base, mapped.bytes, prime,
            configuration.maxCallbackFrames) else {
            throw OpenError.ringInvalid(N60_VD_ERR_MAGIC)
        }
        N60VirtualRingPumpConfigureOutputClientData(created, outputClientData)
        mapping = mapped
        openPump = created
        plugIn = configuration.plugIn
        openConfiguration = configuration
        N60VirtualRingPumpConfigureForward(created, configuration.dacRate)
        n60_vd_steer_init(&steer, configuration.dacRate, prime)
        previousSum = 0
        previousSamples = 0
        clockScalar = 1.0
    }

    /// The automatic-rate-following switch moved while the source is open: offer every DAC rate, or only the current one
    /// (which also brings a driver a player had moved back to the DAC's rate). Control plane; no effect when closed.
    func setFollowsPlayerRate(_ follows: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard openPump != nil, var configuration = openConfiguration, configuration.followsPlayerRate != follows else { return }
        configuration.followsPlayerRate = follows
        if control.writeDACRates(plugIn: configuration.plugIn, configuration.offeredRates) == noErr { openConfiguration = configuration }
    }

    /// One steering step: mean fill since the last step in, the clock scalar out and written to the driver. Control plane.
    @discardableResult
    func steerOnce(dt: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let pump = openPump else { return nil }
        steer.targetFrames = Double(n60_vd_ring_reader_prime_frames(N60VirtualRingPumpReader(pump)))
        let mean = n60_vd_ring_reader_mean_fill(N60VirtualRingPumpReader(pump), &previousSum, &previousSamples)
        guard mean >= 0 else { return nil }  // nothing played in the window (priming): leave the clock alone
        clockScalar = n60_vd_steer_update(&steer, mean, dt)
        clockScalarStatus = control.writeClockScalar(plugIn: plugIn, clockScalar)
        return clockScalar
    }

    /// E36 S8: processing-off forward. A gain (0...1) makes the DAC callback pass the ring unprocessed at that gain; nil ends
    /// it (the callback slews to zero first). Control plane; a relaxed atomic store, no lock on the audio thread.
    func setForwardGain(_ gain: Double?) {
        lock.lock(); defer { lock.unlock() }
        guard let pump = openPump else { return }
        N60VirtualRingPumpSetForwardGain(pump, gain.map { Float(min(max($0, 0), 1)) } ?? -1)
    }

    /// E36 S8b (G30): where the forward writes, from the session's output channel map. Control plane, before IO starts
    /// (the pump copies the routes into a fixed array the DAC callback reads).
    func setForwardRoutes(_ routes: [n60_vd_forward_route]) {
        lock.lock(); defer { lock.unlock() }
        guard let pump = openPump else { return }
        routes.withUnsafeBufferPointer { N60VirtualRingPumpConfigureForwardRoutes(pump, $0.baseAddress, UInt32($0.count)) }
    }

    /// The forward gain the callback last applied (tests, status).
    var forwardGainApplied: Float {
        lock.lock(); defer { lock.unlock() }
        return openPump.map { N60VirtualRingPumpForwardGain($0) } ?? 0
    }

    /// Steers every 250 ms from a control-plane timer (the lease timer's scheduler; never an audio callback).
    func startSteering(scheduler: any LeaseScheduler) {
        lock.lock(); defer { lock.unlock() }
        guard steerTimer == nil, openPump != nil else { return }
        let interval = VirtualDeviceProtocol.leaseRenewMs
        steerTimer = scheduler.schedule(everyMs: interval) { [weak self] in
            self?.steerOnce(dt: Double(interval) / 1000.0)
        }
    }

    /// Counters for the signal-path display and tests.
    var counters: (underrunFrames: UInt64, droppedFrames: UInt64, overruns: UInt64, fillFrames: UInt32)? {
        lock.lock(); defer { lock.unlock() }
        guard let pump = openPump else { return nil }
        let reader = N60VirtualRingPumpReader(pump).pointee
        return (reader.underrunFrames, reader.droppedFrames, reader.overruns, reader.fillFrames)
    }

    func close() {
        lock.lock()
        let timer = steerTimer
        steerTimer = nil
        let oldPump = openPump
        openPump = nil
        openConfiguration = nil
        let driver = plugIn
        let oldMapping = mapping
        mapping = nil
        lock.unlock()
        // Order: stop steering, then the reader, then the memory it reads. The caller has already stopped the IOProc.
        timer?.cancel()
        if let oldPump { N60VirtualRingPumpDestroy(oldPump) }
        if oldPump != nil { _ = control.writeClockScalar(plugIn: driver, 1.0) }  // leave the driver's clock nominal
        _ = oldMapping
    }
}
