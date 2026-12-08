import CoreAudio
import Foundation

// E38 I6 (design note I6): the processing-off silence tap. Control plane only, main actor.
//
// - Allocation: one `CATapDescription` and one HAL tap object per engage; nothing on any audio thread.
// - Synchronisation: main actor only; no locks, no IOProc, no aggregate device, no realtime component.
// - Latency: none added; nothing is rendered. The tap is `.muted`, so macOS stops sending other apps' audio to the
//   selected output whether or not anything reads the tap, and the device plays only silence.
// - Sample rate: none assumed. The tap carries no format and no IOProc, so it behaves the same at every device rate
//   up to 384 kHz.
// - Channels: none assumed (mixdown tap; nobody reads it).
// - Reset: `release()` destroys the tap; after a normal Quit macOS plays other apps' audio directly again. A crash or
//   force-quit ends the process, and macOS removes a process's taps with it.

/// The process object of this app, so the silence tap never mutes the app's own sounds (test signals, previews).
enum CurrentProcessObject {
    static func read() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = getpid()
        var processObject = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &pid) { pidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), pidPointer,
                &dataSize, &processObject)
        }
        guard status == noErr else {
            throw CoreAudioTransportError.operationFailed(operation: "translate PID to process object", status: status)
        }
        guard processObject != AudioObjectID(kAudioObjectUnknown) else {
            throw CoreAudioTransportError.processObjectUnavailable
        }
        return processObject
    }
}

/// Holds at most one muted, device-scoped process tap on the selected output while processing is off.
@MainActor
final class ProcessingOffSilenceTap {
    enum EngageError: Error, Equatable, LocalizedError {
        case processObjectUnavailable
        case tapRefused(OSStatus)

        var errorDescription: String? {
            switch self {
            case .processObjectUnavailable: return "macOS did not report this app's audio process."
            case .tapRefused(let status): return "macOS refused the silence tap (error \(status))."
            }
        }
    }

    private let store: any HALPropertyStore
    private let processObject: () throws -> AudioObjectID
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    /// The output the held tap silences; nil when no tap is held.
    private(set) var deviceUID: String?

    var isHeld: Bool { deviceUID != nil }

    init(store: any HALPropertyStore, processObject: @escaping () throws -> AudioObjectID) {
        self.store = store
        self.processObject = processObject
    }

    /// The production tap: Core Audio's HAL and this process.
    static func system() -> ProcessingOffSilenceTap {
        ProcessingOffSilenceTap(store: SystemHALPropertyStore(), processObject: CurrentProcessObject.read)
    }

    /// The tap description: every process but this app, scoped to `deviceUID`, private, muted without a reader.
    static func spec(deviceUID: String, excluding process: AudioObjectID) -> ProcessTapSpec {
        ProcessTapSpec(
            excludedProcess: process, deviceUID: deviceUID, name: "Notch Sixty Silence (processing off)",
            keepsAllChannels: false, mutesWithoutReader: true)
    }

    /// Silences `deviceUID`. Holding the same device already does nothing. A new device's tap is created before the
    /// old one is destroyed. On failure the previous tap (if any) is kept and the error is returned; nothing throws.
    @discardableResult
    func engage(deviceUID uid: String) -> EngageError? {
        if deviceUID == uid { return nil }
        let process: AudioObjectID
        do { process = try processObject() } catch { return .processObjectUnavailable }
        let result = store.createProcessTap(Self.spec(deviceUID: uid, excluding: process).makeDescription())
        guard result.status == noErr, result.tapID != AudioObjectID(kAudioObjectUnknown) else {
            if result.tapID != AudioObjectID(kAudioObjectUnknown) { store.destroyProcessTap(result.tapID) }
            return .tapRefused(result.status)
        }
        release()
        tapID = result.tapID
        deviceUID = uid
        return nil
    }

    /// Destroys the held tap; safe to call when none is held.
    func release() {
        guard deviceUID != nil else { return }
        store.destroyProcessTap(tapID)
        tapID = AudioObjectID(kAudioObjectUnknown)
        deviceUID = nil
    }
}
