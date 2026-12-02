#ifndef N60FeedForwardPreviewFIR_h
#define N60FeedForwardPreviewFIR_h

#include "n60/nullability.h"
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_FEED_FORWARD_PREVIEW_MAX_TAPS 256u
#define N60_FEED_FORWARD_PREVIEW_MAX_OUTPUT_PEAK 0.06309573444801933f

typedef struct N60FeedForwardPreviewFIR N60FeedForwardPreviewFIR;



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

/// Fully deterministic, allocation-free dry-run processing; never mixed into
/// actual program audio. Null/invalid input produces zero anti-noise.
void N60FeedForwardPreviewFIRProcessFrame(
    N60FeedForwardPreviewFIR * N60_NONNULL processor,
    float reference,
    float * N60_NONNULL left,
    float * N60_NONNULL right
);

N60FeedForwardPreviewFIRSnapshot N60FeedForwardPreviewFIRGetSnapshot(
    const N60FeedForwardPreviewFIR * N60_NONNULL processor
);

#ifdef __cplusplus
}
#endif

#endif
