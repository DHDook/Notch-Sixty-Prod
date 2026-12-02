#ifndef N60FeedForwardPreviewFIR_h
#define N60FeedForwardPreviewFIR_h

#include "n60/nullability.h"
#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_FEED_FORWARD_PREVIEW_MAX_TAPS 256u
#define N60_FEED_FORWARD_PREVIEW_MAX_OUTPUT_PEAK 0.06309573444801933f

typedef struct N60FeedForwardPreviewFIR N60FeedForwardPreviewFIR;

/* Defined here so the per-sample ProcessFrame inlines into callers. */
struct N60FeedForwardPreviewFIR {
    float history[N60_FEED_FORWARD_PREVIEW_MAX_TAPS];
    float left[N60_FEED_FORWARD_PREVIEW_MAX_TAPS];
    float right[N60_FEED_FORWARD_PREVIEW_MAX_TAPS];
    uint32_t tapCount;
    uint32_t writeIndex;
    uint64_t renderedFrames;
    uint64_t sanitizedInputs;
    uint64_t limitedOutputFrames;
};


typedef struct {
    uint64_t renderedFrames;
    uint64_t sanitizedInputs;
    uint64_t limitedOutputFrames;
    bool configured;
} N60FeedForwardPreviewFIRSnapshot;

/// Control plane only. This pure preview processor is deliberately NOT wired
/// to a Core Audio output callback and has no feed-forward Arm control.
N60FeedForwardPreviewFIR * N60_NULLABLE N60FeedForwardPreviewFIRCreate(void);
void N60FeedForwardPreviewFIRDestroy(
    N60FeedForwardPreviewFIR * N60_NULLABLE processor
);
void N60FeedForwardPreviewFIRReset(
    N60FeedForwardPreviewFIR * N60_NONNULL processor
);

/// Control-plane configuration only while rendering is stopped.
/// Coefficients must be finite and each output's L1 gain <= -24 dBFS.
bool N60FeedForwardPreviewFIRConfigure(
    N60FeedForwardPreviewFIR * N60_NONNULL processor,
    const float * N60_NONNULL leftTaps,
    const float * N60_NONNULL rightTaps,
    uint32_t tapCount
);

N60_HEADER_INLINE void N60FeedForwardPreviewFIRProcessFrame(
    N60FeedForwardPreviewFIR * N60_NONNULL processor,
    float reference,
    float * N60_NONNULL left,
    float * N60_NONNULL right
) {
    if (left != NULL) *left = 0;
    if (right != NULL) *right = 0;
    if (processor == NULL || left == NULL || right == NULL) return;
    if (processor->tapCount == 0) return;
    if (!isfinite(reference)) {
        // A non-finite microphone input is a fault: erase the history rather
        // than allowing NaN to pollute later anti-noise samples.
        memset(processor->history, 0, sizeof(processor->history));
        processor->sanitizedInputs += 1;
        return;
    }
    if (reference > 1) reference = 1;
    if (reference < -1) reference = -1;

    const uint32_t cursor = processor->writeIndex;
    processor->history[cursor] = reference;
    float l = 0, r = 0;
    for (uint32_t tap = 0; tap < processor->tapCount; ++tap) {
        const uint32_t location =
            (cursor - tap) & (N60_FEED_FORWARD_PREVIEW_MAX_TAPS - 1u);
        const float x = processor->history[location];
        l += processor->left[tap] * x;
        r += processor->right[tap] * x;
    }
    processor->writeIndex =
        (cursor + 1u) & (N60_FEED_FORWARD_PREVIEW_MAX_TAPS - 1u);
    const float maxOutput = N60_FEED_FORWARD_PREVIEW_MAX_OUTPUT_PEAK;
    if (!isfinite(l) || !isfinite(r)) {
        l = 0;
        r = 0;
        processor->sanitizedInputs += 1;
    } else {
        if (fabsf(l) > maxOutput || fabsf(r) > maxOutput) {
            processor->limitedOutputFrames += 1;
        }
        if (l > maxOutput) l = maxOutput;
        if (l < -maxOutput) l = -maxOutput;
        if (r > maxOutput) r = maxOutput;
        if (r < -maxOutput) r = -maxOutput;
    }
    processor->renderedFrames += 1;
    *left = l;
    *right = r;
}

N60FeedForwardPreviewFIRSnapshot N60FeedForwardPreviewFIRGetSnapshot(
    const N60FeedForwardPreviewFIR * N60_NONNULL processor
);

#ifdef __cplusplus
}
#endif

#endif
