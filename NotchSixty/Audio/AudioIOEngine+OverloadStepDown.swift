import CoreAudio
import Foundation

/// E23 S7b: what the overload step-down reads from the engine. Kept out of `AudioIOEngine.swift` (no slice makes it longer).
extension AudioIOEngine {
    /// The graph host of the running transport (stereo, N-channel or binaural); nil while stopped.
    var overloadLiveGraphHost: UnifiedGraphHost? {
        transportSession?.unifiedGraphReadback
            ?? nChannelTransportSession?.unifiedGraphReadback
            ?? binauralHeadphoneTransportSession?.unifiedGraphReadback
    }

    /// The device, rate and layout the step-down is bound to; nil while stopped. A change clears the step-down.
    /// G81: the output UID comes from the running session, not the route selection, so a selection change made before the
    /// restart does not clear the step-down against the host still rendering on the old device.
    var overloadContextKey: OverloadContextKey? {
        if let session = transportSession {
            return OverloadContextKey(
                outputDeviceUID: session.selectedOutput.uid, sampleRate: session.outputFormat.sampleRate, layout: "stereo")
        }
        if let session = nChannelTransportSession {
            return OverloadContextKey(
                outputDeviceUID: session.selectedOutput.uid, sampleRate: session.outputFormat.sampleRate,
                layout: "n-channel \(session.routePlan.programLayout.roles)")
        }
        if let session = binauralHeadphoneTransportSession {
            return OverloadContextKey(
                outputDeviceUID: session.selectedOutput.uid, sampleRate: session.outputFormat.sampleRate, layout: "binaural")
        }
        return nil
    }

    /// G80: the device the running session's output IOProc runs on (the aggregate on an aggregate-output route), where Core
    /// Audio raises the processor-overload notice; nil while stopped.
    var overloadOutputDeviceID: AudioObjectID? {
        if let session = transportSession { return session.ioProcDeviceID }
        if let session = nChannelTransportSession { return session.ioProcDeviceID }
        if let session = binauralHeadphoneTransportSession { return session.selectedOutput.deviceID }
        return nil
    }
}
