import Foundation

// E36 S8: the engine half of the driver path's processing-off forward (E38 design note I6, point 4). Main actor, control
// plane only; the gain reaches the DAC callback as a relaxed atomic store (`N60VirtualRingPumpSetForwardGain`). The engine
// reads no flag and no setting: `DriverProcessingOffPath` decides and calls this.

extension AudioIOEngine {
    /// True while a session reads the driver's ring (the virtual driver is the input path), whatever the lifecycle says.
    var isOnDriverInputPath: Bool { DriverCaptureSelection.shared.current != nil }

    /// Forwards the driver ring to the output unprocessed at `gain` (0...1), or ends the forward with nil. Applied to
    /// every running session; a session built later is told again by the coordinator's next publish.
    func setDriverForwardGain(_ gain: Double?) {
        transportSession?.setDriverForwardGain(gain)
        nChannelTransportSession?.setDriverForwardGain(gain)
        binauralHeadphoneTransportSession?.setDriverForwardGain(gain)
    }
}
