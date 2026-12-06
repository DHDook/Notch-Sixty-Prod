import Foundation

// E35 S3 (`e35.speaker-3d`): "3D sound from two speakers" on the engine. The Speakers page card calls
// `applySpeaker3D`; profile load and launch apply the stored `SystemArrangement.speaker3D` the same way. The canceller is
// a CROSSTALK stage (graph ABI v58) on lanes 0 and 1 of the plain stereo session, or on the front pair of a two-speaker
// N-channel layout; `makeUnifiedProgramDSP` adds it there from `LiveGraphInputs.speaker3D`. Designs run here on the main
// actor (never on an audio callback) and are cached per rate and geometry by `Speaker3DRuntime`.
extension AudioIOEngine {
    var speaker3DSettings: Speaker3DSettings { speaker3DRuntime.settings }

    /// Stores `settings` and publishes them to the running session. Strength is a live stage parameter; an angle or
    /// distance change redesigns once and republishes. A setup that cannot run the canceller (headphones, Virtual
    /// Speakers, a wider layout) is not an error: the settings are kept and `speaker3DStatus` names why it is off.
    /// Throws, changing nothing, for values out of range or a graph that refuses the edit.
    func applySpeaker3D(_ settings: Speaker3DSettings) throws {
        if settings.enabled, let issue = settings.issue { throw issue }
        let receipt = try publishing {
            if let session = transportSession {
                try session.applyCrosstalk(speaker3DStereoParameters(settings, sampleRate: session.outputFormat.sampleRate))
            } else if let session = nChannelTransportSession, session.unifiedGraphActive, settings != speaker3DRuntime.settings {
                var inputs = currentLiveGraphInputs
                inputs.speaker3D = settings
                try republishLiveGraph(inputs)
            }
            // A binaural (Virtual Speakers) session never carries the canceller, and with nothing playing the next
            // session start designs it: nothing to publish in either case.
        }
        let previous = speaker3DRuntime.settings
        speaker3DRuntime.commit(settings, after: receipt)
        rebuildForSurroundIfNeeded(previous: previous, next: settings)
        clearLastErrorUnlessHeld()
    }

    /// The CROSSTALK list a plain stereo session at `sampleRate` builds with (nil: off, or a headphone profile drives
    /// the output).
    func speaker3DStereoParameters(_ settings: Speaker3DSettings? = nil, sampleRate: Double) -> [Float]? {
        speaker3DRuntime.stage(
            settings ?? speaker3DRuntime.settings, sampleRate: sampleRate,
            placement: .stereo(headphones: headphoneDeviceProfileConfiguration?.enabled == true)
        ).parameters
    }

    /// What the page shows: off, waiting for playback, running (with the design's predicted separation, its delay and
    /// the headroom it sets aside) or the named reason it is off on this setup.
    var speaker3DStatus: Speaker3DStatus {
        let settings = speaker3DRuntime.settings
        guard settings.enabled else { return .off }
        if binauralHeadphoneTransportSession != nil { return .refused(Speaker3DStatus.virtualSpeakersReason) }
        let placement: Speaker3DPlacement
        let sampleRate: Double
        let graphActive: Bool
        if let session = transportSession {
            placement = .stereo(headphones: headphoneDeviceProfileConfiguration?.enabled == true)
            sampleRate = session.outputFormat.sampleRate
            graphActive = session.unifiedGraphActive
        } else if let session = nChannelTransportSession,
                  let shape = UnifiedGraphLayoutShape(roles: session.routePlan.programLayout.roles) {
            placement = Speaker3DPlacement(shape: shape, virtualSpeakers: false)
            sampleRate = session.outputFormat.sampleRate
            graphActive = session.unifiedGraphActive
        } else {
            return .waitingForPlayback
        }
        let status = speaker3DRuntime.stage(settings, sampleRate: sampleRate, placement: placement).status
        guard case .active = status else { return status }
        if FIRUpdatePolicy.isRawBypassed(playbackControlConfiguration) || playbackControlConfiguration.auditionMode == .reference {
            return .refused(Speaker3DStatus.bypassedReason)
        }
        return graphActive ? status : .waitingForPlayback
    }
}

extension Speaker3DPlacement {
    /// The placement of an N-channel or binaural graph of `shape`.
    init(shape: UnifiedGraphLayoutShape, virtualSpeakers: Bool) {
        if virtualSpeakers {
            self = .virtualSpeakers
        } else {
            self = .layout(
                mainSpeakers: shape.laneCount - (shape.lfeLane == nil ? 0 : 1),
                frontPair: shape.frontLeft != nil && shape.frontRight != nil)
        }
    }
}
