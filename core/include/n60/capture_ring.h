#ifndef N60_CAPTURE_RING_H
#define N60_CAPTURE_RING_H

/* Bounded single-producer, single-consumer capture ring (E21 S12 part 4, G34). The stereo bridge uses three: the
 * Input/DSP-Output analysis ring, the Ambient playback reference ring and the speaker-drive ring (two planes, with
 * host-time anchors). Ported from the rings inside N60RealtimeAudioBridge.c; behaviour is unchanged.
 * The producer (output callback) never waits and never overwrites unread data: it records what fits and counts the rest
 * as dropped. The consumer (control plane or a worker) is the only writer of the read index.
 * Allocation: Create/Destroy only (control thread). BeginWrite, the writer helpers, Commit, Read*, Snapshot, Discard
 * and demand accessors never allocate or lock and are wait-free. Reset needs producer and consumer stopped.
 * Latency: none. Rate: independent (counts frames). Elements are opaque `elementBytes` records.
 * Sizing: the bridge uses 65536 (analysis), 131072 (ambient reference) and 262144 (speaker drive) frames, about 0.17, 0.34
 * and 0.68 s at 384 kHz. Channels: not applicable. With anchors (anchorCapacity != 0) a callback is recorded whole or not at all so the anchors
 * stay exact; without anchors it records as many frames as fit. */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "n60/host.h"

#ifdef __cplusplus
extern "C" {
#endif

/// One callback's place in an anchored ring: `firstFrameIndex` counts frames written since Reset (only increases).
typedef struct {
    uint64_t outputHostTime;
    uint64_t firstFrameIndex;
    uint32_t frames;
    uint32_t reserved;
} N60CaptureRingAnchor;

typedef struct {
    uint32_t demand;
    uint32_t availableFrames;
    uint32_t availableAnchors;
    uint64_t capturedFrames;
    uint64_t droppedFrames;
    uint64_t droppedAnchors;
} N60CaptureRingSnapshot;

typedef struct N60CaptureRing N60CaptureRing;

/// A callback-local write cursor. Slots are plain memory; nothing is visible to the reader until Commit.
typedef struct {
    uint8_t * _Nullable planes[2];
    uint64_t writeIndex;
    uint64_t anchorWriteIndex;
    uint32_t framesToWrite;
    uint32_t index;
    uint32_t mask;
    uint32_t elementBytes;
} N60CaptureRingWriter;

/// `capacityFrames` must be a power of two; `planes` 1 or 2 (a second plane shares the same indices); `anchorCapacity`
/// 0 or a power of two.
N60CaptureRing * _Nullable N60CaptureRingCreate(
    uint32_t capacityFrames, uint32_t elementBytes, uint32_t planes, uint32_t anchorCapacity);
void N60CaptureRingDestroy(N60CaptureRing * _Nullable ring);
/// Control thread only, producer and consumer stopped: indices, counters and demand return to zero.
void N60CaptureRingReset(N60CaptureRing * _Nonnull ring);

void N60CaptureRingSetDemand(N60CaptureRing * _Nonnull ring, uint32_t demand) N60_HOST_EFFECTS;
/// Sets demand and returns the previous value (acquire-release).
uint32_t N60CaptureRingExchangeDemand(N60CaptureRing * _Nonnull ring, uint32_t demand) N60_HOST_EFFECTS;
uint32_t N60CaptureRingDemand(const N60CaptureRing * _Nonnull ring) N60_HOST_EFFECTS;
/// Consumer side: drops everything unread (read index = write index; anchors are untouched).
void N60CaptureRingDiscard(N60CaptureRing * _Nonnull ring) N60_HOST_EFFECTS;
void N60CaptureRingGetSnapshot(const N60CaptureRing * _Nonnull ring, N60CaptureRingSnapshot * _Nonnull out) N60_HOST_EFFECTS;

/// Producer: prepares a write of up to `frames` frames. Fills `writer` (framesToWrite may be 0).
void N60CaptureRingBeginWrite(N60CaptureRing * _Nonnull ring, uint32_t frames, N60CaptureRingWriter * _Nonnull writer) N60_HOST_EFFECTS;
/// Producer: publishes `writer->framesToWrite` frames written through the cursor, counts the `requestedFrames` shortfall
/// as dropped, and (anchored rings) publishes the anchor first. `anchorReserved` goes into the anchor.
void N60CaptureRingCommit(
    N60CaptureRing * _Nonnull ring,
    const N60CaptureRingWriter * _Nonnull writer,
    uint32_t requestedFrames,
    uint64_t outputHostTime,
    uint32_t anchorReserved) N60_HOST_EFFECTS;

static inline void * _Nonnull N60CaptureRingWriterSlot(const N60CaptureRingWriter * _Nonnull w, uint32_t plane) {
    return w->planes[plane] + (size_t)w->index * w->elementBytes;
}
static inline void N60CaptureRingWriterAdvance(N60CaptureRingWriter * _Nonnull w) {
    w->index = (w->index + 1u) & w->mask;
}

/// Consumer: copies up to `capacityFrames` frames (plane 0 into `destination`, plane 1 into `destination2` when both
/// are given) and advances the read index once. Returns the frame count.
uint32_t N60CaptureRingRead(
    N60CaptureRing * _Nonnull ring,
    void * _Nonnull destination,
    void * _Nullable destination2,
    uint32_t capacityFrames) N60_HOST_EFFECTS;
uint32_t N60CaptureRingReadAnchors(
    N60CaptureRing * _Nonnull ring, N60CaptureRingAnchor * _Nonnull destination, uint32_t capacityAnchors) N60_HOST_EFFECTS;

#ifdef __cplusplus
}
#endif
#endif
