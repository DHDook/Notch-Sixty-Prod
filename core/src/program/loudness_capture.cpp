// E21 S12 part 8: ported from NotchSixty/Audio/Realtime/N60LoudnessCapture.h (header-only C) to core C++; same C types and function names.
#include "n60/loudness_capture.h"

#include "c_atomic_shim.hpp"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern "C" {

uint32_t N60LoudnessCaptureCapacityForRate(double sampleRate) {
    double wanted = sampleRate > 0.0 ? sampleRate * 0.25 : 0.0;
    uint32_t capacity = N60_LOUDNESS_CAPTURE_MIN_CAPACITY_FRAMES;
    while ((double)capacity < wanted && capacity < N60_LOUDNESS_CAPTURE_MAX_CAPACITY_FRAMES) capacity <<= 1;
    return capacity;
}

N60LoudnessCapture * _Nullable N60LoudnessCaptureCreate(
    uint32_t inputChannels, uint32_t outputChannels, double sampleRate
) {
    if (inputChannels == 0u || inputChannels > N60_MAX_PROGRAM_CHANNELS
        || outputChannels > N60_LOUDNESS_CAPTURE_MAX_OUTPUT_CHANNELS) {
        return NULL;
    }
    N60LoudnessCapture *capture = (N60LoudnessCapture *)calloc(1u, sizeof(N60LoudnessCapture));
    if (capture == NULL) return NULL;
    capture->inputChannels = inputChannels;
    capture->outputChannels = outputChannels;
    capture->capacityFrames = N60LoudnessCaptureCapacityForRate(sampleRate);
    capture->mask = capture->capacityFrames - 1u;
    // E21 S14 part 3 (E28 G32): the planes are allocated by the first N60LoudnessCaptureSetDemand(true), not here, so a
    // session that never shows loudness or analysis holds no ring (about 36 MB at 384 kHz with 32 roles and 8 sub feeds).
    n60a_init(&capture->demand, 0u);
    n60a_init(&capture->writeIndex, 0u);
    n60a_init(&capture->readIndex, 0u);
    n60a_init(&capture->capturedFrames, 0u);
    n60a_init(&capture->droppedFrames, 0u);
    return capture;
}

void N60LoudnessCaptureDestroy(N60LoudnessCapture * _Nullable capture) {
    if (capture == NULL) return;
    free(capture->input);
    free(capture->output);
    free(capture);
}

static bool reservePlanes(N60LoudnessCapture *capture) {
    if (capture->input != NULL) return true;
    float *input = (float *)calloc((size_t)capture->capacityFrames * capture->inputChannels, sizeof(float));
    float *output = NULL;
    if (capture->outputChannels > 0u) {
        output = (float *)calloc((size_t)capture->capacityFrames * capture->outputChannels, sizeof(float));
    }
    if (input == NULL || (capture->outputChannels > 0u && output == NULL)) {
        free(input);
        free(output);
        return false;
    }
    // Plain stores: the release store of `demand` in SetDemand publishes them to the producer, which reads the planes
    // only after an acquire load of `demand` sees 1 (BeginBlock).
    capture->output = output;
    capture->input = input;
    return true;
}

void N60LoudnessCaptureSetDemand(N60LoudnessCapture * _Nullable capture, bool enabled) {
    if (capture == NULL) return;
    if (enabled && !reservePlanes(capture)) {
        n60a_store_explicit(&capture->demand, 0u, n60a::memory_order_release);
        return;
    }
    n60a_store_explicit(&capture->demand, enabled ? 1u : 0u, n60a::memory_order_release);
}

uint64_t N60LoudnessCaptureReservedBytes(const N60LoudnessCapture * _Nullable capture) {
    if (capture == NULL || capture->input == NULL) return 0u;
    return (uint64_t)capture->capacityFrames * (capture->inputChannels + capture->outputChannels) * sizeof(float);
}

bool N60LoudnessCaptureDemand(const N60LoudnessCapture * _Nullable capture) {
    return capture != NULL && n60a_load_explicit(&capture->demand, n60a::memory_order_acquire) != 0u;
}

void N60LoudnessCaptureDiscard(N60LoudnessCapture * _Nullable capture) {
    if (capture == NULL) return;
    const uint64_t write = n60a_load_explicit(&capture->writeIndex, n60a::memory_order_acquire);
    n60a_store_explicit(&capture->readIndex, write, n60a::memory_order_release);
}

N60LoudnessCaptureSnapshot N60LoudnessCaptureGetSnapshot(const N60LoudnessCapture * _Nullable capture) {
    N60LoudnessCaptureSnapshot snapshot = {};
    if (capture == NULL) return snapshot;
    snapshot.demand = n60a_load_explicit(&capture->demand, n60a::memory_order_acquire);
    const uint64_t read = n60a_load_explicit(&capture->readIndex, n60a::memory_order_acquire);
    const uint64_t write = n60a_load_explicit(&capture->writeIndex, n60a::memory_order_acquire);
    const uint64_t used = write >= read ? write - read : 0u;
    snapshot.availableFrames = used > capture->capacityFrames ? capture->capacityFrames : (uint32_t)used;
    snapshot.capturedFrames = n60a_load_explicit(&capture->capturedFrames, n60a::memory_order_relaxed);
    snapshot.droppedFrames = n60a_load_explicit(&capture->droppedFrames, n60a::memory_order_relaxed);
    return snapshot;
}

N60LoudnessCaptureBlock N60LoudnessCaptureBeginBlock(
    N60LoudnessCapture * _Nullable capture, uint32_t frameCount
) {
    N60LoudnessCaptureBlock block = {};
    if (capture == NULL || frameCount == 0u
        || n60a_load_explicit(&capture->demand, n60a::memory_order_acquire) == 0u) {
        return block;
    }
    const uint64_t write = n60a_load_explicit(&capture->writeIndex, n60a::memory_order_relaxed);
    const uint64_t read = n60a_load_explicit(&capture->readIndex, n60a::memory_order_acquire);
    const uint64_t used = write >= read ? write - read : 0u;
    const uint64_t room = used >= capture->capacityFrames ? 0u : capture->capacityFrames - used;
    block.base = write;
    block.frames = frameCount < room ? frameCount : (uint32_t)room;
    if (block.frames < frameCount) {
        n60a_fetch_add_explicit(&capture->droppedFrames, frameCount - block.frames, n60a::memory_order_relaxed);
    }
    return block;
}

void N60LoudnessCaptureCommit(N60LoudnessCapture * _Nonnull capture, N60LoudnessCaptureBlock block) {
    if (block.frames == 0u) return;
    n60a_store_explicit(&capture->writeIndex, block.base + block.frames, n60a::memory_order_release);
    n60a_fetch_add_explicit(&capture->capturedFrames, block.frames, n60a::memory_order_relaxed);
}

uint32_t N60LoudnessCaptureRead(
    N60LoudnessCapture * _Nonnull capture, float * _Nonnull input, float * _Nullable output, uint32_t capacityFrames
) {
    if (capture->input == NULL) return 0u;  // never demanded: nothing was ever written
    const uint64_t read = n60a_load_explicit(&capture->readIndex, n60a::memory_order_relaxed);
    const uint64_t write = n60a_load_explicit(&capture->writeIndex, n60a::memory_order_acquire);
    uint64_t available = write >= read ? write - read : 0u;
    if (available > capacityFrames) available = capacityFrames;
    for (uint64_t i = 0; i < available; ++i) {
        const size_t slot = (size_t)((read + i) & capture->mask);
        memcpy(input + (size_t)i * capture->inputChannels, capture->input + slot * capture->inputChannels,
               (size_t)capture->inputChannels * sizeof(float));
        if (output != NULL && capture->output != NULL) {
            memcpy(output + (size_t)i * capture->outputChannels, capture->output + slot * capture->outputChannels,
                   (size_t)capture->outputChannels * sizeof(float));
        }
    }
    n60a_store_explicit(&capture->readIndex, read + available, n60a::memory_order_release);
    return (uint32_t)available;
}

}  // extern "C"
