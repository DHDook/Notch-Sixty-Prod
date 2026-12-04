#include "N60LoopbackRecorder.h"

#include <stdlib.h>

// E37 S4a. See N60LoopbackRecorder.h for the realtime notes. Create and Destroy allocate; the IOProc does not.

N60LoopbackRecorder *N60LoopbackRecorderCreate(uint32_t capacityFrames, uint32_t channelA, uint32_t channelB) {
    if (capacityFrames == 0u || channelA == channelB) return NULL;
    N60LoopbackRecorder *r = (N60LoopbackRecorder *)calloc(1, sizeof(N60LoopbackRecorder));
    if (r == NULL) return NULL;
    r->a = (float *)calloc(capacityFrames, sizeof(float));
    r->b = (float *)calloc(capacityFrames, sizeof(float));
    if (r->a == NULL || r->b == NULL) {
        N60LoopbackRecorderDestroy(r);
        return NULL;
    }
    r->channelA = channelA;
    r->channelB = channelB;
    r->capacityFrames = capacityFrames;
    return r;
}

void N60LoopbackRecorderDestroy(N60LoopbackRecorder *r) {
    if (r == NULL) return;
    free(r->a);
    free(r->b);
    free(r);
}

bool N60LoopbackRecorderArm(N60LoopbackRecorder *r) {
    if (atomic_load_explicit(&r->armed, memory_order_acquire) != 0u) return false;
    const uint64_t generation = (atomic_load_explicit(&r->window, memory_order_relaxed) >> 32) + 1u;
    atomic_store_explicit(&r->window, generation << 32, memory_order_release);
    atomic_store_explicit(&r->armed, 1u, memory_order_release);
    return true;
}

void N60LoopbackRecorderDisarm(N60LoopbackRecorder *r) { atomic_store_explicit(&r->armed, 0u, memory_order_release); }

uint32_t N60LoopbackRecorderWritten(const N60LoopbackRecorder *r) {
    return (uint32_t)(atomic_load_explicit(&r->window, memory_order_acquire) & 0xFFFFFFFFu);
}

uint64_t N60LoopbackRecorderMissingChannelBlocks(const N60LoopbackRecorder *r) {
    return atomic_load_explicit(&r->missingChannelBlocks, memory_order_relaxed);
}

uint32_t N60LoopbackRecorderArmed(const N60LoopbackRecorder *r) {
    return atomic_load_explicit(&r->armed, memory_order_acquire);
}

uint64_t N60LoopbackRecorderCallbacks(const N60LoopbackRecorder *r) {
    return atomic_load_explicit(&r->callbacks, memory_order_relaxed);
}

// Finds a flattened channel in the input buffers: its buffer, interleave stride and offset. Realtime.
static bool N60LoopbackFind(const AudioBufferList *in, uint32_t channel, const float **base, uint32_t *stride, uint32_t *frames) {
    uint32_t flat = 0u;
    for (UInt32 i = 0; i < in->mNumberBuffers; ++i) {
        const AudioBuffer *buf = &in->mBuffers[i];
        const uint32_t n = buf->mNumberChannels;
        if (channel < flat + n) {
            if (buf->mData == NULL || n == 0u) return false;
            *base = (const float *)buf->mData + (channel - flat);
            *stride = n;
            *frames = (uint32_t)(buf->mDataByteSize / (sizeof(float) * n));
            return true;
        }
        flat += n;
    }
    return false;
}

OSStatus N60LoopbackRecorderIOProc(
    AudioDeviceID inDevice, const AudioTimeStamp *inNow, const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime, AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime,
    void *inClientData
) {
    (void)inDevice;
    (void)inNow;
    (void)inInputTime;
    (void)outOutputData;
    (void)inOutputTime;
    N60LoopbackRecorder *r = (N60LoopbackRecorder *)inClientData;
    if (r == NULL || inInputData == NULL) return noErr;
    atomic_fetch_add_explicit(&r->callbacks, 1u, memory_order_relaxed);
    if (atomic_load_explicit(&r->armed, memory_order_acquire) == 0u) return noErr;
    uint64_t state = atomic_load_explicit(&r->window, memory_order_acquire);
    uint32_t written = (uint32_t)(state & 0xFFFFFFFFu);
    if (written >= r->capacityFrames) return noErr;
    const float *srcA = NULL, *srcB = NULL;
    uint32_t strideA = 0u, strideB = 0u, framesA = 0u, framesB = 0u;
    const bool haveA = N60LoopbackFind(inInputData, r->channelA, &srcA, &strideA, &framesA);
    const bool haveB = N60LoopbackFind(inInputData, r->channelB, &srcB, &strideB, &framesB);
    uint32_t frames = haveA ? framesA : framesB;
    if (haveA && haveB && framesB < frames) frames = framesB;
    if (!haveA || !haveB) atomic_fetch_add_explicit(&r->missingChannelBlocks, 1u, memory_order_relaxed);
    const uint32_t room = r->capacityFrames - written;
    const uint32_t n = frames < room ? frames : room;
    if (haveA && haveB) {
        for (uint32_t f = 0; f < n; ++f) {
            r->a[written + f] = srcA[(size_t)f * strideA];
            r->b[written + f] = srcB[(size_t)f * strideB];
        }
    } else {
        for (uint32_t f = 0; f < n; ++f) {
            r->a[written + f] = 0.0f;
            r->b[written + f] = 0.0f;
        }
    }
    written += n;
    // Publish only into the window this callback started in: a new Arm in between changed the generation, and this block
    // belongs to the old window (the next callback writes the new one from frame 0).
    const uint64_t next = (state & ~(uint64_t)0xFFFFFFFFu) | written;
    if (atomic_compare_exchange_strong_explicit(&r->window, &state, next, memory_order_release, memory_order_relaxed)
        && written >= r->capacityFrames) {
        atomic_store_explicit(&r->armed, 0u, memory_order_release);
    }
    return noErr;
}
