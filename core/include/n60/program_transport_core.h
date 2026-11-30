#ifndef N60_PROGRAM_TRANSPORT_CORE_H
#define N60_PROGRAM_TRANSPORT_CORE_H

/* Program transport ring (single producer, single consumer) of canonical program frames.
 * E21 S12 part 3: ported to C++ in core/src/program/program_transport_core.cpp. The struct is opaque; the
 * counters are std::atomic inside the implementation.
 * Allocation: Create and Destroy allocate and free, control thread only. Enqueue, Dequeue, Record and
 * GetSnapshot never allocate or lock and are wait-free. Reset needs the producer and consumer stopped.
 * Latency: none added (a ring of `capacityFrames` frames). Rate: independent of sample rate.
 * Channels: at most N60_MAX_PROGRAM_CHANNELS per frame. */
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#include "n60/program_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    float channels[N60_MAX_PROGRAM_CHANNELS];
} N60ProgramTransportFrame;

typedef struct {
    uint64_t capturedFrames;
    uint64_t consumedFrames;
    uint64_t overrunFrames;
    uint64_t underrunFrames;
    uint64_t unsupportedBufferLayouts;
    uint32_t bufferedFrames;
} N60ProgramTransportSnapshot;

typedef struct N60ProgramTransport N60ProgramTransport;

N60ProgramTransport * _Nullable N60ProgramTransportCreate(
    uint32_t capacityFrames,
    N60ProgramChannelLayout canonicalLayout
);
void N60ProgramTransportDestroy(N60ProgramTransport * _Nullable transport);
/// Control-plane reset only; producer/consumer callbacks must be stopped.
void N60ProgramTransportReset(N60ProgramTransport * _Nullable transport);
bool N60ProgramTransportLayoutMatches(
    const N60ProgramTransport * _Nullable transport,
    const N60ProgramChannelLayout * _Nullable layout
);
/// Realtime SPSC producer primitive. Never overwrites unread frames.
bool N60ProgramTransportEnqueueFrame(
    N60ProgramTransport * _Nonnull transport,
    const N60ProgramTransportFrame * _Nonnull frame
);
/// Realtime SPSC consumer primitive. Empty reads return silence and count one
/// underrun frame so the future output callback can fail closed without stale data.
bool N60ProgramTransportDequeueFrame(
    N60ProgramTransport * _Nonnull transport,
    N60ProgramTransportFrame * _Nonnull frameOut
);
uint32_t N60ProgramTransportCapacityFrames(const N60ProgramTransport * _Nullable transport);
/// Callback producing canonical frame `frameIndex` of the block being written; false stops the batch (counted as unsupported).
typedef bool (*N60ProgramTransportFrameSource)(void * _Nullable context, uint32_t frameIndex, N60ProgramTransportFrame * _Nonnull frameOut);
/// Realtime batch producer: latches the indices once, writes up to `frameCount` frames that fit, publishes once.
/// Frames that do not fit count as overrun. Returns frames written.
uint32_t N60ProgramTransportEnqueueBatch(
    N60ProgramTransport * _Nonnull transport,
    uint32_t frameCount,
    N60ProgramTransportFrameSource _Nonnull source,
    void * _Nullable context
);
void N60ProgramTransportRecordUnsupportedBufferLayout(N60ProgramTransport * _Nullable transport);
N60ProgramTransportSnapshot N60ProgramTransportGetSnapshot(const N60ProgramTransport * _Nullable transport);

#ifdef __cplusplus
}
#endif

#endif
