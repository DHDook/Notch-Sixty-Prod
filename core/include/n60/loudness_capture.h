#ifndef N60LoudnessCapture_h
#define N60LoudnessCapture_h

// E28 S6b: demand-gated capture of the semantic program channels for BS.1770-4 loudness on the N-channel and binaural
// bridges (design note 6). One single-producer single-consumer ring of paired Input and Output frames:
//   Input  = the program channels as the render path sees them (after the AU rack or resampler when present; binaural: after program gain), in semantic role order (subwoofer lanes excluded);
//   Output = the same channel order after the whole render (graph, protection, master gain), then one channel per driven
//            subwoofer feed (E9 S10, after the limiter and master gain), or the two ear signals on the binaural bridge. A bridge that cannot map its output back to program roles creates the ring with no
//            output channels.
//
// Realtime contract (docs/REALTIME_RULES.md):
//   Allocation:       none on the audio thread. N60LoudnessCaptureCreate allocates only the header; both planes, sized
//                     to this ring's own input and output channel counts, are allocated by the first
//                     N60LoudnessCaptureSetDemand(true) on the consumer thread and kept until Destroy (never freed
//                     while the producer may run). A session no view asks for holds no planes (E21 S14 part 3, E28 G32).
//   Synchronisation:  the callback is the only writer of the write index and the consumer the only writer of the read
//                     index (acquire/release); the demand word is a release store and an acquire load, and it also
//                     publishes the planes: the producer touches them only after BeginBlock sees demand. No locks.
//                     SetDemand, Discard, Read and ReservedBytes belong to one consumer thread.
//   Latency:          0. The ring only copies; it adds nothing to the render path.
//   Sample rate:      capacity is sized at creation to a quarter of a second at the session rate, so any of the eight
//                     standard rates (44.1 to 384 kHz) survives a worker that drains every 50 ms.
//   Channels:         1 to N60_MAX_PROGRAM_CHANNELS input channels, 0 to N60_LOUDNESS_CAPTURE_MAX_OUTPUT_CHANNELS output channels.
//   Reset:            the consumer discards pending frames by moving the read index to the write index; counters keep
//                     counting. Unread frames are never overwritten: a full ring drops new frames and counts them.

#include "n60/c_atomic.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "n60/program_layout.h"

#include "n60/c_inline.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_LOUDNESS_CAPTURE_MIN_CAPACITY_FRAMES 4096u
#define N60_LOUDNESS_CAPTURE_MAX_CAPACITY_FRAMES (1u << 20)
/// Output plane ceiling: every program role plus up to 8 subwoofer feeds (`N60_LIVE_MAX_GRAPH_SUBWOOFERS`).
#define N60_LOUDNESS_CAPTURE_MAX_SUB_FEEDS 8u
#define N60_LOUDNESS_CAPTURE_MAX_OUTPUT_CHANNELS (N60_MAX_PROGRAM_CHANNELS + N60_LOUDNESS_CAPTURE_MAX_SUB_FEEDS)

typedef struct {
    uint32_t inputChannels;
    uint32_t outputChannels;
    uint32_t capacityFrames;
    uint32_t mask;
    float * _Nullable input;
    float * _Nullable output;
    N60_ATOMIC(uint32_t) demand;
    N60_ATOMIC(uint64_t) writeIndex;
    N60_ATOMIC(uint64_t) readIndex;
    N60_ATOMIC(uint64_t) capturedFrames;
    N60_ATOMIC(uint64_t) droppedFrames;
} N60LoudnessCapture;

/// Where one callback block lands in the ring. `frames` is 0 when there is no demand or no room.
typedef struct {
    uint64_t base;
    uint32_t frames;
} N60LoudnessCaptureBlock;

typedef struct {
    uint32_t demand;
    uint32_t availableFrames;
    uint64_t capturedFrames;
    uint64_t droppedFrames;
} N60LoudnessCaptureSnapshot;

uint32_t N60LoudnessCaptureCapacityForRate(double sampleRate);

/// Control plane only. Returns NULL on a bad channel count or allocation failure. Allocates the header only.
N60LoudnessCapture * _Nullable N60LoudnessCaptureCreate(
    uint32_t inputChannels, uint32_t outputChannels, double sampleRate
);

void N60LoudnessCaptureDestroy(N60LoudnessCapture * _Nullable capture);

/// Consumer side. `true` allocates the planes on first use (off the callback); if that allocation fails, demand stays off
/// and nothing is captured (`N60LoudnessCaptureDemand` reads false). `false` keeps the planes for the next demand.
void N60LoudnessCaptureSetDemand(N60LoudnessCapture * _Nullable capture, bool enabled);

/// Consumer side only. Bytes held by the two planes: 0 until the first demand, then capacity x (input + output
/// channels) x sizeof(float).
uint64_t N60LoudnessCaptureReservedBytes(const N60LoudnessCapture * _Nullable capture);

bool N60LoudnessCaptureDemand(const N60LoudnessCapture * _Nullable capture);

/// Consumer side: drop everything pending (a rate change, a demand restart).
void N60LoudnessCaptureDiscard(N60LoudnessCapture * _Nullable capture);

N60LoudnessCaptureSnapshot N60LoudnessCaptureGetSnapshot(const N60LoudnessCapture * _Nullable capture);

// MARK: Producer (audio callback)

/// Start a block of `frameCount` frames. Cheap when demand is off: one atomic load.
N60LoudnessCaptureBlock N60LoudnessCaptureBeginBlock(
    N60LoudnessCapture * _Nullable capture, uint32_t frameCount
);

/// Write one frame of input channels (`inputChannels` values). Also clears the paired output slot, so a frame the render
/// path never reaches reads as silence rather than the previous lap's value.
N60_INLINE void N60LoudnessCaptureWriteInput(
    N60LoudnessCapture * _Nonnull capture, N60LoudnessCaptureBlock block, uint32_t frameIndex,
    const float * _Nonnull channels
) {
    if (frameIndex >= block.frames) return;
    const size_t slot = (size_t)((block.base + frameIndex) & capture->mask);
    memcpy(capture->input + slot * capture->inputChannels, channels, (size_t)capture->inputChannels * sizeof(float));
    if (capture->output != NULL) {
        memset(capture->output + slot * capture->outputChannels, 0, (size_t)capture->outputChannels * sizeof(float));
    }
}

/// Write one frame of output channels (`outputChannels` values).
N60_INLINE void N60LoudnessCaptureWriteOutput(
    N60LoudnessCapture * _Nonnull capture, N60LoudnessCaptureBlock block, uint32_t frameIndex,
    const float * _Nonnull channels
) {
    if (frameIndex >= block.frames || capture->output == NULL) return;
    const size_t slot = (size_t)((block.base + frameIndex) & capture->mask);
    memcpy(capture->output + slot * capture->outputChannels, channels, (size_t)capture->outputChannels * sizeof(float));
}

/// Publish the block. Call once, after the last write of the callback.
void N60LoudnessCaptureCommit(N60LoudnessCapture * _Nonnull capture, N60LoudnessCaptureBlock block);

// MARK: Consumer (analysis worker)

/// Copy up to `capacityFrames` frames into interleaved destinations. Returns the frames read. `output` may be NULL when
/// the ring has no output channels.
uint32_t N60LoudnessCaptureRead(
    N60LoudnessCapture * _Nonnull capture, float * _Nonnull input, float * _Nullable output, uint32_t capacityFrames
);

#ifdef __cplusplus
}
#endif

#endif
