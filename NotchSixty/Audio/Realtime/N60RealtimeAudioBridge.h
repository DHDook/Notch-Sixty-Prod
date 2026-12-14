#ifndef N60RealtimeAudioBridge_h
#define N60RealtimeAudioBridge_h

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#include "n60/rt_attributes.h"
#include "n60/host.h"
#include "n60/adaptive_sample_rate.h"
#include "n60/clock.h"
#include "N60AudioUnitLiveRackBridge.h"
#include "../UnifiedGraph/N60StereoConfigSnapshot.h"
#include "N60FeedForwardOutputTiming.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct N60RealtimeAudioBridge N60RealtimeAudioBridge;

/// E23 K2: the stereo bridge's readback (was `N60StereoBridgeDiagnostics`). The bridge fills the output VU meter; Swift
/// overlays the graph's stage meters, latency and generation.
typedef struct {
    float peakLeft;
    float peakRight;
    float rmsLeft;
    float rmsRight;
    uint64_t overRangeSamples;
    /// E28 S6b: the count split by side. Only meaningful when overRangePaired; the frozen kernel counts one total per
    /// stage and leaves this false, in which case readers treat the total as both sides.
    uint64_t overRangeLeft;
    uint64_t overRangeRight;
    bool overRangePaired;
} N60StereoMeterReading;

typedef struct {
    uint64_t renderedFrames;
    uint64_t sanitizedNonFiniteSamples;
    uint64_t flushedDenormalSamples;
    uint64_t snapshotReadMisses;
    uint64_t convolutionProgramMisses;
    uint64_t roomCorrectionProgramMisses;
    uint64_t speakerIRProgramMisses;
    uint64_t publishedGeneration;
    uint32_t latencyFrames;
    double sampleRate;
    uint32_t channelCount;
    bool meteringEnabled;
    bool bypassed;
    N60AuditionMode auditionMode;
    double interChannelDelayMs;
    uint32_t interChannelAlignmentLatencyFrames;
    float inputGainLinear;
    float headroomGainLinear;
    float outputGainLinear;
    float masterGainLinear;
    float balanceGainLeftLinear;
    float balanceGainRightLinear;
    bool eqBypassed;
    bool eqMidSideMode;
    bool mixedPhaseEnabled;
    uint32_t mixedPhaseCorrectionSectionCount;
    uint32_t eqBandCount;
    uint32_t eqLeftBandCount;
    uint32_t eqRightBandCount;
    bool crossoverEnabled;
    double crossoverFrequencyHz;
    N60CrossoverTopology crossoverTopology;
    N60CrossoverMonitorMode crossoverMonitorMode;
    float crossoverSubGainLinear;
    bool crossoverSubPolarityInverted;
    uint32_t crossoverSectionCount;
    float mainsDetectedFrequencyHz;
    float mainsDetectionConfidence;
    bool spectralDenoiserEnabled;
    N60DenoiserTuning spectralDenoiserTuning;
    N60DenoiserQuality spectralDenoiserQuality;
    uint32_t denoiserFFTSize;
    uint32_t denoiserHopSize;
    uint32_t denoiserLatencyFrames;
    bool denoiserProfileReady;
    bool denoiserCapturedProfile;
    bool denoiserCaptureActive;
    float denoiserCaptureProgress;
    float denoiserEstimatedNoiseDBFS;
    float denoiserMeanSuppressionDB;
    float denoiserMaxSuppressionDB;
    uint64_t denoiserSpectralFramesProcessed;
    bool deEsserEnabled;
    bool deEsserDynamicEQMode;
    double deEsserFrequencyHz;
    bool multibandCompressorEnabled;
    double multibandLowMidFrequencyHz;
    double multibandMidHighFrequencyHz;
    N60CrossoverTopology multibandTopology;
    float deEsserGainReductionDB;
    float multibandLowGainReductionDB;
    float multibandMidGainReductionDB;
    float multibandHighGainReductionDB;
    /* E33 S5b (graph ABI 42): bands 4 and 5 of the multiband stage and its band count; the frozen kernel leaves them 0. */
    float multibandBand4GainReductionDB;
    float multibandBand5GainReductionDB;
    uint32_t multibandBandCount;
    /* E33 S14 (graph ABI 46): the limiter's effective release time in ms while auto release is on; the frozen kernel leaves it 0. */
    float limiterEffectiveReleaseMs;
    float loudnessShortTermLUFS;
    float loudnessMatchGainDB;
    float loudnessContourScale;
    float dialogueProgramLevelDBFS;
    float dialogueBandLevelDBFS;
    float dialogueGapDB;
    float dialogueVoiceConfidence;
    float dialogueBoostDB;
    bool compressorEnabled;
    bool expanderEnabled;
    bool pauseGateEnabled;
    float compressorGainReductionDB;
    float expanderAttenuationDB;
    float pauseGateGain;
    bool pauseGateOpen;
    bool softClipperEnabled;
    bool limiterEnabled;
    N60OversamplingFactor oversamplingFactor;
    N60OversamplingFactor effectiveOversamplingFactor;
    float inputTruePeakLinear;
    float outputTruePeakLinear;
    float limiterGainReductionDB;
    float gainRiderAttenuationDB;
    float sustainedLimiterGainReductionDB;
    bool truePeakGuardActive;
    uint64_t limiterSafetyClampSamples;
    bool convolutionEnabled;
    uint32_t convolutionProgramSlot;
    uint64_t convolutionProgramGeneration;
    uint32_t convolutionTapCount;
    uint32_t convolutionPartitionCount;
    uint32_t convolutionEngineLatencyFrames;
    uint32_t convolutionDeclaredLatencyFrames;
    bool roomCorrectionEnabled;
    uint32_t roomCorrectionProgramSlot;
    uint64_t roomCorrectionProgramGeneration;
    uint32_t roomCorrectionTapCount;
    uint32_t roomCorrectionPartitionCount;
    uint32_t roomCorrectionEngineLatencyFrames;
    uint32_t roomCorrectionDeclaredLatencyFrames;
    bool activeQuietZoneEnabled;
    uint32_t activeQuietZoneToneCount;
    float activeQuietZoneLastLeft;
    float activeQuietZoneLastRight;
    uint64_t activeQuietZoneProcessedFrames;
    uint64_t activeQuietZoneSanitizedSamples;
    bool speakerIREnabled;
    uint32_t speakerIRProgramSlot;
    uint64_t speakerIRProgramGeneration;
    uint32_t speakerIRTapCount;
    uint32_t speakerIRPartitionCount;
    uint32_t speakerIREngineLatencyFrames;
    uint32_t speakerIRDeclaredLatencyFrames;
    N60StereoMeterReading inputMeter;
    N60StereoMeterReading postEQMeter;
    N60StereoMeterReading outputMeter;
} N60StereoBridgeDiagnostics;


typedef struct {
    bool enabled;
    float peakLeft;
    float peakRight;
    float rmsLeft;
    float rmsRight;
    uint64_t overRangeSamples;
    /// E28 S6b: the same count split by side (left + right == overRangeSamples).
    uint64_t overRangeLeft;
    uint64_t overRangeRight;
} N60OutputVUMeterSnapshot;

#define N60_ANALYSIS_DEMAND_NONE 0u
#define N60_ANALYSIS_DEMAND_SPECTRUM (1u << 0)
#define N60_ANALYSIS_DEMAND_STEREO (1u << 1)
#define N60_ANALYSIS_DEMAND_ALL (N60_ANALYSIS_DEMAND_SPECTRUM | N60_ANALYSIS_DEMAND_STEREO)
#define N60_ANALYSIS_CAPTURE_CAPACITY_FRAMES 65536u
#define N60_AMBIENT_REFERENCE_CAPACITY_FRAMES 131072u
#define N60_ACTIVE_QUIET_ZONE_REFERENCE_CAPACITY_FRAMES 131072u
/// E4 S22b1: speaker-drive ring (frames) and its host-time anchor ring (callbacks).
#define N60_SPEAKER_DRIVE_CAPACITY_FRAMES 262144u
#define N60_SPEAKER_DRIVE_ANCHOR_CAPACITY 4096u

// PR41 Slice C2a: immutable same-device speaker-output routing. The bus, bus-frame, route and map types and their
// compile/read/write functions are core C++ (E21 S12 part 4, G34): n60/speaker_output_map.h.
#include "n60/speaker_output_map.h"
#include "n60/capture_ring.h"

#include "n60/speaker_driver_processing.h"

typedef struct {
    float inputLeft;
    float inputRight;
    float outputLeft;
    float outputRight;
} N60AnalysisFrame;

typedef struct {
    uint32_t demandMask;
    uint32_t availableFrames;
    uint64_t capturedFrames;
    uint64_t droppedFrames;
} N60AnalysisCaptureSnapshot;

typedef struct {
    float left;
    float right;
} N60AmbientPlaybackReferenceFrame;

typedef struct {
    bool enabled;
    uint32_t availableFrames;
    uint64_t capturedFrames;
    uint64_t droppedFrames;
} N60AmbientPlaybackReferenceSnapshot;

/// E4 S22b1: one render callback's place in the speaker-drive stream. `firstFrameIndex` counts
/// frames written to the drive ring since the bridge was reset (the index only increases); `outputHostTime` is the
/// output buffer's host time (0 when the callback had none). `reserved` is, with the live feed-forward
/// attached, the low 32 bits of its output index at the start of this callback (E4 S25b), else 0.
typedef N60CaptureRingAnchor N60SpeakerDriveAnchor;

typedef struct {
    bool enabled;
    uint32_t availableFrames;
    uint32_t availableAnchors;
    uint64_t capturedFrames;
    /// Frames of callbacks that were not recorded because a ring was full. Any change is a gap.
    uint64_t droppedFrames;
    uint64_t droppedAnchors;
} N60SpeakerDriveSnapshot;

typedef struct {
    float left;
    float right;
} N60ActiveQuietZoneReferenceFrame;

typedef struct {
    bool enabled;
    uint32_t availableFrames;
    uint64_t capturedFrames;
    uint64_t droppedFrames;
} N60ActiveQuietZoneReferenceSnapshot;

typedef struct {
    uint64_t captureCallbacks;
    uint64_t outputCallbacks;
    uint64_t capturedFrames;
    uint64_t deliveredFrames;
    uint64_t underrunFrames;
    uint64_t overrunFrames;
    uint64_t unsupportedBufferLayouts;
    uint64_t gatedOutputCallbacks;
    uint64_t gatedOutputFrames;
    uint32_t bufferedFrames;
    bool outputGateOpen;
    float transitionGain;
    uint32_t transitionFramesRemaining;
    N60OutputVUMeterSnapshot outputVUMeter;
    bool adaptiveSampleRateEnabled;
    N60AdaptiveSRCSnapshot adaptiveSampleRate;
    /// E37 S2b: set (with adaptiveSampleRateEnabled) when the clock core runs the rate conversion; the legacy
    /// adaptiveSampleRate struct is then zero. bufferedFrames carries clock.fillFrames.
    bool clockSyncEnabled;
    n60_satellite_status clock;
    double clockInputRate;
    double clockOutputRate;
    uint32_t clockTargetFrames;
    double clockLatencyFrames;
    /// E21 S12 part 2 (G35): the core host's block, fault and deadline counters; zero until a graph attaches.
    n60_host_stats hostStats;
} N60RealtimeAudioBridgeSnapshot;

N60RealtimeAudioBridge * _Nullable N60RealtimeAudioBridgeCreate(uint32_t capacityFrames);
void N60RealtimeAudioBridgeDestroy(N60RealtimeAudioBridge * _Nonnull bridge);
// E6 S8 / E23 K1b. Control thread only. Attaches (graph != NULL) or detaches (NULL) a libn60core n60_graph. The graph is
// the only renderer: the callback outputs silence (and counts it in UngraphedOutputCallbacks) while no graph is
// attached, and a refused graph ends the start in Failed before audio flows. The first block after an attach restarts
// the graph's FIR history so no convolver audio from before a pause is heard. Blocks larger than maxFrames are rendered
// in chunks. maxFrames is fixed by the first attach (a later attach with a larger maxFrames is refused until Release),
// and a different graph object is accepted only after the callback has stopped using the previous one. The AU rack
// renders only through BindRackToGraph or BindRackToAncFeed; a configured rack the graph does not host is silence.
// The same-device multi-output branch renders through the graph (the speaker-bus splitter and driver processing stay
// in the bridge). The bridge never owns or frees the graph; a detached graph pointer stays referenced until
// ReleaseUnifiedGraph or N60RealtimeAudioBridgeDestroy, so the owner releases the graph only after one of those (with IO
// stopped). Allocates the scratch on first attach, never in the callback.
bool N60RealtimeAudioBridgeSetUnifiedGraph(
    N60RealtimeAudioBridge * _Nonnull bridge,
    void * _Nullable graph,
    uint32_t maxFrames,
    double sampleRate
);
// E6 S12h part 2b. As SetUnifiedGraph for a graph with `lanes` (2...8) input and output lanes: the stereo graph that
// carries the Quiet Zone feed's appended lanes (programme pair, then anti-noise sources and the error lane). Input
// lanes past the second are zero, the output is read from lanes 0 and 1. `lanes` is fixed by the first attach.
bool N60RealtimeAudioBridgeSetUnifiedGraphLanes(
    N60RealtimeAudioBridge * _Nonnull bridge,
    void * _Nullable graph,
    uint32_t maxFrames,
    double sampleRate,
    uint32_t lanes
);
// E6 S8e. Control thread, IO stopped or the graph not yet attached. Registers this bridge's AU rack as the host callback
// of the graph's EXTERNAL stage (the graph must have one, at the rack's position) and lets the graph render rack routes.
// Returns false without a configured rack or when the graph refuses. Call after ConfigureAudioUnitRack and before the
// graph is attached. Unbind (before the rack or the graph is freed) clears the callback.
bool N60RealtimeAudioBridgeBindRackToGraph(N60RealtimeAudioBridge * _Nonnull bridge, void * _Nonnull graph);
// E6 S12h part 2b. As BindRackToGraph for a graph whose EXTERNAL stage is an N60AncLaneFeed (stereo Quiet Zone): the rack
// runs first inside the feed as its inner processor (lanes 0 and 1), so the two share the single stage. Unbind clears
// only the inner processor. `feed` is the N60AncLaneFeed pointer and must outlive the binding.
bool N60RealtimeAudioBridgeBindRackToAncFeed(N60RealtimeAudioBridge * _Nonnull bridge, void * _Nonnull graph, void * _Nonnull feed);
// Lifetime: ReleaseUnifiedGraph and Destroy unbind automatically, so call ReleaseUnifiedGraph (or Unbind) before the graph is destroyed. IO must be stopped while binding or unbinding.
void N60RealtimeAudioBridgeUnbindRackFromGraph(N60RealtimeAudioBridge * _Nonnull bridge, void * _Nullable graph);
// Drops the graph reference; the callback outputs silence until the next attach. IO must be stopped.
void N60RealtimeAudioBridgeReleaseUnifiedGraph(N60RealtimeAudioBridge * _Nonnull bridge);
// True while a graph is attached and wanted (a detach in progress reads false).
bool N60RealtimeAudioBridgeUnifiedGraphActive(const N60RealtimeAudioBridge * _Nonnull bridge);
// True when the last block was rendered by the graph.
bool N60RealtimeAudioBridgeUnifiedGraphRunning(const N60RealtimeAudioBridge * _Nonnull bridge);
// Output callbacks that found no graph to run (and wrote silence) since the last Reset.
uint64_t N60RealtimeAudioBridgeUngraphedOutputCallbacks(const N60RealtimeAudioBridge * _Nonnull bridge);
void N60RealtimeAudioBridgeReset(N60RealtimeAudioBridge * _Nonnull bridge);
void N60RealtimeAudioBridgeSetOutputGain(N60RealtimeAudioBridge * _Nonnull bridge, float gain);
void N60RealtimeAudioBridgeSetTransitionGainImmediate(
    N60RealtimeAudioBridge * _Nonnull bridge,
    float gain
);
void N60RealtimeAudioBridgeRampTransitionGain(
    N60RealtimeAudioBridge * _Nonnull bridge,
    float targetGain,
    uint32_t transitionFrames
);
void N60RealtimeAudioBridgeConfigureOutputGate(
    N60RealtimeAudioBridge * _Nonnull bridge,
    uint32_t minimumBufferedFrames,
    uint32_t fadeInFrames
);

// Control-plane only. When configured, capture remains in the tap's native
// clock domain and the output callback consumes stereo frames at the selected
// output device's native rate through the PR69 adaptive SRC. Matched-rate
// sessions leave this disabled and retain the original direct SPSC path.
bool N60RealtimeAudioBridgeConfigureAdaptiveSampleRate(
    N60RealtimeAudioBridge * _Nonnull bridge,
    double inputSampleRate,
    double outputSampleRate,
    uint32_t targetBufferedInputFrames
);
// E37 S2b (behind e37.clock-sync; the Swift session chooses this or the legacy configure, never both). Control-plane
// only, before callbacks start. The capture IOProc becomes the clock core's master and the output IOProc its satellite
// (program mode: never mutes for lock; see n60/clock.h). Sized from the two devices' buffer frames by
// n60_clock_ring_sizing; returns false when that sizing is refused (above the ring cap) or allocation fails. Equal rates
// (within 0.5 Hz) return true and leave the plain ring in place, as the legacy configure does.
bool N60RealtimeAudioBridgeConfigureClockSync(
    N60RealtimeAudioBridge * _Nonnull bridge,
    double inputSampleRate,
    double outputSampleRate,
    uint32_t inputBufferFrames,
    uint32_t outputBufferFrames
);
bool N60RealtimeAudioBridgeAdaptiveSampleRateEnabled(
    const N60RealtimeAudioBridge * _Nonnull bridge
);

// E25 S8a: folds a wider program source (3..16 tap channels, device channel order) onto the stereo ring in the
// capture callback with two rows of channelCount gains. Call before IO starts; the matrix is immutable until the
// bridge is destroyed. Returns false (and changes nothing) when adaptive sample-rate conversion is configured, a fold
// is already installed, the count is outside 3..16 or a gain is not finite. With no fold the capture is unchanged.
bool N60RealtimeAudioBridgeConfigureProgramFold(
    N60RealtimeAudioBridge * _Nonnull bridge,
    const float * _Nonnull left,
    const float * _Nonnull right,
    uint32_t channelCount
);
bool N60RealtimeAudioBridgeProgramFoldConfigured(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
// E35 S3 part 5 (G6): the capture fold renders the program through the virtual-speaker renderer (n60/xtc_surround.h)
// instead of a gain matrix, for the crosstalk canceller on the output. Same rules as ConfigureProgramFold: before IO
// starts, once, never with adaptive rate conversion or clock sync, 3..16 channels. The caller owns the renderer and
// frees it only after N60RealtimeAudioBridgeDestroy.
struct n60_xtc_surround;
bool N60RealtimeAudioBridgeConfigureProgramFoldVirtual(
    N60RealtimeAudioBridge * _Nonnull bridge,
    struct n60_xtc_surround * _Nonnull renderer,
    uint32_t channelCount
);
bool N60RealtimeAudioBridgeProgramFoldVirtual(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
// Control-plane only. Configure before callbacks start. The processor context
// remains owned by the Swift transport session for the entire IOProc lifetime.
bool N60RealtimeAudioBridgeConfigureAudioUnitRack(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60AudioUnitLiveRackProcessor processor
);
// Full render-kernel metering remains available for engineering/detailed meter
// surfaces. This is intentionally independent from the lightweight Dashboard VU
// pipeline below.
void N60RealtimeAudioBridgeSetMeteringDemand(bool enabled);
bool N60RealtimeAudioBridgeMeteringDemand(void);

// Signature Dashboard VUs use an output-only bridge meter. Demand is read once
// per physical-output callback and only that output meter advances while enabled.
void N60RealtimeAudioBridgeSetOutputVUMeterDemand(bool enabled);
bool N60RealtimeAudioBridgeOutputVUMeterDemand(void);
N60OutputVUMeterSnapshot N60RealtimeAudioBridgeGetOutputVUMeterSnapshot(
    const N60RealtimeAudioBridge * _Nonnull bridge
);

// E28 S6: per-route meters for the same-device speaker output map. The callback measures each routed
// bus (after the speaker-bus splitter and driver processing, as written to the DAC channel), keeps the
// maximum block peak and block RMS since the reader last took them, and counts samples above 1.0
// (cumulative, like the other over-range counters). Demand is read once per callback; while it is off
// the callback does no route-meter work. The reader's Take clears peak and RMS (read-and-reset).
// Allocation: none (fixed arrays). Synchronisation: relaxed atomics, a lock-free max-merge for peak and
// RMS, one writer (the output callback) and one reader. Latency: none. Rates: any. Channels: at most
// N60_SPEAKER_OUTPUT_MAX_ROUTES routes. Reset: cleared by the bridge reset and when the map changes.
typedef struct {
    bool enabled;
    uint32_t routeCount;
    N60SpeakerOutputRouteDescriptor routes[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    float peak[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    float rms[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    uint64_t overRangeSamples[N60_SPEAKER_OUTPUT_MAX_ROUTES];
} N60RouteMeterSnapshot;

typedef struct {
    float peak[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    double squareSum[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    uint64_t overRange[N60_SPEAKER_OUTPUT_MAX_ROUTES];
} N60RouteMeterAccumulator;

void N60RealtimeAudioBridgeSetRouteMeterDemand(bool enabled);
bool N60RealtimeAudioBridgeRouteMeterDemand(void);
// Control thread. Returns the maxima since the previous call and clears them.
N60RouteMeterSnapshot N60RealtimeAudioBridgeTakeRouteMeterSnapshot(
    N60RealtimeAudioBridge * _Nonnull bridge
);
// Callback helpers, exposed so a harness can drive them without Core Audio.
void N60RouteMeterAccumulate(
    N60RouteMeterAccumulator * _Nonnull accumulator,
    const N60SameDeviceOutputMap * _Nonnull map,
    const N60SpeakerBusFrame * _Nonnull frame
);

// Block form (E20 S11): `busSamples` is N60SpeakerOutputBusCount arrays of `frameCount` samples; the same peak, square sum and
// over-range counts as `frameCount` N60RouteMeterAccumulate calls. No allocation or locking.
void N60RouteMeterAccumulateBlock(
    N60RouteMeterAccumulator * _Nonnull accumulator,
    const N60SameDeviceOutputMap * _Nonnull map,
    const float * _Nonnull const * _Nonnull busSamples,
    uint32_t frameCount
);
void N60RealtimeAudioBridgePublishRouteMeter(
    N60RealtimeAudioBridge * _Nonnull bridge,
    const N60RouteMeterAccumulator * _Nonnull accumulator,
    uint32_t routeCount,
    uint32_t frameCount
);

// Spectrum and stereo analysis share one bounded SPSC capture ring. The
// physical-output callback writes exact render Input and DSP Output samples
// only while one of these demand bits is active. Consumers read/copy off the
// realtime thread; unread samples are never overwritten.
void N60RealtimeAudioBridgeSetAnalysisDemand(
    N60RealtimeAudioBridge * _Nonnull bridge,
    uint32_t demandMask
);
uint32_t N60RealtimeAudioBridgeAnalysisDemand(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
// Consumer-side operation. The analysis worker is the sole owner of
// the ring read index and calls this off the realtime thread when a
// demand generation changes.
void N60RealtimeAudioBridgeDiscardAnalysisFrames(
    N60RealtimeAudioBridge * _Nonnull bridge
);
N60AnalysisCaptureSnapshot N60RealtimeAudioBridgeGetAnalysisCaptureSnapshot(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
uint32_t N60RealtimeAudioBridgeReadAnalysisFrames(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60AnalysisFrame * _Nonnull destination,
    uint32_t capacityFrames
);

// PR89 uses a second SPSC ring so Ambient Compensation never competes with
// ProductionAnalysisWorker for the analysis-ring read index. Frames contain the
// final stereo values after normal DSP/output gain/transition gain and before
// physical speaker-bus mapping.
void N60RealtimeAudioBridgeSetAmbientReferenceDemand(
    N60RealtimeAudioBridge * _Nonnull bridge,
    bool enabled
);
bool N60RealtimeAudioBridgeAmbientReferenceDemand(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
void N60RealtimeAudioBridgeDiscardAmbientReferenceFrames(
    N60RealtimeAudioBridge * _Nonnull bridge
);
N60AmbientPlaybackReferenceSnapshot
N60RealtimeAudioBridgeGetAmbientReferenceSnapshot(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
uint32_t N60RealtimeAudioBridgeReadAmbientReferenceFrames(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60AmbientPlaybackReferenceFrame * _Nonnull destination,
    uint32_t capacityFrames
);

// E4 S22b1: the samples written to the physical output (after master gain and fades, including
// any tonal anti-noise), with one host-time anchor per callback, for the feed-forward echo model.
// Single producer (render callback), single consumer (control plane). A callback is recorded
// whole or not at all. The tap is the final stereo mix before any same-device speaker-bus split
// or driver processing. Only the consumer moves the read indices: after enabling demand it drains
// both rings, and any change in the dropped counters is a gap (RestartDrive). Off by default; Swift enables it only behind e4.feedforward-live.
void N60RealtimeAudioBridgeSetSpeakerDriveDemand(
    N60RealtimeAudioBridge * _Nonnull bridge,
    bool enabled
);
bool N60RealtimeAudioBridgeSpeakerDriveDemand(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
N60SpeakerDriveSnapshot N60RealtimeAudioBridgeGetSpeakerDriveSnapshot(
    const N60RealtimeAudioBridge * _Nonnull bridge
);
uint32_t N60RealtimeAudioBridgeReadSpeakerDriveFrames(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60AmbientPlaybackReferenceFrame * _Nonnull destination,
    uint32_t capacityFrames
);
/// E4 S25b: as ReadSpeakerDriveFrames, and the feed-forward anti-noise alone at the same indices
/// (the second drive signal; error-side echo removal leaves it out). Advances the read index once.
uint32_t N60RealtimeAudioBridgeReadSpeakerDriveFramesWithFeedForward(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60AmbientPlaybackReferenceFrame * _Nonnull destination,
    N60AmbientPlaybackReferenceFrame * _Nonnull feedForwardDestination,
    uint32_t capacityFrames
);
uint32_t N60RealtimeAudioBridgeReadSpeakerDriveAnchors(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60SpeakerDriveAnchor * _Nonnull destination,
    uint32_t capacityAnchors
);

/// Passive output callback timing only. It is NOT measured DAC latency or
/// authorization for anti-noise output.
N60FeedForwardOutputTimingSnapshot
N60RealtimeAudioBridgeGetFeedForwardOutputTimingSnapshot(
    const N60RealtimeAudioBridge * _Nonnull bridge
);

N60RealtimeAudioBridgeSnapshot N60RealtimeAudioBridgeGetSnapshot(const N60RealtimeAudioBridge * _Nonnull bridge);
N60StereoBridgeDiagnostics N60RealtimeAudioBridgeGetRenderDiagnostics(
    const N60RealtimeAudioBridge * _Nonnull bridge
);

// Session setup operation. Configure only while physical output callbacks
// are stopped; the realtime callback reads the copied fixed-size map directly.
bool N60RealtimeAudioBridgeConfigureSameDeviceOutputMap(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60SameDeviceOutputMap map
);
bool N60RealtimeAudioBridgeConfigureSpeakerBusSplitter(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60SpeakerBusSplitterSnapshot snapshot
);
bool N60RealtimeAudioBridgeConfigureSpeakerDriverProcessing(
    N60RealtimeAudioBridge * _Nonnull bridge,
    N60SpeakerDriverProcessingSnapshot snapshot
);

/// Control-plane/offline protected-driver excitation renderer.
///
/// This deliberately reuses the production speaker bus splitter followed by
/// the production per-driver processor. It accepts ONLY split Low/Mid/High
/// buses whose configured driver path is enabled and limiter-protected.
/// It does not route audio to hardware and must not be called from a realtime
/// callback.
bool N60ProtectedSpeakerBusRenderProgram(
    const float * _Nonnull monoInput,
    uint32_t frameCount,
    N60SpeakerOutputBus targetBus,
    N60SpeakerBusSplitterSnapshot splitterSnapshot,
    N60SpeakerDriverProcessingSnapshot driverSnapshot,
    float * _Nonnull output
);

/// E26 S2c: control-plane/offline renderer of a pre-split feed (left or right) through the
/// production speaker bus splitter and, when `driverSnapshot` is valid and enabled, the
/// production per-driver processor. Writes every bus (`N60SpeakerOutputBusCount` floats per
/// frame, frame-major) so a measurement can model all of what the feed reaches, sub lane
/// included. Fresh zeroed state each call; allocates, so it must not be called from a realtime
/// callback. `output` must hold `frameCount * N60SpeakerOutputBusCount` floats. Returns false for a
/// disabled or invalid splitter or a non-finite sample.
bool N60SpeakerBusRenderFeed(
    const float * _Nonnull monoInput,
    uint32_t frameCount,
    bool feedIsLeft,
    N60SpeakerBusSplitterSnapshot splitterSnapshot,
    N60SpeakerDriverProcessingSnapshot driverSnapshot,
    float * _Nonnull output
);

// Writes one frame to an arbitrary Core Audio output buffer layout. Every
// physical channel represented by the AudioBufferList is zeroed first; mapped
// channels then receive their logical-bus value. No allocation or locking.
bool N60SameDeviceOutputMapWriteAudioBufferList(
    const N60SameDeviceOutputMap * _Nonnull map,
    const N60SpeakerBusFrame * _Nonnull frame,
    AudioBufferList * _Nonnull outputData,
    uint32_t frameIndex
);

// Tile form (E21 S12 part 5, G62): `frameCount` frames from `firstFrameIndex`, validated once. No allocation or locking.
bool N60SameDeviceOutputMapWriteAudioBufferListFrames(
    const N60SameDeviceOutputMap * _Nonnull map,
    const N60SpeakerBusFrame * _Nonnull frames,
    uint32_t frameCount,
    AudioBufferList * _Nonnull outputData,
    uint32_t firstFrameIndex
);

// Structure-of-arrays tile form (E20 S11): `busSamples` is N60SpeakerOutputBusCount arrays of `frameCount` samples. No allocation or locking.
bool N60SameDeviceOutputMapWriteAudioBufferListBusBlocks(
    const N60SameDeviceOutputMap * _Nonnull map,
    const float * _Nonnull const * _Nonnull busSamples,
    uint32_t frameCount,
    AudioBufferList * _Nonnull outputData,
    uint32_t firstFrameIndex
);

N60_RT_NONBLOCKING_C OSStatus N60CaptureIOProc(
    AudioDeviceID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
);

N60_RT_NONBLOCKING_C OSStatus N60OutputIOProc(
    AudioDeviceID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
);

#ifdef __cplusplus
}
#endif

#endif