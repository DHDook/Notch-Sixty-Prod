#ifndef N60_SPEAKER_OUTPUT_MAP_H
#define N60_SPEAKER_OUTPUT_MAP_H

/* Same-device speaker output routing (E21 S12 part 4, G34): the logical speaker buses, one frame of bus values and the
 * immutable map from buses to physical output channels. Ported from N60RealtimeAudioBridge.{h,c}; names unchanged.
 * Allocation: none. Synchronisation: none; the map is built off the realtime thread and only read in the callback.
 * Latency: 0. Rate: independent. Channels: at most N60_SPEAKER_OUTPUT_MAX_ROUTES routes onto any physical count.
 * Reset: the structs are plain values. The platform backend turns its buffer list into N60OutputBuffer views (the
 * layout equals Core Audio's AudioBuffer, so the macOS backend passes its list through unchanged). */
#include <stdbool.h>
#include <stdint.h>

#include "n60/block_meter.h"
#include "n60/host.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_SPEAKER_OUTPUT_MAX_ROUTES 8u

typedef enum {
    N60SpeakerOutputBusLeftFullRange = 0,
    N60SpeakerOutputBusRightFullRange = 1,
    N60SpeakerOutputBusLeftLow = 2,
    N60SpeakerOutputBusRightLow = 3,
    N60SpeakerOutputBusLeftMid = 4,
    N60SpeakerOutputBusRightMid = 5,
    N60SpeakerOutputBusLeftHigh = 6,
    N60SpeakerOutputBusRightHigh = 7,
    N60SpeakerOutputBusSubMono = 8,
    N60SpeakerOutputBusCount = 9,
} N60SpeakerOutputBus;

typedef struct {
    float values[N60SpeakerOutputBusCount];
} N60SpeakerBusFrame;

typedef struct {
    N60SpeakerOutputBus bus;
    uint32_t physicalChannelIndex;
} N60SpeakerOutputRouteDescriptor;

typedef struct {
    bool valid;
    uint32_t physicalChannelCount;
    uint32_t routeCount;
    N60SpeakerOutputRouteDescriptor routes[N60_SPEAKER_OUTPUT_MAX_ROUTES];
} N60SameDeviceOutputMap;

/* One interleaved float output buffer: `channels` interleaved channels, `byteSize` bytes at `data`. Same layout as Core
 * Audio's AudioBuffer (channels, byte size, data pointer). */
typedef struct {
    uint32_t channels;
    uint32_t byteSize;
    void * _Nullable data;
} N60OutputBuffer;

N60SpeakerBusFrame N60SpeakerBusFrameMakeSilence(void) N60_HOST_EFFECTS;
bool N60SpeakerBusFrameSet(N60SpeakerBusFrame * _Nonnull frame, N60SpeakerOutputBus bus, float value) N60_HOST_EFFECTS;
float N60SpeakerBusFrameGet(const N60SpeakerBusFrame * _Nonnull frame, N60SpeakerOutputBus bus) N60_HOST_EFFECTS;

bool N60SameDeviceOutputMapCompile(
    uint32_t physicalChannelCount,
    const N60SpeakerOutputRouteDescriptor * _Nonnull routes,
    uint32_t routeCount,
    N60SameDeviceOutputMap * _Nonnull mapOut
);
bool N60SameDeviceOutputMapValueForChannel(
    const N60SameDeviceOutputMap * _Nonnull map,
    const N60SpeakerBusFrame * _Nonnull frame,
    uint32_t physicalChannelIndex,
    float * _Nonnull valueOut
) N60_HOST_EFFECTS;
/* Writes one frame across an arbitrary buffer layout: every channel of every buffer is zeroed first, then each routed
 * channel receives its bus value. Returns false (nothing written) when a buffer cannot hold frame `frameIndex` or the
 * buffers carry fewer channels than the map needs. */
bool N60SameDeviceOutputMapWriteFrame(
    const N60SameDeviceOutputMap * _Nonnull map,
    const N60SpeakerBusFrame * _Nonnull frame,
    const N60OutputBuffer * _Nullable buffers,
    uint32_t bufferCount,
    uint32_t frameIndex
) N60_HOST_EFFECTS;

/* Tile form of WriteFrame (E21 S12 part 5, G62): writes `frameCount` consecutive frames starting at `firstFrameIndex` in one
 * call. The buffers are validated once and each route is resolved to its buffer and channel once, so the per-frame cost is
 * one load and one store per route (no out-of-unit call per frame). All or nothing: returns false and writes nothing when
 * the last frame is not addressable or the buffers carry fewer channels than the map needs. Same result as `frameCount`
 * WriteFrame calls. */
bool N60SameDeviceOutputMapWriteFrames(
    const N60SameDeviceOutputMap * _Nonnull map,
    const N60SpeakerBusFrame * _Nonnull frames,
    uint32_t frameCount,
    const N60OutputBuffer * _Nullable buffers,
    uint32_t bufferCount,
    uint32_t firstFrameIndex
) N60_HOST_EFFECTS;

/* Structure-of-arrays tile form (E20 S11): `busSamples` is N60SpeakerOutputBusCount arrays of `frameCount` samples, one per
 * bus. Same validation, zeroing and result as WriteFrames given the same values; used by the same-device output path, which
 * processes a tile bus by bus. */
bool N60SameDeviceOutputMapWriteBusBlocks(
    const N60SameDeviceOutputMap * _Nonnull map,
    const float * _Nonnull const * _Nonnull busSamples,
    uint32_t frameCount,
    const N60OutputBuffer * _Nullable buffers,
    uint32_t bufferCount,
    uint32_t firstFrameIndex
) N60_HOST_EFFECTS;

/* Route-meter accumulation (E20 S11 part 2, G51; moved from the bridge): the per-callback peak, sum of squares (double) and
 * over-range count of each routed bus, as written to the DAC channel. NaN is not metered. The bridge publishes the totals
 * with its own atomics. Allocation: none. Synchronisation: none (plain values, one writer). Latency: none. Rate: any.
 * Channels: at most N60_SPEAKER_OUTPUT_MAX_ROUTES routes. Reset: the caller zeroes the accumulator per callback. */
typedef struct {
    float peak[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    double squareSum[N60_SPEAKER_OUTPUT_MAX_ROUTES];
    uint64_t overRange[N60_SPEAKER_OUTPUT_MAX_ROUTES];
} N60RouteMeterAccumulator;

/* One frame of bus values. */
void N60RouteMeterAccumulate(
    N60RouteMeterAccumulator * _Nonnull accumulator,
    const N60SameDeviceOutputMap * _Nonnull map,
    const N60SpeakerBusFrame * _Nonnull frame
) N60_HOST_EFFECTS;

/* Block form: `busSamples` is N60SpeakerOutputBusCount arrays of `frameCount` samples; the same peak, square sum and
 * over-range counts as `frameCount` single-frame calls, bit for bit (the squares are summed in frame order). */
void N60RouteMeterAccumulateBlock(
    N60RouteMeterAccumulator * _Nonnull accumulator,
    const N60SameDeviceOutputMap * _Nonnull map,
    const float * _Nonnull const * _Nonnull busSamples,
    uint32_t frameCount
) N60_HOST_EFFECTS;

#ifdef __cplusplus
}
#endif
#endif
