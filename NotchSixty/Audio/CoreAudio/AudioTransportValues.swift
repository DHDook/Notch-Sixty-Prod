import CoreAudio
import Foundation

// Transport value types: the stream format, the transport counters and the startup gate policy. Split from
// `CoreAudioError.swift` in E23 S9 part 2; no behaviour change.

struct AudioStreamFormatDescription: Equatable, Sendable {
    let sampleRate: Double
    let formatID: AudioFormatID
    let formatFlags: AudioFormatFlags
    let bytesPerFrame: UInt32
    let channelCount: UInt32
    let bitsPerChannel: UInt32

    init(_ format: AudioStreamBasicDescription) {
        sampleRate = format.mSampleRate
        formatID = format.mFormatID
        formatFlags = format.mFormatFlags
        bytesPerFrame = format.mBytesPerFrame
        channelCount = format.mChannelsPerFrame
        bitsPerChannel = format.mBitsPerChannel
    }

    var isFloatPCM: Bool {
        formatID == kAudioFormatLinearPCM && (formatFlags & kAudioFormatFlagIsFloat) != 0
    }

    var isSupportedFloat32TransportFormat: Bool {
        isFloatPCM && bitsPerChannel == 32 && channelCount > 0
    }

    var isSupportedStereoTransportFormat: Bool {
        isSupportedFloat32TransportFormat && channelCount == 2
    }
}

struct AudioTransportCounters: Equatable, Sendable {
    var captureCallbacks: UInt64 = 0
    var outputCallbacks: UInt64 = 0
    var capturedFrames: UInt64 = 0
    var deliveredFrames: UInt64 = 0
    var underrunFrames: UInt64 = 0
    var overrunFrames: UInt64 = 0
    var unsupportedBufferLayouts: UInt64 = 0
    var gatedOutputCallbacks: UInt64 = 0
    var gatedOutputFrames: UInt64 = 0
    var bufferedFrames: UInt32 = 0
    var graphPublications: UInt64 = 0
    var graphPublicationFailures: UInt64 = 0
    var graphPublicationCoalescedUpdates: UInt64 = 0
    var graphTransitionsScheduled: UInt64 = 0
    var adaptiveSampleRateEnabled = false
    var adaptiveInputSampleRate = 0.0
    var adaptiveOutputSampleRate = 0.0
    var adaptiveCorrectionPPM = 0.0
    var adaptiveTargetBufferedFrames: UInt32 = 0
    var adaptiveDroppedInputFrames: UInt64 = 0
    var adaptiveStarvedOutputFrames: UInt64 = 0
    /// E37 S2b: the legacy controller-saturation count is renamed; with the clock core it counts times lock was lost.
    var adaptiveLockLosses: UInt64 = 0
    /// E37 S2b: `N60_CLOCK_STATE_*` while the clock core runs the rate conversion; nil on the legacy path.
    var clockLockState: UInt32?

    /// E37 S2b: maps the clock core's status onto the existing adaptive fields (correctionPPM = ratioPpm,
    /// bufferedFrames = fillFrames, dropped and starved frames, lock losses, target frames).
    mutating func applyClock(
        _ clock: n60_satellite_status, inputRate: Double, outputRate: Double, targetFrames: UInt32
    ) {
        adaptiveSampleRateEnabled = true
        adaptiveInputSampleRate = inputRate
        adaptiveOutputSampleRate = outputRate
        adaptiveCorrectionPPM = clock.ratioPpm
        adaptiveTargetBufferedFrames = targetFrames
        adaptiveDroppedInputFrames = clock.droppedFrames
        adaptiveStarvedOutputFrames = clock.starvedFrames
        adaptiveLockLosses = clock.lossCount
        bufferedFrames = UInt32(clamping: clock.fillFrames)
        underrunFrames = clock.starvedFrames
        overrunFrames = clock.droppedFrames
        clockLockState = clock.state
    }

    var clockLockStateName: String? {
        guard let clockLockState else { return nil }
        switch clockLockState {
        case UInt32(N60_CLOCK_STATE_LOCKED): return "locked"
        case UInt32(N60_CLOCK_STATE_LOCKING): return "locking"
        case UInt32(N60_CLOCK_STATE_BYPASS): return "shared clock"
        default: return "measuring"
        }
    }

    init(snapshot: N60RealtimeAudioBridgeSnapshot) {
        captureCallbacks = snapshot.captureCallbacks
        outputCallbacks = snapshot.outputCallbacks
        capturedFrames = snapshot.capturedFrames
        deliveredFrames = snapshot.deliveredFrames
        underrunFrames = snapshot.underrunFrames
        overrunFrames = snapshot.overrunFrames
        unsupportedBufferLayouts = snapshot.unsupportedBufferLayouts
        gatedOutputCallbacks = snapshot.gatedOutputCallbacks
        gatedOutputFrames = snapshot.gatedOutputFrames
        bufferedFrames = snapshot.bufferedFrames
        adaptiveSampleRateEnabled = snapshot.adaptiveSampleRateEnabled
        adaptiveInputSampleRate = snapshot.adaptiveSampleRate.inputSampleRate
        adaptiveOutputSampleRate = snapshot.adaptiveSampleRate.outputSampleRate
        adaptiveCorrectionPPM = snapshot.adaptiveSampleRate.correctionPPM
        adaptiveTargetBufferedFrames = snapshot.adaptiveSampleRate.targetBufferedFrames
        adaptiveDroppedInputFrames = snapshot.adaptiveSampleRate.droppedInputFrames
        adaptiveStarvedOutputFrames = snapshot.adaptiveSampleRate.starvedOutputFrames
        adaptiveLockLosses = snapshot.adaptiveSampleRate.controllerSaturationEvents
        if snapshot.clockSyncEnabled {
            applyClock(
                snapshot.clock, inputRate: snapshot.clockInputRate, outputRate: snapshot.clockOutputRate,
                targetFrames: snapshot.clockTargetFrames)
        }
    }

    init(
        captureCallbacks: UInt64 = 0,
        outputCallbacks: UInt64 = 0,
        capturedFrames: UInt64 = 0,
        deliveredFrames: UInt64 = 0,
        underrunFrames: UInt64 = 0,
        overrunFrames: UInt64 = 0,
        unsupportedBufferLayouts: UInt64 = 0,
        gatedOutputCallbacks: UInt64 = 0,
        gatedOutputFrames: UInt64 = 0,
        bufferedFrames: UInt32 = 0,
        graphPublications: UInt64 = 0,
        graphPublicationFailures: UInt64 = 0,
        graphPublicationCoalescedUpdates: UInt64 = 0,
        graphTransitionsScheduled: UInt64 = 0,
        adaptiveSampleRateEnabled: Bool = false,
        adaptiveInputSampleRate: Double = 0,
        adaptiveOutputSampleRate: Double = 0,
        adaptiveCorrectionPPM: Double = 0,
        adaptiveTargetBufferedFrames: UInt32 = 0,
        adaptiveDroppedInputFrames: UInt64 = 0,
        adaptiveStarvedOutputFrames: UInt64 = 0,
        adaptiveLockLosses: UInt64 = 0,
        clockLockState: UInt32? = nil
    ) {
        self.captureCallbacks = captureCallbacks
        self.outputCallbacks = outputCallbacks
        self.capturedFrames = capturedFrames
        self.deliveredFrames = deliveredFrames
        self.underrunFrames = underrunFrames
        self.overrunFrames = overrunFrames
        self.unsupportedBufferLayouts = unsupportedBufferLayouts
        self.gatedOutputCallbacks = gatedOutputCallbacks
        self.gatedOutputFrames = gatedOutputFrames
        self.bufferedFrames = bufferedFrames
        self.graphPublications = graphPublications
        self.graphPublicationFailures = graphPublicationFailures
        self.graphPublicationCoalescedUpdates = graphPublicationCoalescedUpdates
        self.graphTransitionsScheduled = graphTransitionsScheduled
        self.adaptiveSampleRateEnabled = adaptiveSampleRateEnabled
        self.adaptiveInputSampleRate = adaptiveInputSampleRate
        self.adaptiveOutputSampleRate = adaptiveOutputSampleRate
        self.adaptiveCorrectionPPM = adaptiveCorrectionPPM
        self.adaptiveTargetBufferedFrames = adaptiveTargetBufferedFrames
        self.adaptiveDroppedInputFrames = adaptiveDroppedInputFrames
        self.adaptiveStarvedOutputFrames = adaptiveStarvedOutputFrames
        self.adaptiveLockLosses = adaptiveLockLosses
        self.clockLockState = clockLockState
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(
            captureCallbacks: lhs.captureCallbacks + rhs.captureCallbacks,
            outputCallbacks: lhs.outputCallbacks + rhs.outputCallbacks,
            capturedFrames: lhs.capturedFrames + rhs.capturedFrames,
            deliveredFrames: lhs.deliveredFrames + rhs.deliveredFrames,
            underrunFrames: lhs.underrunFrames + rhs.underrunFrames,
            overrunFrames: lhs.overrunFrames + rhs.overrunFrames,
            unsupportedBufferLayouts: lhs.unsupportedBufferLayouts + rhs.unsupportedBufferLayouts,
            gatedOutputCallbacks: lhs.gatedOutputCallbacks + rhs.gatedOutputCallbacks,
            gatedOutputFrames: lhs.gatedOutputFrames + rhs.gatedOutputFrames,
            bufferedFrames: rhs.bufferedFrames,
            graphPublications: lhs.graphPublications + rhs.graphPublications,
            graphPublicationFailures: lhs.graphPublicationFailures + rhs.graphPublicationFailures,
            graphPublicationCoalescedUpdates: lhs.graphPublicationCoalescedUpdates + rhs.graphPublicationCoalescedUpdates,
            graphTransitionsScheduled: lhs.graphTransitionsScheduled + rhs.graphTransitionsScheduled,
            adaptiveSampleRateEnabled: rhs.adaptiveSampleRateEnabled,
            adaptiveInputSampleRate: rhs.adaptiveInputSampleRate,
            adaptiveOutputSampleRate: rhs.adaptiveOutputSampleRate,
            adaptiveCorrectionPPM: rhs.adaptiveCorrectionPPM,
            adaptiveTargetBufferedFrames: rhs.adaptiveTargetBufferedFrames,
            adaptiveDroppedInputFrames: lhs.adaptiveDroppedInputFrames + rhs.adaptiveDroppedInputFrames,
            adaptiveStarvedOutputFrames: lhs.adaptiveStarvedOutputFrames + rhs.adaptiveStarvedOutputFrames,
            adaptiveLockLosses: lhs.adaptiveLockLosses + rhs.adaptiveLockLosses,
            clockLockState: rhs.clockLockState
        )
    }
}

/// E31 S3 (G12): what a running session holds before the graph, for the lip-sync total. Read on the control plane.
/// Tap path: the private aggregate (its input buffer, latency and safety offset are read from Core Audio) and the bridge's
/// steady-state queue. Virtual-driver path: the ring prime the reader keeps and the same bridge queue.
struct TransportCaptureBuffering: Equatable, Sendable {
    /// The tap aggregate; nil on the virtual-driver path.
    var aggregateDeviceID: AudioDeviceID?
    /// The virtual-driver ring prime, in frames at `inputRate`; nil on the tap path.
    var ringPrimeFrames: UInt32?
    /// The bridge's steady-state target fill (`startupGateTargetFrames`), in frames at `inputRate`.
    var bridgeTargetFrames: UInt32
    /// The clock the two frame counts above run on: the tap's rate, or the DAC's on the driver path.
    var inputRate: Double
    /// E31 S7 part 2 (G21): the bridge converts the rate (the clock core with e37.clock-sync, or the legacy adaptive SRC).
    /// Its capture and output callbacks then run at two periods that are not phase-locked, so the target already holds
    /// part of the block just captured (`SignalPathInputBuffering.make`); false for the same-rate queue, whose target
    /// waits behind the whole block. Measured by `n60core_lipsync_input_delay`.
    var rateConverting = false
    /// E35 S3 (G16): the surround-from-two-speakers render's latency in frames at `inputRate` (it runs on the capture
    /// side only when the tap and output rates are equal); 0 without it.
    var captureRenderFrames: UInt32 = 0
}

struct AudioStartupGatePolicy: Equatable, Sendable {
    let steadyStateTargetFrames: UInt32
    let activationBufferedFrames: UInt32
    let fadeInFrames: UInt32

    init(outputBufferFrames: UInt32, sampleRate: Double, fadeInMilliseconds: Double = 12.0) {
        let bufferFrames = max(outputBufferFrames, 1)
        steadyStateTargetFrames = bufferFrames
        if bufferFrames > UInt32.max / 2 {
            activationBufferedFrames = UInt32.max
        } else {
            activationBufferedFrames = bufferFrames * 2
        }

        let requestedFadeFrames = max(sampleRate, 1) * max(fadeInMilliseconds, 0) / 1_000.0
        fadeInFrames = UInt32(min(max(requestedFadeFrames.rounded(), 1), Double(UInt32.max)))
    }
}

/// E23 S9 part 2 (G103): the stereo session's graph publication counters (guarded by the session's refresh lock). Each
/// `publishDSPGraph` counts once. One that applies in step counts when it returns. One that builds off the caller counts
/// when the build ends: swapped in, a publication; superseded, whatever `DeferredBuildLedger` decides; failed, a failure,
/// unless the synchronous republish of the committed state succeeds, which is a publication. A deferred build started by
/// any other refresh (analyser taps, the headphone profile) counts only a failure that the republish could not repair.
struct GraphPublicationTally: Equatable, Sendable {
    enum DeferredEnd: Equatable, Sendable {
        case published
        case superseded
        case failedThenRepublished
        case failedAndRefused
    }

    private(set) var publications: UInt64 = 0
    private(set) var failures: UInt64 = 0

    /// A publish returned: refused, applied in step, or building (counted later by `deferredBuildEnded`).
    mutating func publishReturned(accepted: Bool, building: Bool) {
        if !accepted {
            failures &+= 1
        } else if !building {
            publications &+= 1
        }
    }

    /// A build off the caller ended. `counted` is true when `publishDSPGraph` started it.
    mutating func deferredBuildEnded(_ end: DeferredEnd, counted: Bool) {
        switch end {
        case .published, .failedThenRepublished:
            if counted { publications &+= 1 }
        case .superseded:
            break
        case .failedAndRefused:
            failures &+= 1
        }
    }
}

/// E31 S7 part 4 (G32): the graph builds that run off the caller, and which publication accounts for each. Guarded by the
/// stereo session's refresh lock. A counted build that a later publish replaces needs no count of its own: that publish
/// counts. One that a refresh nobody counts replaces (analyser taps, the headphone profile, a tone) does, because that
/// refresh renders the edit: it is counted once, when the refresh has rendered it. A batch that ends with the graph
/// unchanged rendered nothing, so it settles the edit it replaced without a count.
struct DeferredBuildLedger: Equatable, Sendable {
    struct Build: Equatable, Sendable {
        var counted: Bool
        /// An uncounted refresh rendered this build's edit while it was still being built.
        var carried = false
        /// `settled` when this build started: what it renders, and so may count, are the edits after that one. A publish that
        /// comes between its swap and its report on the main thread does not change that.
        var after: UInt64 = 0
    }

    private(set) var building: [UInt64: Build] = [:]
    /// The newest refresh that accounts for itself and for every edit before it.
    private(set) var settled: UInt64 = 0

    mutating func started(_ serial: UInt64, counted: Bool) {
        building[serial] = Build(counted: counted, after: settled)
        if counted { accounted(serial) }
    }

    /// The refresh `serial` counts as a publication or a failure of its own.
    mutating func accounted(_ serial: UInt64) { settled = max(settled, serial) }

    /// An uncounted refresh rendered in step, or its build (`build`) swapped in: the newest counted build before it went out
    /// with it.
    mutating func rendered(_ serial: UInt64, _ build: Build? = nil) {
        let after = build?.after ?? settled
        guard let edit = building.filter({ $0.key < serial && $0.key >= after && $0.value.counted }).keys.max() else { return }
        building[edit]?.carried = true
    }

    /// The build `serial` ended; nil when the ledger did not know it.
    mutating func ended(_ serial: UInt64) -> Build? { building.removeValue(forKey: serial) }

    /// The build `serial` ended with the graph as it was, so every edit up to it renders already or changed nothing. A build
    /// that started after its swap and before its report renders, and so may count, only the edits after it (G42).
    mutating func endedUnchanged(_ serial: UInt64) {
        accounted(serial)
        for (later, build) in building where later > serial { building[later]?.after = max(build.after, serial) }
    }

    /// A build that ended superseded: true when its edit went out uncounted and is to be counted now. An edit that is not
    /// known to have gone out is handed on.
    mutating func superseded(_ serial: UInt64, _ build: Build, held: inout HeldGraphPublication?) -> Bool {
        guard build.counted else { return false }
        if build.carried { return true }
        handOn(serial, held: &held)
        return false
    }

    /// Gives the edit of the ended build `serial` to what renders it: the oldest build that started after it with no publish
    /// between (which may have swapped in already, its report still on the way; if it is superseded it hands the edit on
    /// again), or the open publish batch. With neither, the publish that settled it counted for it.
    mutating func handOn(_ serial: UInt64, held: inout HeldGraphPublication?) {
        if let next = building.filter({ $0.key > serial && $0.value.after <= serial }).keys.min() {
            building[next]?.counted = true
            accounted(next)
        } else if settled <= serial, held != nil {
            held?.counted = true
        }
    }
}

/// E31 S7 part 3 (G30): a stereo session refresh whose spec an open publish batch holds. Nothing renders it yet, so its
/// lane taps and its publication count wait here until the batch closes. A later refresh in the same batch replaces the
/// serial and taps, and `counted` stays true once any of them came from `publishDSPGraph`: the batch is one publication. It
/// also turns true when the batch carries an edit whose own build it replaced (`DeferredBuildLedger`, G32).
struct HeldGraphPublication: Equatable, Sendable {
    var serial: UInt64
    var laneTapFrames: UInt32
    var counted: Bool
}
