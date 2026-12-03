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
}

extension SatelliteDeviceDriving {
    func observeDeviceSettings(deviceID: AudioDeviceID, handler: @escaping () -> Void) -> AnyObject? { nil }
}

/// Removes its Core Audio listeners when released.
private final class DeviceSettingsObserver {
    private let deviceID: AudioDeviceID
    private var registered: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init(deviceID: AudioDeviceID, handler: @escaping () -> Void) {
        self.deviceID = deviceID
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyBufferFrameSize] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListenerBlock(deviceID, &address, DispatchQueue.main, block) == noErr {
                registered.append((address, block))
            }
        }
    }

    deinit {
        for (address, block) in registered {
            var address = address
            AudioObjectRemovePropertyListenerBlock(deviceID, &address, DispatchQueue.main, block)
        }
    }
}

final class CoreAudioSatelliteDriver: SatelliteDeviceDriving {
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
        DeviceSettingsObserver(deviceID: deviceID, handler: handler)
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
}

final class SatelliteOutputController {
    /// The routes this path serves: flag on, several devices, the selected output is the reference, no virtual driver.
    static func isEligible(routePlan: LiveNChannelOutputRoutePlan, selectedOutputUID: String, flagEnabled: Bool) -> Bool {
        flagEnabled && routePlan.usesMultiplePhysicalDevices && routePlan.referenceDeviceUID == selectedOutputUID
            && routePlan.orderedDeviceUIDs.count - 1 <= Int(N60_SATELLITE_MAX_SLOTS)
            && routePlan.orderedDeviceUIDs.contains(selectedOutputUID)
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
        /// E37 S3 (G8): releases the device's settings listeners; set while the satellite is up.
        var observer: AnyObject?
        var procID: AudioDeviceIOProcID?
        var state: SatelliteReport.State = .waitingForDevice("not started")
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

    /// `tee` outlives the controller; the controller never destroys it.
    init?(
        tee: UnsafeMutablePointer<N60SatelliteTee>, satellites: [SatelliteChannelLayout], masterRate: Double,
        masterBufferFrames: UInt32, driver: SatelliteDeviceDriving, events: AudioHardwareEvents?
    ) {
        self.tee = tee
        self.driver = driver
        self.masterRate = masterRate
        self.masterBufferFrames = masterBufferFrames
        self.events = events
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
                hostTimeInvalidBlocks: status.hostTimeInvalidBlocks)
        }
    }

    // MARK: Locked helpers

    private func refreshLocked(rebuildRunning: Bool) {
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
                    tearDownLocked(&entries[i], reason: present == nil ? "device not present" : "restarting")
                    if let present { bringUpLocked(&entries[i], device: present) }
                }
            } else if let present {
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
        entry.observer = driver.observeDeviceSettings(deviceID: device.deviceID) { [weak self] in self?.refresh() }
        entry.procID = procID
        entry.state = .running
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

    private func retireLocked(_ satellite: OpaquePointer?) {
        if let satellite { retired.append(satellite) }
    }
}
