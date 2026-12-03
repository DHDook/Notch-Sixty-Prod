#ifndef N60BinauralRenderer_h
#define N60BinauralRenderer_h

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/binaural_profile.h"

#include "n60/c_inline.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_BINAURAL_PARTITION_FRAMES 128u
#define N60_BINAURAL_FFT_SIZE (N60_BINAURAL_PARTITION_FRAMES * 2u)
#define N60_BINAURAL_MAX_TAPS 8192u
#define N60_BINAURAL_MAX_PARTITIONS (N60_BINAURAL_MAX_TAPS / N60_BINAURAL_PARTITION_FRAMES)
#define N60_BINAURAL_EAR_COUNT 2u

typedef struct {
    float real;
    float imag;
} N60BinauralComplex;

typedef struct N60BinauralRenderer {
    N60BinauralProfileDescriptor descriptor;
    bool prepared;
    uint32_t partitionCount;

    /// Channel-major, then ear, partition and FFT bin.
    N60BinauralComplex * _Nullable kernels;
    /// Channel-major input FFT history. The same input spectrum is shared by
    /// both ear filters, avoiding duplicated input transforms.
    N60BinauralComplex * _Nullable history;

    float inputBlock[N60_MAX_PROGRAM_CHANNELS][N60_BINAURAL_PARTITION_FRAMES];
    float outputBlock[N60_BINAURAL_EAR_COUNT][N60_BINAURAL_PARTITION_FRAMES];
    float overlap[N60_BINAURAL_EAR_COUNT][N60_BINAURAL_PARTITION_FRAMES];
    uint32_t fill;
    uint32_t historyWritePartition;

    N60BinauralComplex scratch[N60_BINAURAL_FFT_SIZE];
    N60BinauralComplex accumulatorLeft[N60_BINAURAL_FFT_SIZE];
    N60BinauralComplex accumulatorRight[N60_BINAURAL_FFT_SIZE];
    uint16_t bitReverse[N60_BINAURAL_FFT_SIZE];
    N60BinauralComplex twiddles[N60_BINAURAL_FFT_SIZE / 2u];
} N60BinauralRenderer;

size_t N60BinauralKernelComplexCount(void);

size_t N60BinauralHistoryComplexCount(void);

size_t N60BinauralKernelIndex(
    uint32_t channel,
    uint32_t ear,
    uint32_t partition,
    uint32_t bin
);

size_t N60BinauralHistoryIndex(
    uint32_t channel,
    uint32_t partition,
    uint32_t bin
);

N60BinauralComplex N60BinauralComplexMultiply(
    N60BinauralComplex lhs,
    N60BinauralComplex rhs
);

void N60BinauralTransform(
    N60BinauralRenderer * _Nonnull renderer,
    N60BinauralComplex * _Nonnull values,
    bool inverse
);

void N60BinauralInitializeFFT(N60BinauralRenderer * _Nonnull renderer);

N60BinauralRenderer * _Nullable N60BinauralRendererCreate(void);

void N60BinauralRendererDestroy(N60BinauralRenderer * _Nullable renderer);

void N60BinauralRendererResetRuntime(N60BinauralRenderer * _Nullable renderer);

bool N60BinauralRendererPrepareProfile(
    N60BinauralRenderer * _Nonnull renderer,
    N60BinauralProfileDescriptor descriptor,
    const float * _Nonnull leftIRs,
    const float * _Nonnull rightIRs
);

bool N60BinauralRendererPrepareFromSOFAView(
    N60BinauralRenderer * _Nonnull renderer,
    N60BinauralProfileDescriptor descriptor,
    const N60SOFAHRTFNormalizedView * _Nonnull view
);

uint64_t N60BinauralRendererLatencyFrames(
    const N60BinauralRenderer * _Nullable renderer
);

void N60BinauralRendererProcessBlock(N60BinauralRenderer * _Nonnull renderer);

/// Realtime-safe multichannel-to-binaural frame processor. IR preparation,
/// SOFA normalization, direction selection, allocation and FFT-kernel creation
/// are all control-plane responsibilities.
N60_INLINE bool N60BinauralRendererProcessFrame(
    N60BinauralRenderer * _Nonnull renderer,
    const float * _Nonnull programInput,
    uint32_t channelCount,
    float * _Nonnull outputLeft,
    float * _Nonnull outputRight
) {
    if (renderer == NULL
        || programInput == NULL
        || outputLeft == NULL
        || outputRight == NULL
        || !renderer->prepared
        || channelCount != renderer->descriptor.programLayout.channelCount) {
        return false;
    }

    const uint32_t index = renderer->fill;
    float left = renderer->outputBlock[0][index];
    float right = renderer->outputBlock[1][index];
    if (!isfinite(left)) left = 0.0f;
    if (!isfinite(right)) right = 0.0f;
    *outputLeft = left;
    *outputRight = right;

    for (uint32_t channel = 0; channel < channelCount; ++channel) {
        const float sample = isfinite(programInput[channel]) ? programInput[channel] : 0.0f;
        renderer->inputBlock[channel][index] = sample;
    }

    renderer->fill += 1u;
    if (renderer->fill == N60_BINAURAL_PARTITION_FRAMES) {
        N60BinauralRendererProcessBlock(renderer);
        renderer->fill = 0u;
    }
    return true;
}

#ifdef __cplusplus
}
#endif

#endif
