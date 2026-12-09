import Foundation

/// E14 S3 (`e14.upmixer`): the Upmixer page's engine side. Kept out of `AudioIOEngine.swift` (no slice makes it longer).
/// Control plane only. On or off is a topology change (the builder adds or removes the UPMIX stage), so it republishes the
/// live graph; strength is a live parameter of the stage, posted by the same republish without a rebuild.
extension AudioIOEngine {
    func setUpmixEnabled(_ enabled: Bool) throws {
        var updated = playbackControlConfiguration
        updated.upmixEnabled = enabled
        try applyPlaybackControlConfiguration(updated)
    }

    func setUpmixStrength(_ value: Double) throws {
        guard value.isFinite, PlaybackControlConfiguration.upmixStrengthRange.contains(value) else {
            throw PlaybackControlConfigurationError.invalidUpmixStrength(value)
        }
        var updated = playbackControlConfiguration
        updated.upmixStrength = value
        try applyPlaybackControlConfiguration(updated)
    }

    /// Whether a graph is rendering now (a running stereo, N-channel or binaural session).
    var upmixGraphIsRendering: Bool { overloadLiveGraphHost != nil }

    /// The live UPMIX stage's readback; nil when no graph runs or the graph has no UPMIX stage.
    func upmixReading() -> UnifiedGraphUpmixReading? { overloadLiveGraphHost?.upmixReading() }

    /// E38 S14: the live Transients & Contrast stage's readback; nil when no graph runs or the stage is not in it.
    func restoreReading() -> UnifiedGraphRestoreReading? { overloadLiveGraphHost?.restoreReading() }

    /// E14 S4 (G7): why the running N-channel graph left the UPMIX stage out at its output buffer (nil: it did not).
    var upmixRefusalReason: String? { nChannelTransportSession?.upmixRefusalReason }
}
