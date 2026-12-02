#include "n60/ff_preview_fir.h"

#include <math.h>
#include <new>
#include <stdlib.h>
#include <string.h>


N60FeedForwardPreviewFIR *N60FeedForwardPreviewFIRCreate(void) {
    return new (std::nothrow) N60FeedForwardPreviewFIR();
}

void N60FeedForwardPreviewFIRDestroy(N60FeedForwardPreviewFIR *processor) {
    delete processor;
}

void N60FeedForwardPreviewFIRReset(N60FeedForwardPreviewFIR *processor) {
    if (processor == NULL) return;
    memset(processor->history, 0, sizeof(processor->history));
    processor->writeIndex = 0;
    processor->renderedFrames = 0;
    processor->sanitizedInputs = 0;
    processor->limitedOutputFrames = 0;
}

/// On invalid input leave the previously configured taps intact; never partly
/// publish untrusted gains.
bool N60FeedForwardPreviewFIRConfigure(
    N60FeedForwardPreviewFIR *processor,
    const float *leftTaps,
    const float *rightTaps,
    uint32_t tapCount
) {
    if (processor == NULL || leftTaps == NULL || rightTaps == NULL
        || tapCount == 0 || tapCount > N60_FEED_FORWARD_PREVIEW_MAX_TAPS) {
        return false;
    }
    double leftSum = 0, rightSum = 0;
    for (uint32_t i = 0; i < tapCount; ++i) {
        if (!isfinite(leftTaps[i]) || !isfinite(rightTaps[i])) return false;
        leftSum += fabs((double)leftTaps[i]);
        rightSum += fabs((double)rightTaps[i]);
    }
    if (leftSum > N60_FEED_FORWARD_PREVIEW_MAX_OUTPUT_PEAK
        || rightSum > N60_FEED_FORWARD_PREVIEW_MAX_OUTPUT_PEAK) {
        return false;
    }
    memset(processor->left, 0, sizeof(processor->left));
    memset(processor->right, 0, sizeof(processor->right));
    memcpy(processor->left, leftTaps, tapCount * sizeof(float));
    memcpy(processor->right, rightTaps, tapCount * sizeof(float));
    processor->tapCount = tapCount;
    N60FeedForwardPreviewFIRReset(processor);
    return true;
}

N60FeedForwardPreviewFIRSnapshot N60FeedForwardPreviewFIRGetSnapshot(
    const N60FeedForwardPreviewFIR *processor
) {
    if (processor == NULL) return N60FeedForwardPreviewFIRSnapshot{};
    N60FeedForwardPreviewFIRSnapshot snapshot{};
    snapshot.renderedFrames = processor->renderedFrames;
    snapshot.sanitizedInputs = processor->sanitizedInputs;
    snapshot.limitedOutputFrames = processor->limitedOutputFrames;
    snapshot.configured = processor->tapCount > 0;
    return snapshot;
}
