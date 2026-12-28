import CoreAudio
import Foundation

// E36 S10 (G59): a short-lived tap that keeps every other app silent while the Dashboard moves the Mac's output. Control
// plane only; its one audio callback is `N60HoldingIOProc`, which does nothing.

/// Mutes other apps on every device from the first time its reader runs until `close()`.
@MainActor
protocol HoldingTap: AnyObject {
    /// Creates the tap and starts reading it. False when Core Audio refuses; nothing is then left behind.
    func start() -> Bool
    /// How often the reader has run. The mute is in force from the first run and only while the count keeps rising.
    var runCount: Int { get }
    /// Stops and destroys everything. Safe to call twice.
    func close()
}

/// One global tap excluding only this process, `.mutedWhenTapped`, carried by a private aggregate with nothing but the tap.
@MainActor
final class CoreAudioHoldingTap: HoldingTap {
    private let source: ProcessTapCaptureSource
    private var proc: AudioDeviceIOProcID?
    private var flag: OpaquePointer?

    init(store: any HALPropertyStore = SystemHALPropertyStore()) { source = ProcessTapCaptureSource(store: store) }

    var runCount: Int { flag.map { Int(N60HoldingFlagRunCount($0)) } ?? 0 }

    static func tapSpec(excluding process: AudioObjectID) -> ProcessTapSpec {
        ProcessTapSpec(excludedProcess: process, deviceUID: nil, name: "Notch Sixty Output Change", keepsAllChannels: false)
    }

    func start() -> Bool {
        guard let process = try? CoreAudioTransportSession.currentProcessObjectID() else { return false }
        let description = Self.tapSpec(excluding: process).makeDescription()
        guard source.createTap(description) == noErr,
              source.createAggregate(TapAggregateSpec(
                name: "Notch Sixty Output Change", uidPrefix: "com.dhdook.NotchSixty.hold",
                tapUID: description.uuid.uuidString, tapDriftCompensation: false)) == noErr,
              let flag = N60HoldingFlagCreate() else {
            close()
            return false
        }
        self.flag = flag
        guard N60HoldingIOProcCreate(source.aggregateDeviceID, flag, &proc) == noErr, let proc,
              AudioDeviceStart(source.aggregateDeviceID, proc) == noErr else {
            close()
            return false
        }
        return true
    }

    func close() {
        var stopped = true
        if let proc {
            let stop = AudioDeviceStop(source.aggregateDeviceID, proc)
            let destroy = AudioDeviceDestroyIOProcID(source.aggregateDeviceID, proc)
            stopped = stop == noErr && destroy == noErr
            self.proc = nil
        }
        source.close()
        // Leaked rather than freed under a callback Core Audio did not confirm as stopped.
        if let flag, stopped { N60HoldingFlagDestroy(flag) }
        flag = nil
    }
}
