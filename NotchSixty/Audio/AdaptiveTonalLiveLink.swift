import Foundation

/// E4 S18b: the worker's only doors into the render path: pop the render thread's telemetry,
/// write the gain mailbox, and latch the 20 ms howl fade. Single consumer / single writer: only
/// the adaptive worker calls these. A fake implements it in tests.
protocol AdaptiveTonalLiveLink: AnyObject, Sendable {
    func popTelemetry() -> N60ActiveQuietZoneTelemetryRecord?
    /// Returns the assigned sequence, 0 when rejected outright.
    @discardableResult
    func publish(_ record: N60ActiveQuietZoneGainRecord) -> UInt64
    func requestHowlTrip()
}

/// E26 S7b2: the Quiet Zone control surface of a live transport session. The stereo session implements it on the render
/// kernel; the profile (N-channel) session implements it on an `N60AncLaneFeed` registered in its graph. The engine
/// routes Quiet Zone controls to whichever session is live, so the controller does not care which one renders.
protocol QuietZoneRuntimeHost: AnyObject {
    @discardableResult
    func publishActiveQuietZoneGainRecord(_ record: N60ActiveQuietZoneGainRecord) -> UInt64
    func popActiveQuietZoneTelemetry() -> N60ActiveQuietZoneTelemetryRecord?
    var activeQuietZoneMailboxStats: N60ActiveQuietZoneMailboxStats { get }
    func requestHowlTrip()
    var howlGuardTripCount: UInt64 { get }
    func rearmHowlGuard()
    func renewActiveQuietZoneLease(seconds: Double)
    func releaseActiveQuietZoneLease()
    func setFeedForwardLiveWeights(left: [Float], right: [Float]) -> Bool
    func armFeedForwardLive(gate: FeedForwardLiveArmGate.Inputs) -> UInt32?
    func setFeedForwardLiveEcho(_ payload: FeedForwardLiveEchoPayload?, timingFrames: UInt32) -> Bool
    func disarmFeedForwardLive()
    /// E12 G102: pause (true) or resume (false) the live feed-forward output for a Quiet Zone compare.
    @discardableResult
    func setFeedForwardLivePaused(_ paused: Bool) -> Bool
    func markFeedForwardLiveReferenceLost()
    func feedForwardLiveStatus() -> N60FeedForwardLiveFeedStatus?
    func pushFeedForwardLiveReference(startIndex: UInt64, samples: [Float]) -> UInt64?
    var ambientReferenceSampleRate: Double { get }
    /// E26 S7b2b (G20): control-thread poll that turns a graph guard trip into a feed fade. No-op for the kernel session,
    /// whose guards run inside the kernel.
    func pollQuietZoneGuards()

    /// E26 S7b2c (G26): the reference taps and speaker-drive stream the tonal controller and the live reference pump read.
    /// Same meaning and frame layout on both sessions. The defaults answer "nothing recorded".
    func setAmbientReferenceDemand(_ enabled: Bool)
    func ambientReferenceSnapshot() -> N60AmbientPlaybackReferenceSnapshot?
    func discardAmbientReferenceFrames()
    func readAmbientReferenceFrames(maximumFrames: Int) -> [N60AmbientPlaybackReferenceFrame]
    func setActiveQuietZoneReferenceDemand(_ enabled: Bool)
    func activeQuietZoneReferenceSnapshot() -> N60ActiveQuietZoneReferenceSnapshot?
    func discardActiveQuietZoneReferenceFrames()
    func readActiveQuietZoneReferenceFrames(maximumFrames: Int) -> [N60ActiveQuietZoneReferenceFrame]
    var activeQuietZoneReferenceSampleRate: Double { get }
    func setSpeakerDriveDemand(_ enabled: Bool)
    func speakerDriveSnapshot() -> N60SpeakerDriveSnapshot?
    func readSpeakerDriveAnchors(maximum: Int) -> [N60SpeakerDriveAnchor]
    func readSpeakerDriveFrames(maximumFrames: Int) -> [N60AmbientPlaybackReferenceFrame]
}

extension QuietZoneRuntimeHost {
    func pollQuietZoneGuards() {}
    func setAmbientReferenceDemand(_ enabled: Bool) {}
    func ambientReferenceSnapshot() -> N60AmbientPlaybackReferenceSnapshot? { nil }
    func discardAmbientReferenceFrames() {}
    func readAmbientReferenceFrames(maximumFrames: Int) -> [N60AmbientPlaybackReferenceFrame] { [] }
    func setActiveQuietZoneReferenceDemand(_ enabled: Bool) {}
    func activeQuietZoneReferenceSnapshot() -> N60ActiveQuietZoneReferenceSnapshot? { nil }
    func discardActiveQuietZoneReferenceFrames() {}
    func readActiveQuietZoneReferenceFrames(maximumFrames: Int) -> [N60ActiveQuietZoneReferenceFrame] { [] }
    var activeQuietZoneReferenceSampleRate: Double { ambientReferenceSampleRate }
    func setSpeakerDriveDemand(_ enabled: Bool) {}
    func speakerDriveSnapshot() -> N60SpeakerDriveSnapshot? { nil }
    func readSpeakerDriveAnchors(maximum: Int) -> [N60SpeakerDriveAnchor] { [] }
    func readSpeakerDriveFrames(maximumFrames: Int) -> [N60AmbientPlaybackReferenceFrame] { [] }
}

/// Owns one `N60AncLaneFeed` for the life of a graph host (see `UnifiedGraphHost.retainedResource`).
/// `@unchecked Sendable`: the pointer never changes, and the feed's control calls are wait-free C mailboxes and atomics.
final class ProfileAncFeed: @unchecked Sendable {
    let pointer: OpaquePointer
    static let channelCount: UInt32 = 5
    /// E6 S12h part 2b: the stereo session's direct feed has four channels: the programme pair and the two anti-noise
    /// sources (no sub lane, no splitter).
    static let stereoChannelCount: UInt32 = 4
    /// The channel count this feed's EXTERNAL stage runs over.
    let channels: UInt32

    /// E6 S12h part 2b: the stereo session's feed. The anti-noise pair goes straight to the two main actuators, as the
    /// stereo kernel adds it. Created disarmed; nothing plays until `N60AncLaneFeedArm` and a lease.
    init?(stereoSampleRate sampleRate: Double, peakLimit: Float = 0.5, fadeInSeconds: Double? = nil) {
        var config = N60AncLaneFeedConfig()
        config.sampleRate = sampleRate
        config.maxBlockFrames = UInt32(N60AncLaneFeedMaxBlockFrames)
        config.channels = Self.stereoChannelCount
        config.programmeLeft = 0; config.programmeRight = 1
        config.sourceLeft = 2; config.sourceRight = 3
        config.directStereo = true
        config.peakLimit = peakLimit
        config.feedForward = true
        if let fadeInSeconds { config.fadeInSeconds = fadeInSeconds }
        guard let created = N60AncLaneFeedCreate(&config) else { return nil }
        pointer = created
        channels = Self.stereoChannelCount
    }

    init?(sampleRate: Double, splitter: N60SpeakerBusSplitterSnapshot, peakLimit: Float = 0.5, fadeInSeconds: Double? = nil) {
        var config = N60AncLaneFeedConfig()
        config.sampleRate = sampleRate
        config.maxBlockFrames = UInt32(N60AncLaneFeedMaxBlockFrames)
        config.channels = Self.channelCount
        config.programmeLeft = 0; config.programmeRight = 1
        config.sourceLeft = 2; config.sourceRight = 3; config.sourceSub = 4
        config.splitter = splitter
        config.peakLimit = peakLimit
        config.feedForward = true
        if let fadeInSeconds { config.fadeInSeconds = fadeInSeconds }
        guard let created = N60AncLaneFeedCreate(&config) else { return nil }
        pointer = created
        channels = Self.channelCount
    }

    /// E23 G129: the last snapshot a graph publish handed over was a disabled one. Read and written only by the owning
    /// session's publish, under its graph refresh lock.
    private var holdsDisabledTonal = false

    /// A stereo graph publish's tonal snapshot. A disabled one after a disabled one changes nothing and is not handed
    /// over: the feed counts as busy until the audio thread adopts a snapshot, which would restart the idle hold on every
    /// republish of an unchanged graph. An enabled snapshot is always handed over.
    func publishTonal(_ snapshot: inout N60ActiveQuietZoneSnapshot) -> Bool {
        if !snapshot.enabled, holdsDisabledTonal { return true }
        guard N60AncLaneFeedSetTonalSnapshot(pointer, &snapshot) else { return false }
        holdsDisabledTonal = !snapshot.enabled
        return true
    }

    deinit { N60AncLaneFeedDestroy(pointer) }
}

/// The link onto one Core Audio transport session. The session's bridge calls are lock-free and
/// safe from the worker thread.
/// `@unchecked Sendable`: an immutable reference; its session calls are safe on any thread, as above.
final class CoreAudioAdaptiveTonalLink: AdaptiveTonalLiveLink, @unchecked Sendable {
    private let session: QuietZoneRuntimeHost

    init(session: QuietZoneRuntimeHost) { self.session = session }

    func popTelemetry() -> N60ActiveQuietZoneTelemetryRecord? { session.popActiveQuietZoneTelemetry() }

    @discardableResult
    func publish(_ record: N60ActiveQuietZoneGainRecord) -> UInt64 {
        session.publishActiveQuietZoneGainRecord(record)
    }

    func requestHowlTrip() { session.requestHowlTrip() }
}
