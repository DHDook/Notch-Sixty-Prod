import AppKit
import CoreAudio
import Foundation

// E15 S2: the engine's view of hardware events, as a protocol so tests inject a fake monitor instead of Core Audio.
// The production monitor is `AudioHardwareEventMonitor` (device list, sample rate, exclusive access, sleep, wake).

protocol AudioHardwareEvents: AnyObject {
    var onDeviceListChanged: (() -> Void)? { get set }
    var onSelectedOutputSampleRateChanged: (() -> Void)? { get set }
    var onWillSleep: (() -> Void)? { get set }
    var onDidWake: (() -> Void)? { get set }
    func start() throws
    func monitorSampleRate(of deviceID: AudioDeviceID?) throws
    /// E39 S5: also reports a nominal-rate change on every other member of an output group through
    /// `onSelectedOutputSampleRateChanged`. Replaces any earlier member watch; `removeSelectedOutputSampleRateMonitor`
    /// removes it.
    func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws
    /// Removes the selected-output listeners: the sample rate and the exclusive-access watch.
    func removeSelectedOutputSampleRateMonitor()
    /// E23 S8: watches the device's exclusive (hog) owner; `onChange` runs on the main queue. Replaces any earlier watch;
    /// `removeSelectedOutputSampleRateMonitor` removes it.
    func monitorExclusiveAccess(of deviceID: AudioDeviceID, onChange: @escaping () -> Void) throws
    /// E23 S8: the pid holding the device in exclusive mode; -1 when free, nil when it cannot be read.
    func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t?
    /// E40 S3: the device's nominal rate now, or nil when it cannot be read.
    func nominalSampleRate(of deviceID: AudioDeviceID) -> Double?
    func stop()
}

extension AudioHardwareEvents {
    // Fakes that do not model exclusive access see a device that is always free.
    func monitorExclusiveAccess(of deviceID: AudioDeviceID, onChange: @escaping () -> Void) throws {}
    func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
    func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? { nil }
    func nominalSampleRate(of deviceID: AudioDeviceID) -> Double? { nil }
}

extension AudioHardwareEventMonitor: AudioHardwareEvents {}

final class AudioHardwareEventMonitor {
    var onDeviceListChanged: (() -> Void)?
    var onSelectedOutputSampleRateChanged: (() -> Void)?
    var onWillSleep: (() -> Void)?
    var onDidWake: (() -> Void)?

    private let listeners: AudioPropertyListeners
    private var deviceListListener: AudioPropertyListener?
    private var sampleRateListener: AudioPropertyListener?
    private var monitoredOutputDeviceID: AudioDeviceID?
    /// E23 S8: the exclusive-access (hog mode) watch on the selected output.
    private var hogModeListener: AudioPropertyListener?
    private var hogModeDeviceID: AudioDeviceID?
    private var notificationTokens: [NSObjectProtocol] = []
    /// E39 S5: nominal-rate listeners on the other members of an output group.
    private var memberRateListeners: [AudioDeviceID: AudioPropertyListener] = [:]

    init(listeners: AudioPropertyListeners = .coreAudio) { self.listeners = listeners }

    func start() throws {
        try installDeviceListListener()
        installPowerNotifications()
    }

    func monitorSampleRate(of deviceID: AudioDeviceID?) throws {
        removeSelectedOutputSampleRateMonitor()
        guard let deviceID else { return }
        let address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener = AudioPropertyListener { [weak self] _, _ in
            self?.onSelectedOutputSampleRateChanged?()
        }
        let status = listeners.add(
            deviceID,
            address,
            DispatchQueue.main,
            listener
        )
        guard status == noErr else {
            throw CoreAudioTransportError.operationFailed(
                operation: "install sample-rate listener",
                status: status
            )
        }
        monitoredOutputDeviceID = deviceID
        sampleRateListener = listener
    }

    func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {
        removeMemberRateMonitors()
        for deviceID in deviceIDs where deviceID != monitoredOutputDeviceID {
            let address = Self.nominalRateAddress
            let listener = AudioPropertyListener { [weak self] _, _ in self?.onSelectedOutputSampleRateChanged?() }
            let status = listeners.add(deviceID, address, DispatchQueue.main, listener)
            guard status == noErr else {
                removeMemberRateMonitors()
                throw CoreAudioTransportError.operationFailed(operation: "install member sample-rate listener", status: status)
            }
            memberRateListeners[deviceID] = listener
        }
    }

    private static let nominalRateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private func removeMemberRateMonitors() {
        for (deviceID, listener) in memberRateListeners {
            let address = Self.nominalRateAddress
            listeners.remove(deviceID, address, DispatchQueue.main, listener)
        }
        memberRateListeners.removeAll()
    }

    func monitorExclusiveAccess(of deviceID: AudioDeviceID, onChange: @escaping () -> Void) throws {
        removeExclusiveAccessMonitor()
        let address = Self.hogModeAddress
        let listener = AudioPropertyListener { _, _ in onChange() }
        let status = listeners.add(deviceID, address, DispatchQueue.main, listener)
        guard status == noErr else {
            throw CoreAudioTransportError.operationFailed(operation: "install exclusive-access listener", status: status)
        }
        hogModeDeviceID = deviceID
        hogModeListener = listener
    }

    func nominalSampleRate(of deviceID: AudioDeviceID) -> Double? {
        try? CoreAudioDeviceCatalogSupport.readNominalSampleRate(deviceID: deviceID)
    }

    func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? {
        var address = Self.hogModeAddress
        var owner: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectHasProperty(deviceID, &address),
              AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &owner) == noErr else { return nil }
        return owner
    }

    private static let hogModeAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyHogMode,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private func removeExclusiveAccessMonitor() {
        if let deviceID = hogModeDeviceID, let hogModeListener {
            let address = Self.hogModeAddress
            listeners.remove(deviceID, address, DispatchQueue.main, hogModeListener)
        }
        hogModeDeviceID = nil
        hogModeListener = nil
    }

    func removeSelectedOutputSampleRateMonitor() {
        removeExclusiveAccessMonitor()
        removeMemberRateMonitors()
        guard let deviceID = monitoredOutputDeviceID, let sampleRateListener else {
            monitoredOutputDeviceID = nil
            self.sampleRateListener = nil
            return
        }
        let address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        listeners.remove(
            deviceID,
            address,
            DispatchQueue.main,
            sampleRateListener
        )
        monitoredOutputDeviceID = nil
        self.sampleRateListener = nil
    }

    func stop() {
        removeSelectedOutputSampleRateMonitor()
        if let deviceListListener {
            let address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            listeners.remove(
                AudioObjectID(kAudioObjectSystemObject),
                address,
                DispatchQueue.main,
                deviceListListener
            )
            self.deviceListListener = nil
        }
        for token in notificationTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    deinit {
        stop()
    }

    private func installDeviceListListener() throws {
        guard deviceListListener == nil else { return }
        let address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener = AudioPropertyListener { [weak self] _, _ in
            self?.onDeviceListChanged?()
        }
        let status = listeners.add(
            AudioObjectID(kAudioObjectSystemObject),
            address,
            DispatchQueue.main,
            listener
        )
        guard status == noErr else {
            throw CoreAudioTransportError.operationFailed(
                operation: "install device-list listener",
                status: status
            )
        }
        deviceListListener = listener
    }

    private func installPowerNotifications() {
        guard notificationTokens.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        // Both blocks run on the main queue, in step with the post.
        let owner = MainThreadWeak(self)
        notificationTokens.append(
            center.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { owner.value?.onWillSleep?() }
            }
        )
        notificationTokens.append(
            center.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { owner.value?.onDidWake?() }
            }
        )
    }
}
