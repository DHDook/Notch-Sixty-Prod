#include "N60SatelliteOutput.h"
#include "N60HostTime.h"

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// E37 S2. See N60SatelliteOutput.h for the realtime notes. Control-plane functions allocate; the two IOProcs do not.

// Copies `count` channels starting at `first` of an interleaved block (`stride` channels wide) into the flattened channels
// 0..count-1 of `out`, and zeroes any remaining output channels. Realtime.
static void N60SatelliteScatter(
    AudioBufferList *out, const float *block, uint32_t stride, uint32_t first, uint32_t count, uint32_t frames
) {
    uint32_t flat = 0u;
    for (UInt32 b = 0; b < out->mNumberBuffers; ++b) {
        AudioBuffer *buf = &out->mBuffers[b];
        const uint32_t n = buf->mNumberChannels;
        float *dst = (float *)buf->mData;
        if (dst == NULL || n == 0u) continue;
        uint32_t avail = (uint32_t)(buf->mDataByteSize / (sizeof(float) * n));
        const uint32_t rows = avail < frames ? avail : frames;
        for (uint32_t c = 0; c < n; ++c) {
            const uint32_t src = flat + c;
            if (src < count) {
                for (uint32_t f = 0; f < rows; ++f) dst[(size_t)f * n + c] = block[(size_t)f * stride + first + src];
            } else {
                for (uint32_t f = 0; f < rows; ++f) dst[(size_t)f * n + c] = 0.0f;
            }
        }
        flat += n;
    }
}

static void N60SatelliteZero(AudioBufferList *out) {
    if (out == NULL) return;
    for (UInt32 b = 0; b < out->mNumberBuffers; ++b) {
        if (out->mBuffers[b].mData != NULL) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    }
}

N60SatelliteTee *N60SatelliteTeeCreate(
    N60LiveNChannelBridge *bridge, uint32_t physicalChannelCount, uint32_t masterFirst, uint32_t masterCount,
    uint32_t maxFrames
) {
    if (bridge == NULL || physicalChannelCount == 0u || masterCount == 0u || maxFrames == 0u
        || masterFirst + masterCount > physicalChannelCount) return NULL;
    N60SatelliteTee *tee = (N60SatelliteTee *)calloc(1, sizeof(N60SatelliteTee));
    if (tee == NULL) return NULL;
    tee->scratch = (float *)calloc((size_t)physicalChannelCount * maxFrames, sizeof(float));
    if (tee->scratch == NULL) {
        free(tee);
        return NULL;
    }
    tee->bridge = bridge;
    tee->physicalChannelCount = physicalChannelCount;
    tee->masterFirst = masterFirst;
    tee->masterCount = masterCount;
    tee->maxFrames = maxFrames;
    return tee;
}

void N60SatelliteTeeDestroy(N60SatelliteTee *tee) {
    if (tee == NULL) return;
    for (uint32_t i = 0; i < tee->slotCount; ++i) {
        n60_satellite_destroy(tee->slots[i].satellite);
        free(tee->slots[i].pushScratch);
        free(tee->slots[i].renderScratch);
    }
    free(tee->scratch);
    free(tee);
}

int32_t N60SatelliteTeeAddSlot(N60SatelliteTee *tee, uint32_t firstChannel, uint32_t channelCount) {
    if (tee == NULL || tee->slotCount >= N60_SATELLITE_MAX_SLOTS || channelCount == 0u
        || channelCount > N60_CLOCK_MAX_CHANNELS || firstChannel + channelCount > tee->physicalChannelCount) return -1;
    N60SatelliteSlot *slot = &tee->slots[tee->slotCount];
    slot->pushScratch = (float *)calloc((size_t)channelCount * tee->maxFrames, sizeof(float));
    slot->renderScratch = (float *)calloc((size_t)channelCount * tee->maxFrames, sizeof(float));
    if (slot->pushScratch == NULL || slot->renderScratch == NULL) {
        free(slot->pushScratch);
        free(slot->renderScratch);
        slot->pushScratch = NULL;
        slot->renderScratch = NULL;
        return -1;
    }
    slot->firstChannel = firstChannel;
    slot->channelCount = channelCount;
    slot->maxFrames = tee->maxFrames;
    atomic_store(&slot->active, 0u);
    return (int32_t)tee->slotCount++;
}

N60SatelliteSlot *N60SatelliteTeeSlot(N60SatelliteTee *tee, uint32_t slot) {
    return (tee != NULL && slot < tee->slotCount) ? &tee->slots[slot] : NULL;
}

uint64_t N60SatelliteTeeOversizedBlocks(const N60SatelliteTee *tee) {
    return atomic_load_explicit(&tee->oversizedBlocks, memory_order_relaxed);
}

uint64_t N60SatelliteSlotOversizedBlocks(const N60SatelliteSlot *slot) {
    return atomic_load_explicit(&slot->oversizedBlocks, memory_order_relaxed);
}

bool N60SatelliteTeeQuiesce(N60SatelliteTee *tee, uint32_t slot) {
    if (tee == NULL || slot >= tee->slotCount) return false;
    atomic_store(&tee->slots[slot].active, 0u);  // sequentially consistent: pairs with the master's busy/active handshake
    for (int i = 0; i < 400; ++i) {                // 400 x 0.5 ms, control plane
        if (atomic_load(&tee->masterBusy) == 0u) return true;
        usleep(500);
    }
    return false;
}

n60_satellite *N60SatelliteTeeSetSatellite(N60SatelliteTee *tee, uint32_t slot, n60_satellite *satellite) {
    if (tee == NULL || slot >= tee->slotCount) return NULL;
    n60_satellite *old = tee->slots[slot].satellite;
    tee->slots[slot].satellite = satellite;
    return old == satellite ? NULL : old;
}

bool N60SatelliteTeeSetProbe(N60SatelliteTee *tee, n60_clock_probe *probe) {
    if (tee == NULL) return false;
    n60_clock_probe *old = atomic_exchange(&tee->probe, probe);  // sequentially consistent: pairs with the master's busy flag
    if (old == NULL) return true;
    n60_clock_probe_clear(old);
    for (int i = 0; i < 400; ++i) {  // 400 x 0.5 ms, control plane
        if (atomic_load(&tee->masterBusy) == 0u) return true;
        usleep(500);
    }
    return false;
}

void N60SatelliteTeeActivate(N60SatelliteTee *tee, uint32_t slot) {
    if (tee == NULL || slot >= tee->slotCount || tee->slots[slot].satellite == NULL) return;
    n60_clock_probe *probe = atomic_load(&tee->probe);
    if (probe != NULL) n60_clock_probe_clear(probe);  // a probe that spans the restart would measure nothing useful
    n60_satellite_relock(tee->slots[slot].satellite);
    atomic_store(&tee->slots[slot].active, 1u);
}

OSStatus N60SatelliteMasterIOProc(
    AudioDeviceID inDevice, const AudioTimeStamp *inNow, const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime, AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime,
    void *inClientData
) {
    N60SatelliteTee *tee = (N60SatelliteTee *)inClientData;
    if (tee == NULL || outOutputData == NULL) return noErr;
    atomic_fetch_add_explicit(&tee->masterCallbacks, 1u, memory_order_relaxed);
    uint32_t frames = 0u;
    if (!N60ProgramTransportBufferFrameCount(outOutputData, tee->masterCount, &frames) || frames == 0u) {
        N60SatelliteZero(outOutputData);
        return noErr;
    }
    if (frames > tee->maxFrames) {
        atomic_fetch_add_explicit(&tee->oversizedBlocks, 1u, memory_order_relaxed);
        N60SatelliteZero(outOutputData);
        return noErr;
    }
    const uint32_t phys = tee->physicalChannelCount;
    memset(tee->scratch, 0, (size_t)phys * frames * sizeof(float));
    AudioBufferList block;
    block.mNumberBuffers = 1u;
    block.mBuffers[0].mNumberChannels = phys;
    block.mBuffers[0].mDataByteSize = (UInt32)((size_t)phys * frames * sizeof(float));
    block.mBuffers[0].mData = tee->scratch;
    (void)N60LiveNChannelOutputIOProc(inDevice, inNow, inInputData, inInputTime, &block, inOutputTime, tee->bridge);
    atomic_store(&tee->masterBusy, 1u);  // sequentially consistent, then read the probe and each slot's active flag
    // E37 S4a: the offset probe writes its two channels of the flattened block, before the split.
    n60_clock_probe *probe = atomic_load(&tee->probe);
    // E38 I6 fix: never while processing is off (the hold is callback-owned and latched by the IO proc above).
    if (probe != NULL && !tee->bridge->processingOffHoldApplied) n60_clock_probe_render(probe, tee->scratch, phys, frames);
    N60SatelliteScatter(outOutputData, tee->scratch, phys, tee->masterFirst, tee->masterCount, frames);

    const double host = N60HostSecondsFromStamps(inOutputTime, inNow);
    for (uint32_t i = 0; i < tee->slotCount; ++i) {
        N60SatelliteSlot *slot = &tee->slots[i];
        if (atomic_load(&slot->active) == 0u || slot->satellite == NULL) continue;
        const uint32_t n = slot->channelCount;
        float *dst = slot->pushScratch;
        for (uint32_t f = 0; f < frames; ++f) {
            const float *src = tee->scratch + (size_t)f * phys + slot->firstChannel;
            for (uint32_t c = 0; c < n; ++c) dst[(size_t)f * n + c] = src[c];
        }
        (void)n60_satellite_push(slot->satellite, dst, frames, host);
    }
    atomic_store(&tee->masterBusy, 0u);
    return noErr;
}

OSStatus N60SatelliteSlotIOProc(
    AudioDeviceID inDevice, const AudioTimeStamp *inNow, const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime, AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime,
    void *inClientData
) {
    (void)inDevice;
    (void)inInputData;
    (void)inInputTime;
    N60SatelliteSlot *slot = (N60SatelliteSlot *)inClientData;
    if (slot == NULL || outOutputData == NULL) return noErr;
    atomic_fetch_add_explicit(&slot->callbacks, 1u, memory_order_relaxed);
    uint32_t frames = 0u;
    if (atomic_load_explicit(&slot->active, memory_order_acquire) == 0u || slot->satellite == NULL
        || !N60ProgramTransportBufferFrameCount(outOutputData, slot->channelCount, &frames) || frames == 0u) {
        N60SatelliteZero(outOutputData);
        return noErr;
    }
    if (frames > slot->maxFrames) {
        atomic_fetch_add_explicit(&slot->oversizedBlocks, 1u, memory_order_relaxed);
        N60SatelliteZero(outOutputData);
        return noErr;
    }
    (void)n60_satellite_render(slot->satellite, slot->renderScratch, frames, N60HostSecondsFromStamps(inOutputTime, inNow));
    N60SatelliteScatter(outOutputData, slot->renderScratch, slot->channelCount, 0u, slot->channelCount, frames);
    return noErr;
}
