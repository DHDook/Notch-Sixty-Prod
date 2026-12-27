import Foundation

/// Every `UserDefaults` key the app shell writes, in one place. The strings are
/// persisted on users' Macs, so never change one; add a new key and migrate.
enum PreferenceKeys {
    enum Application {
        static let appearance = "application.appearance"
        static let presence = "application.presence"
        static let volumeStepResolution = "application.volumeStepResolution"
        /// E38 S26: the newest session event (seconds since 1970) the user dismissed from the Dashboard events banner.
        static let dashboardEventsDismissedThrough = "application.dashboardEventsDismissedThrough"
        /// E30: the output whose full-level warning the user dismissed; another output shows it again.
        static let softwareVolumeWarningDismissedUID = "application.softwareVolumeWarningDismissedUID"
        /// E38 S25: IDs of the saved systems whose setup finished, and whose setup banner was dismissed.
        static let setupBannerFinishedSystems = "n60.setupBanner.finishedSystems"
        static let setupBannerDismissedSystems = "n60.setupBanner.dismissedSystems"
        static let showVolumeInMenuBar = "application.showVolumeInMenuBar"
        static let showVolumePopup = "application.showVolumePopup"
        static let volumePopupPosition = "application.volumePopupPosition"
        static let coverSystemVolumePopup = "application.coverSystemVolumePopup"
        /// E16 S2: our own level indicator when a media key changes the software volume (default on).
        static let showMediaKeyIndicator = "application.showMediaKeyIndicator"
        /// E38 I13: output buffer size in frames; absent or 0 is Auto.
        static let outputBufferFrames = "application.outputBufferFrames"
        static let showDeveloperTools = "application.showDeveloperTools"
        /// Retired (E38 I11, owner 11 Dec 2026): held "simple" or "expert" before simple mode was withdrawn. Nothing reads
        /// it; it stays listed so "Restore default settings" and a backup restore clear a value an earlier build stored.
        static let interfaceMode = "application.interfaceMode"
    }

    /// E16 S6 (G5, G10, G13): the automation settings that travel in the settings backup and return to their first-launch
    /// values with "Restore default settings". The API tokens and the certificate stay in the Keychain.
    enum Automation {
        static let hotkeys = "automation.hotkeys"
        static let localAPIEnabled = "localAPIEnabled"
        static let localAPILANEnabled = "localAPILANEnabled"
    }

    static let abComparisonEnabled = "toolbar.abComparisonEnabled"
    static let vuMetersEnabled = "production.vuMetersEnabled"
    /// The VU faceplate's style override ("" follows the app, "dark" or "light" forces it); UI only (E38 I12).
    static let vuFaceplateStyle = "production.vuFaceplateStyle"
    /// E4 S7: measured Quiet Zone round trips, per interface, rate and buffer.
    static let quietZoneMeasuredLatency = "quietZone.measuredLatency"
    /// E4 S20: the anti-noise cap earned per output, microphone, rate and output gain.
    static let quietZoneEarnedCaps = "quietZone.earnedCaps"
    /// E4 G19/G20: the ear surveys, saved head-follow seats and camera placement, kept across launches.
    static let quietZoneSurveys = "quietZone.surveys"
    /// E12 S22 (G103): the last few plain results per Active Acoustics tab, kept across launches.
    static let acousticsResultHistory = "acoustics.resultHistory"
    /// E4 S9b2: the feed-forward reference microphone's input channel on the
    /// seat microphone's interface (zero-based).
    static let quietZoneFeedForwardReferenceChannel = "quietZone.feedForwardReferenceChannel"

    /// E27 S2: the Equalizer graph's visible ranges and band-curve choice.
    enum Dynamics {
        /// Whether a gain-reduction panel shows its transfer curve; one key per `GainReductionSource.rawValue`.
        static func showTransferCurve(_ source: String) -> String { "dynamics.showTransferCurve.\(source)" }
    }

    /// E33 S6: the Meters display choices (`e33.page-enhancements`). One hold time drives the level and
    /// gain-reduction peak holds.
    enum Meters {
        static let peakHold = "meters.peakHold"
        static let scaleFloorDB = "meters.scaleFloorDB"
        /// E33 S7: the loudness history target when Loudness Match is off (-14, -16 or -23 LUFS).
        static let loudnessTarget = "meters.loudnessTarget"
    }

    enum Equalizer {
        static let graphYRange = "equalizer.graphYRange"
        static let graphXZoom = "equalizer.graphXZoom"
        static let bandCurves = "equalizer.bandCurves"
        static let programAnalyser = "equalizer.programAnalyser"
        static let programAnalyserMode = "equalizer.programAnalyserMode"
    }

    /// Feature-flag overrides are stored as `feature.<flag id>`.
    static let featureFlagPrefix = "feature."
}

extension Notification.Name {
    /// E16 S6: posted after a backup restore or "Restore default settings" changed the stored hotkeys or API switches, so
    /// the live controllers reload them. Carries no payload.
    static let automationPreferencesDidChange = Notification.Name("NotchSixty.automationPreferencesDidChange")
}
