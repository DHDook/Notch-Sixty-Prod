import CoreAudio
import Foundation

// E37 S2: the control plane of the satellite output path. With `e37.clock-sync` on, a multi-device route whose
// selected output is its reference device runs the graph on that master device alone; every other device of the route is
// a satellite with its own IOProc, fed through `n60_satellite` (see `N60SatelliteOutput.h`). A satellite that is missing
// or leaves never stops the master: its channels go silent and the controller waits for the same device UID to return.
//
// Threading: every method runs on the main thread (hardware events arrive there) and holds `lock`. Nothing here runs in
// an audio callback.

/// The Core Audio operations the controller needs, as a protocol so tests inject a fake instead of hardware.
protocol SatelliteDeviceDriving: AnyObject {
    func outputDevices() -> [AudioOutputDevice]
    func bufferFrames(of deviceID: AudioDeviceID) -> UInt32?
    func createIOProc(
        deviceID: AudioDeviceID, proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer
    ) -> (status: OSStatus, procID: AudioDeviceIOProcID?)
    func start(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) -> OSStatus
    func stop(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID)
    func destroy(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID)
    /// E37 S3 (G8): calls `handler` on the main queue when the device's nominal sample rate or buffer size changes, until
    /// the returned token is released. Nil where the device cannot be observed.
    func observeDeviceSettings(deviceID: AudioDeviceID, handler: @escaping () -> Void) -> AnyObject?
    /// E37 S4a: the device's output timing from the HAL. Nil where it cannot be read.
    func outputTiming(of deviceID: AudioDeviceID) -> SatelliteOutputTiming?
}

extension SatelliteDeviceDriving {
    func observeDeviceSettings(deviceID: AudioDeviceID, handler: @escaping () -> Void) -> AnyObject? { nil }
    func outputTiming(of deviceID: AudioDeviceID) -> SatelliteOutputTiming? { nil }
}

/// E37 S4a: what the HAL reports about an output device's timing.
struct SatelliteOutputTiming: Equatable {
    /// Device latency, safety offset and stream latency (what the presented sound trails the output time stamp by).
    var latencySeconds: Double
    /// Safety offset plus buffer: how far ahead of its output time stamp the device's callback can run.
    var leadSeconds: Double
}

/// Removes its Core Audio listeners when released.
private final class DeviceSettingsObserver {
    private let deviceID: AudioDeviceID
    private let listeners: AudioPropertyListeners
    private var registered: [(AudioObjectPropertyAddress, AudioPropertyListener)] = []

    init(deviceID: AudioDeviceID, listeners: AudioPropertyListeners, handler: @escaping () -> Void) {
        self.deviceID = deviceID
        self.listeners = listeners
        let block = AudioPropertyListener { _, _ in handler() }
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyBufferFrameSize] {
            let address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            if listeners.add(deviceID, address, DispatchQueue.main, block) == noErr {
                registered.append((address, block))
            }
        }
    }

    deinit {
        for (address, block) in registered {
            listeners.remove(deviceID, address, DispatchQueue.main, block)
        }
    }
}

final class CoreAudioSatelliteDriver: SatelliteDeviceDriving {
    private let listeners: AudioPropertyListeners

    init(listeners: AudioPropertyListeners = .coreAudio) { self.listeners = listeners }

    func outputDevices() -> [AudioOutputDevice] {
        (try? CoreAudioOutputDeviceCatalog().outputDevices()) ?? []
    }

    func bufferFrames(of deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr && value > 0 ? value : nil
    }

    func createIOProc(
        deviceID: AudioDeviceID, proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer
    ) -> (status: OSStatus, procID: AudioDeviceIOProcID?) {
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(deviceID, proc, clientData, &procID)
        return (status, procID)
    }

    func start(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) -> OSStatus { AudioDeviceStart(deviceID, procID) }
    func stop(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) { AudioDeviceStop(deviceID, procID) }
    func destroy(deviceID: AudioDeviceID, procID: AudioDeviceIOProcID) { AudioDeviceDestroyIOProcID(deviceID, procID) }

    func observeDeviceSettings(deviceID: AudioDeviceID, handler: @escaping () -> Void) -> AnyObject? {
        DeviceSettingsObserver(deviceID: deviceID, listeners: listeners, handler: handler)
    }

    func outputTiming(of deviceID: AudioDeviceID) -> SatelliteOutputTiming? {
        let reading = AudioDeviceLatencyReader.read(deviceID: deviceID, input: false, fallbackRate: 0)
        guard reading.bufferSeconds > 0 else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertySafetyOffset, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var safety: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &safety)
        var rateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0)
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &rateAddress, 0, nil, &rateSize, &rate) == noErr, rate > 0 else { return nil }
        return SatelliteOutputTiming(
            latencySeconds: reading.latencySeconds, leadSeconds: reading.bufferSeconds + Double(safety) / rate)
    }
}

/// One satellite device's place in the flattened physical channel set.
struct SatelliteChannelLayout: Equatable {
    let uid: String
    let firstChannel: UInt32
    let channelCount: UInt32
}

struct SatelliteReport: Equatable {
    enum State: Equatable {
        case running
        /// The device is absent or could not start; the controller retries when the device list changes or the Mac wakes.
        case waitingForDevice(String)
    }

    let uid: String
    let state: State
    /// What the path adds to this device's channels beyond the master's, in seconds (E8 alignment and E31 read this).
    let addedLatencySeconds: Double
    let followerState: UInt32
    let ratioPpm: Double
    let underruns: UInt64
    let overruns: UInt64
    let lockCount: UInt64
    /// E37 S3 (G9): blocks the device delivered with no valid host time (the rate estimate ignored them).
    var hostTimeInvalidBlocks: UInt64 = 0
    /// E37 S4b: counts the restarts that make a stored offset worth re-checking (sleep and wake, the device's return, a rate
    /// change; a buffer-size change does not count, its effect is in the reported latency) and the last one's cause.
    var staleGeneration: UInt64 = 0
    var staleEvent: OffsetStaleEvent?
}

/// E37 S4b: why a stored device offset may no longer hold.
enum OffsetStaleEvent: String, Equatable, Sendable {
    case wake, returned, rateChange

    var phrase: String {
        switch self {
        case .wake: "sleep and wake"
        case .returned: "the device returned"
        case .rateChange: "a rate change"
        }
    }
}

/// E37 S4a: what the offset compensation and the measurement need from the running path.
struct SatelliteLatencySnapshot: Equatable {
    struct Device: Equatable {
        let uid: String
        let rate: Double
        let halLatencySeconds: Double?
        /// The satellite path's latency (0 for the master). Anchored, it includes the satellite's lead (its I/O buffer and
        /// safety offset), so the device's entry in the E37 map counts its own buffer (E31 G22).
        let addedLatencySeconds: Double
        let followerState: UInt32
    }

    let master: Device?
    /// Running satellites only (a waiting one plays nothing, so it needs no alignment).
    let satellites: [Device]
}

final class SatelliteOutputController {
    /// The routes this path serves: flag on, several devices, the selected output is the reference. With the process tap an
    /// ineligible route plays through an aggregate device; the virtual driver refuses it (`driverRefusal`).
    static func isEligible(routePlan: LiveNChannelOutputRoutePlan, selectedOutputUID: String, flagEnabled: Bool) -> Bool {
        flagEnabled && routePlan.usesMultiplePhysicalDevices && routePlan.referenceDeviceUID == selectedOutputUID
            && routePlan.orderedDeviceUIDs.count - 1 <= Int(N60_SATELLITE_MAX_SLOTS)
            && routePlan.orderedDeviceUIDs.contains(selectedOutputUID)
    }

    /// E36 S12: why the virtual driver cannot play a multi-device route, in words for the user; nil when the satellite
    /// path serves it. The driver path reads a ring on one DAC's clock, so there is no aggregate device to fall back to.
    static func driverRefusal(
        routePlan: LiveNChannelOutputRoutePlan, selectedOutputUID: String, flagEnabled: Bool, devices: [AudioOutputDevice]
    ) -> String? {
        let limit = Int(N60_SATELLITE_MAX_SLOTS) + 1
        if !flagEnabled { return "multi-DAC clock sync is turned off" }
        if routePlan.orderedDeviceUIDs.count > limit {
            return "it uses \(routePlan.orderedDeviceUIDs.count) DACs, and at most \(limit) can play at once"
        }
        if !isEligible(routePlan: routePlan, selectedOutputUID: selectedOutputUID, flagEnabled: flagEnabled) {
            return "the selected output is not the group's main DAC"
        }
        if routePlan.orderedDeviceUIDs.contains(where: { uid in !devices.contains { $0.uid == uid } }) {
            return "one of its DACs is not connected"
        }
        if layout(routePlan: routePlan, devices: devices) == nil {
            return "its DACs have fewer output channels than the speaker setup uses"
        }
        return nil
    }

    /// Splits the flattened channel set by device in `orderedDeviceUIDs` order. Nil when a device is not in `devices`.
    static func layout(
        routePlan: LiveNChannelOutputRoutePlan, devices: [AudioOutputDevice]
    ) -> (master: SatelliteChannelLayout, satellites: [SatelliteChannelLayout])? {
        var offset: UInt32 = 0
        var master: SatelliteChannelLayout?
        var satellites: [SatelliteChannelLayout] = []
        for uid in routePlan.orderedDeviceUIDs {
            guard let device = devices.first(where: { $0.uid == uid }) else { return nil }
            let entry = SatelliteChannelLayout(uid: uid, firstChannel: offset, channelCount: device.outputChannelCount)
            if uid == routePlan.referenceDeviceUID { master = entry } else { satellites.append(entry) }
            offset += device.outputChannelCount
        }
        guard let master, offset >= routePlan.physicalChannelCount else { return nil }
        return (master, satellites)
    }

    private struct Entry {
        let layout: SatelliteChannelLayout
        let slotIndex: UInt32
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var rate = 0.0
        var bufferFrames: UInt32 = 0
        /// E37 S4a: the HAL's output latency at bring-up.
        var halLatencySeconds: Double?
        /// E37 S3 (G8): releases the device's settings listeners; set while the satellite is up.
        var observer: AnyObject?
        var procID: AudioDeviceIOProcID?
        var state: SatelliteReport.State = .waitingForDevice("not started")
        /// E37 S4b: set when a restart is caused by an event that stales the stored offset; counted once the satellite is up.
        var pendingStaleEvent: OffsetStaleEvent?
        var hasBeenUp = false
        var staleGeneration: UInt64 = 0
        var staleEvent: OffsetStaleEvent?
    }

    private let tee: UnsafeMutablePointer<N60SatelliteTee>
    private let driver: SatelliteDeviceDriving
    private let masterRate: Double
    private let masterBufferFrames: UInt32
    private let events: AudioHardwareEvents?
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var running = false
    /// Satellites taken out of a slot. Freed only in `stop()`, after every satellite IOProc is destroyed, because an
    /// unplugged device may still have a callback in flight.
    private var retired: [OpaquePointer] = []
    /// E37 S4a: the master device (for its HAL timing), the offset probe attached to the tee while running, and the master
    /// timing read at start.
    private let masterUID: String?
    private var probe: OpaquePointer?
    private var masterTiming: SatelliteOutputTiming?
    /// E37 S4a: called on the main queue after satellites came up or went (the engine re-checks the offset compensation).
    var onSatellitesChanged: (() -> Void)?
    /// E37 S4a: the device latencies the running graph was last compiled with (main thread; the engine owns the value).
    var appliedDeviceLatencySeconds: [String: Double] = [:]
    /// E39 S6a: the offset check task of the running group, and what it last found (main thread only, with the engine).
    var offsetCheckTask: Task<Void, Never>?
    var offsetCheckSignature = ""
    var offsetStatuses: [String: OutputGroupOffsetStatus] = [:]

    /// `tee` outlives the controller; the controller never destroys it.
    init?(
        tee: UnsafeMutablePointer<N60SatelliteTee>, satellites: [SatelliteChannelLayout], masterRate: Double,
        masterBufferFrames: UInt32, driver: SatelliteDeviceDriving, events: AudioHardwareEvents?, masterUID: String? = nil
    ) {
        self.tee = tee
        self.driver = driver
        self.masterRate = masterRate
        self.masterBufferFrames = masterBufferFrames
        self.events = events
        self.masterUID = masterUID
        for sat in satellites {
            let index = N60SatelliteTeeAddSlot(tee, sat.firstChannel, sat.channelCount)
            guard index >= 0 else { return nil }
            entries.append(Entry(layout: sat, slotIndex: UInt32(index)))
        }
    }

    deinit { stop() }

    /// Brings up every satellite that is present now; the rest wait. Never throws: a missing satellite is not an error.
    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        running = true
        if let masterUID, let device = driver.outputDevices().first(where: { $0.uid == masterUID }) {
            masterTiming = driver.outputTiming(of: device.deviceID)
        }
        attachProbeLocked()
        refreshLocked(rebuildRunning: false)
        if let events {
            events.onDeviceListChanged = { [weak self] in self?.refresh() }
            events.onDidWake = { [weak self] in self?.didWake() }
            try? events.start()
        }
    }

    /// `drain`: wait for the satellites' ring latency first, so a master fade-out that is still in the rings plays out
    /// instead of being cut (clean stop only).
    func stop(drain: Bool = false) {
        offsetCheckTask?.cancel()
        offsetCheckTask = nil
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        running = false
        events?.onDeviceListChanged = nil
        events?.onDidWake = nil
        events?.stop()
        if drain {
            var wait = 0.0
            for entry in entries where entry.procID != nil {
                if let slot = N60SatelliteTeeSlot(tee, entry.slotIndex), let sat = slot.pointee.satellite {
                    let frames = n60_satellite_latency_frames(sat)
                    var status = n60_satellite_status()
                    n60_satellite_status_get(sat, &status)
                    if status.satelliteMeasuredRate > 0 { wait = max(wait, frames / status.satelliteMeasuredRate) }
                }
            }
            usleep(UInt32(min(wait + 0.005, 0.25) * 1_000_000))
        }
        for i in entries.indices { tearDownLocked(&entries[i], reason: "stopped") }
        detachProbeLocked()
        // Every satellite IOProc is destroyed now; retired satellites can go. A slot that could not be quiesced keeps its
        // satellite (the tee frees it) rather than risk a use after free.
        for sat in retired { n60_satellite_destroy(sat) }
        retired.removeAll()
    }

    /// The device list changed: bring up satellites that returned, drop those that left.
    func refresh() {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        refreshLocked(rebuildRunning: false)
    }

    /// After wake every satellite restarts silently and fades in on lock.
    func didWake() {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        refreshLocked(rebuildRunning: true)
    }

    func reports() -> [SatelliteReport] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map { entry in
            var status = n60_satellite_status()
            var latency = 0.0
            if let slot = N60SatelliteTeeSlot(tee, entry.slotIndex), let sat = slot.pointee.satellite {
                n60_satellite_status_get(sat, &status)
                latency = status.satelliteMeasuredRate > 0 ? status.latencyFrames / status.satelliteMeasuredRate : 0
            }
            return SatelliteReport(
                uid: entry.layout.uid, state: entry.state, addedLatencySeconds: latency, followerState: status.state,
                ratioPpm: status.ratioPpm, underruns: status.underruns, overruns: status.overruns, lockCount: status.lockCount,
                hostTimeInvalidBlocks: status.hostTimeInvalidBlocks, staleGeneration: entry.staleGeneration,
                staleEvent: entry.staleEvent)
        }
    }

    // MARK: Locked helpers

    private func refreshLocked(rebuildRunning: Bool) {
        defer {
            let owner = MainThreadWeak(self)
            DispatchQueue.main.async { MainActor.assumeIsolated { owner.value?.onSatellitesChanged?() } }
        }
        let devices = driver.outputDevices()
        for i in entries.indices {
            let present = devices.first { $0.uid == entries[i].layout.uid }
            if entries[i].procID != nil {
                // Running: a device that left, or came back under a new ID, or a wake, restarts cleanly.
                // G8: a changed rate or buffer size rebuilds the satellite at the new settings.
                let bufferChanged = present.flatMap { driver.bufferFrames(of: $0.deviceID) }.map { $0 != entries[i].bufferFrames }
                    ?? false
                if present == nil || present?.deviceID != entries[i].deviceID || present?.nominalSampleRate != entries[i].rate
                    || bufferChanged || rebuildRunning {
                    if rebuildRunning {
                        entries[i].pendingStaleEvent = .wake
                    } else if present == nil || present?.deviceID != entries[i].deviceID {
                        entries[i].pendingStaleEvent = .returned
                    } else if present?.nominalSampleRate != entries[i].rate {
                        entries[i].pendingStaleEvent = .rateChange
                    }
                    tearDownLocked(&entries[i], reason: present == nil ? "device not present" : "restarting")
                    if let present { bringUpLocked(&entries[i], device: present) }
                }
            } else if let present {
                if entries[i].hasBeenUp, entries[i].pendingStaleEvent == nil { entries[i].pendingStaleEvent = .returned }
                bringUpLocked(&entries[i], device: present)
            } else {
                entries[i].state = .waitingForDevice("device not present")
            }
        }
    }

    private func bringUpLocked(_ entry: inout Entry, device: AudioOutputDevice) {
        guard device.outputChannelCount >= entry.layout.channelCount else {
            entry.state = .waitingForDevice("device has \(device.outputChannelCount) output channels")
            return
        }
        guard let slot = N60SatelliteTeeSlot(tee, entry.slotIndex) else { return }
        let satBuffer = driver.bufferFrames(of: device.deviceID) ?? masterBufferFrames
        var cfg = n60_satellite_config()
        cfg.structSize = UInt32(MemoryLayout<n60_satellite_config>.size)
        cfg.channels = entry.layout.channelCount
        cfg.masterRate = masterRate
        cfg.satelliteRate = device.nominalSampleRate
        cfg.masterBufferFrames = masterBufferFrames
        cfg.satelliteBufferFrames = satBuffer
        // E37 S4a: the delay is anchored in host time, so it is the same after every start and re-lock and a measured
        // offset stays valid. The leads bound how far either callback runs ahead of its output time stamp.
        let satTiming = driver.outputTiming(of: device.deviceID)
        let satLead = satTiming?.leadSeconds ?? Double(satBuffer) / max(device.nominalSampleRate, 1)
        let masterLead = masterTiming?.leadSeconds ?? Double(masterBufferFrames) / max(masterRate, 1)
        cfg.flags = N60_CLOCK_SATELLITE_ANCHORED
        // The core clamps lead plus history to the ring limit, so a large lead never stops the satellite being created.
        cfg.anchorLeadFrames = UInt32(min((satLead * masterRate).rounded(.up), 262_144))
        cfg.anchorHistoryFrames = UInt32(min((masterLead * masterRate).rounded(.up), 262_144))
        guard satBuffer <= slot.pointee.maxFrames, let sat = n60_satellite_create(&cfg) else {
            entry.state = .waitingForDevice("satellite could not be created at \(device.nominalSampleRate) Hz")
            return
        }
        guard N60SatelliteTeeQuiesce(tee, entry.slotIndex) else {
            n60_satellite_destroy(sat)
            entry.state = .waitingForDevice("master did not leave its push")
            return
        }
        retireLocked(N60SatelliteTeeSetSatellite(tee, entry.slotIndex, sat))
        let created = driver.createIOProc(
            deviceID: device.deviceID, proc: N60SatelliteSlotIOProc, clientData: UnsafeMutableRawPointer(slot))
        guard created.status == noErr, let procID = created.procID else {
            retireLocked(N60SatelliteTeeSetSatellite(tee, entry.slotIndex, nil))
            entry.state = .waitingForDevice("IOProc status \(created.status)")
            return
        }
        N60SatelliteTeeActivate(tee, entry.slotIndex)
        let started = driver.start(deviceID: device.deviceID, procID: procID)
        guard started == noErr else {
            _ = N60SatelliteTeeQuiesce(tee, entry.slotIndex)
            driver.destroy(deviceID: device.deviceID, procID: procID)
            retireLocked(N60SatelliteTeeSetSatellite(tee, entry.slotIndex, nil))
            entry.state = .waitingForDevice("start status \(started)")
            return
        }
        entry.deviceID = device.deviceID
        entry.rate = device.nominalSampleRate
        entry.bufferFrames = satBuffer
        entry.halLatencySeconds = satTiming?.latencySeconds
        entry.observer = driver.observeDeviceSettings(deviceID: device.deviceID) { [weak self] in self?.refresh() }
        entry.procID = procID
        entry.state = .running
        entry.hasBeenUp = true
        if let event = entry.pendingStaleEvent {
            entry.staleGeneration += 1
            entry.staleEvent = event
            entry.pendingStaleEvent = nil
        }
    }

    private func tearDownLocked(_ entry: inout Entry, reason: String) {
        let quiesced = N60SatelliteTeeQuiesce(tee, entry.slotIndex)
        if let procID = entry.procID {
            driver.stop(deviceID: entry.deviceID, procID: procID)
            driver.destroy(deviceID: entry.deviceID, procID: procID)
        }
        entry.procID = nil
        entry.observer = nil
        // The slot is inactive either way. If the master did not leave its push, the satellite stays in the slot (and is
        // freed with the tee) rather than being retired under a live push.
        if quiesced { retireLocked(N60SatelliteTeeSetSatellite(tee, entry.slotIndex, nil)) }
        entry.state = .waitingForDevice(reason)
    }

    // MARK: E37 S4a offset probe and latency snapshot

    /// The latencies the alignment and the measurement need, for the master and every running satellite.
    func latencySnapshot() -> SatelliteLatencySnapshot {
        lock.lock()
        defer { lock.unlock() }
        let master = masterUID.map {
            SatelliteLatencySnapshot.Device(
                uid: $0, rate: masterRate, halLatencySeconds: masterTiming?.latencySeconds, addedLatencySeconds: 0,
                followerState: N60_CLOCK_STATE_LOCKED)
        }
        let satellites: [SatelliteLatencySnapshot.Device] = entries.compactMap { entry in
            guard entry.state == .running, let slot = N60SatelliteTeeSlot(tee, entry.slotIndex), let sat = slot.pointee.satellite
            else { return nil }
            var status = n60_satellite_status()
            n60_satellite_status_get(sat, &status)
            return SatelliteLatencySnapshot.Device(
                uid: entry.layout.uid, rate: entry.rate, halLatencySeconds: entry.halLatencySeconds,
                addedLatencySeconds: entry.rate > 0 ? n60_satellite_latency_frames(sat) / entry.rate : 0,
                followerState: status.state)
        }
        return SatelliteLatencySnapshot(master: master, satellites: satellites)
    }

    // MARK: E39 S6a start offset stamps

    /// Starts every running satellite's stamp window (the core records, decimated and preallocated; nothing here runs in
    /// an audio callback). Returns the lock counts the windows started under, by uid, so a re-lock can be noticed.
    @discardableResult
    func armOffsetStamps() -> [String: UInt64] {
        lock.lock()
        defer { lock.unlock() }
        var counts: [String: UInt64] = [:]
        for entry in entries where entry.state == .running {
            guard let slot = N60SatelliteTeeSlot(tee, entry.slotIndex), let sat = slot.pointee.satellite else { continue }
            var status = n60_satellite_status()
            n60_satellite_status_get(sat, &status)
            counts[entry.layout.uid] = status.lockCount
            n60_satellite_stamps_arm(sat, 1)
        }
        return counts
    }

    /// Lock counts of the running satellites that are locked (or in bypass) now; a satellite still locking is absent.
    func lockedSatelliteCounts() -> (running: Int, locked: [String: UInt64]) {
        lock.lock()
        defer { lock.unlock() }
        var running = 0
        var locked: [String: UInt64] = [:]
        for entry in entries where entry.state == .running {
            running += 1
            guard let slot = N60SatelliteTeeSlot(tee, entry.slotIndex), let sat = slot.pointee.satellite else { continue }
            var status = n60_satellite_status()
            n60_satellite_status_get(sat, &status)
            if status.state == N60_CLOCK_STATE_LOCKED || status.state == N60_CLOCK_STATE_BYPASS, status.primed != 0 {
                locked[entry.layout.uid] = status.lockCount
            }
        }
        return (running, locked)
    }

    /// E39 S8 (G19): how long to wait for `stamps` per side. A stamp takes at least one block, so long buffers need longer
    /// than the usual 8 s; a quarter more covers a late first block.
    func offsetStampWaitSeconds(for stamps: UInt32) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let block = entries.filter { $0.state == .running }.map { Double($0.bufferFrames) / max($0.rate, 1) }
            .reduce(Double(masterBufferFrames) / max(masterRate, 1), max)
        return max(8, 1.25 * Double(stamps) * block)
    }

    /// True when every running satellite's two windows hold at least `minimum` stamps.
    func offsetStampsHold(_ minimum: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var any = false
        for entry in entries where entry.state == .running {
            guard let slot = N60SatelliteTeeSlot(tee, entry.slotIndex), let sat = slot.pointee.satellite else { return false }
            var a: UInt32 = 0, b: UInt32 = 0
            _ = n60_satellite_stamps_read(sat, nil, 0, &a, nil, 0, &b)
            if a < minimum || b < minimum { return false }
            any = true
        }
        return any
    }

    /// Reads every running satellite's windows and asks the core for the offset estimate (the fit is in libn60core).
    func readOffsetEstimates() -> [SatelliteOffsetEstimate] {
        lock.lock()
        defer { lock.unlock() }
        let leaderLatency = masterTiming?.latencySeconds ?? 0
        var out: [SatelliteOffsetEstimate] = []
        for entry in entries where entry.state == .running {
            guard let slot = N60SatelliteTeeSlot(tee, entry.slotIndex), let sat = slot.pointee.satellite else { continue }
            let capacity = Int(N60_CLOCK_STAMP_CAPACITY)
            var leader = [n60_clock_stamp](repeating: n60_clock_stamp(), count: capacity)
            var member = [n60_clock_stamp](repeating: n60_clock_stamp(), count: capacity)
            var nLeader: UInt32 = 0, nMember: UInt32 = 0
            _ = n60_satellite_stamps_read(sat, &leader, UInt32(capacity), &nLeader, &member, UInt32(capacity), &nMember)
            var result = n60_clock_offset_result()
            let status = n60_clock_offset_estimate_blocks(
                leader, nLeader, member, nMember, masterRate, leaderLatency, entry.halLatencySeconds ?? 0,
                masterBufferFrames, &result)
            let mapped: SatelliteOffsetEstimate.Status
            switch status {
            case UInt32(N60_CLOCK_OFFSET_OK): mapped = .ok
            case UInt32(N60_CLOCK_OFFSET_UNSTABLE): mapped = .unstable
            default: mapped = .insufficient
            }
            out.append(SatelliteOffsetEstimate(
                uid: entry.layout.uid, status: mapped, offsetSeconds: result.offsetSeconds,
                residualRmsSeconds: result.residualRmsSeconds))
        }
        return out
    }

    /// The flattened channel of the master block that carries `channel` of `deviceUID` (the master or a satellite).
    func probeChannel(deviceUID: String, channel: UInt32) -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        if deviceUID == masterUID {
            return channel < tee.pointee.masterCount ? tee.pointee.masterFirst + channel : nil
        }
        guard let layout = entries.first(where: { $0.layout.uid == deviceUID })?.layout, channel < layout.channelCount else {
            return nil
        }
        return layout.firstChannel + channel
    }

    private func attachProbeLocked() {
        guard probe == nil else { return }
        // The core generates the offset chirp itself (fixed band and level, Q13).
        guard let created = n60_clock_probe_create(masterRate) else { return }
        n60_clock_probe_set_targets(created, N60_CLOCK_PROBE_NONE, N60_CLOCK_PROBE_NONE)
        if N60SatelliteTeeSetProbe(tee, created) {
            probe = created
        } else {
            n60_clock_probe_destroy(created)
        }
    }

    private func detachProbeLocked() {
        guard let old = probe else { return }
        probe = nil
        // If the master did not leave its block, the probe is left allocated rather than freed under a live render.
        if N60SatelliteTeeSetProbe(tee, nil) { n60_clock_probe_destroy(old) }
    }

    private func retireLocked(_ satellite: OpaquePointer?) {
        if let satellite { retired.append(satellite) }
    }
}

extension SatelliteOutputController: ClockOffsetProbing {
    func setProbeTargets(_ channelA: UInt32?, _ channelB: UInt32?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running, let probe else { return false }
        n60_clock_probe_set_targets(probe, channelA ?? N60_CLOCK_PROBE_NONE, channelB ?? N60_CLOCK_PROBE_NONE)
        return true
    }

    func cueProbe() {
        lock.lock()
        defer { lock.unlock() }
        if let probe { n60_clock_probe_cue(probe) }
    }

    /// Playbacks finished since start (tests and diagnostics).
    func probePlayedCount() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard let probe else { return 0 }
        var status = n60_clock_probe_status()
        n60_clock_probe_status_get(probe, &status)
        return status.played
    }
}
