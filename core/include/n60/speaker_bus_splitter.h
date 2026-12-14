#ifndef N60SpeakerBusSplitter_h
#define N60SpeakerBusSplitter_h

/*
 * E26 S7b: the speaker bus splitter (mains / sub / tri-amp tree), shared by the Core Audio bridge and the
 * Quiet Zone lane feed so that the path the sweeps measure (N60SpeakerBusRenderFeed) is the path the live
 * anti-noise plays. No Apple framework. Moved from N60RealtimeAudioBridge.c unchanged.
 *
 * Realtime contract: Process never allocates, locks or logs. The runtime is plain state the owner zeroes to
 * reset. Frames are one stereo pair in, N60_SPLITTER_BUS_COUNT values out (indexes below equal
 * N60SpeakerOutputBus). Latency 0. Any sample rate the snapshot was designed for.
 */

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

#include "n60/crossover.h"

#ifdef __cplusplus
extern "C" {
#endif

enum {
    N60_SPLITTER_BUS_LEFT_FULL = 0,
    N60_SPLITTER_BUS_RIGHT_FULL = 1,
    N60_SPLITTER_BUS_LEFT_LOW = 2,
    N60_SPLITTER_BUS_RIGHT_LOW = 3,
    N60_SPLITTER_BUS_LEFT_MID = 4,
    N60_SPLITTER_BUS_RIGHT_MID = 5,
    N60_SPLITTER_BUS_LEFT_HIGH = 6,
    N60_SPLITTER_BUS_RIGHT_HIGH = 7,
    N60_SPLITTER_BUS_SUB_MONO = 8,
    N60_SPLITTER_BUS_COUNT = 9
};

typedef struct {
    N60SpeakerBusSplitterSnapshot snapshot;
    N60CrossoverPreciseState lowerLowLeft[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowerLowRight[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowerLowMono[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowerHighLeft[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowerHighRight[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState upperLowLeft[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState upperLowRight[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState upperHighLeft[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState upperHighRight[N60_MAX_CROSSOVER_SECTIONS];
    // Tri-amp phase compensation: the low band passes through the upper
    // crossover's all-pass (LP2 + HP2) so the three bands sum flat.
    N60CrossoverPreciseState lowAllPassLowLeft[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowAllPassLowRight[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowAllPassHighLeft[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowAllPassHighRight[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState subPhaseAlignment;
} N60SpeakerBusSplitterRuntime;

/* A non-finite value leaves the bus at 0, as N60SpeakerBusFrameSet always did. */
static inline void N60SplitterSet(float *values, uint32_t bus, float value) {
    if (isfinite(value)) values[bus] = value;
}

static inline float N60SplitterProcessSections(
    const N60CrossoverPreciseCoefficients *coefficients,
    N60CrossoverPreciseState *states,
    uint32_t count,
    float input
) {
    float output = input;
    for (uint32_t index = 0; index < count; ++index) {
        output = N60CrossoverPreciseProcessSample(coefficients[index], &states[index], output);
    }
    return output;
}

static inline void N60SpeakerBusSplitterProcess(
    N60SpeakerBusSplitterRuntime *runtime,
    float left,
    float right,
    float *values
) {
    for (uint32_t bus = 0; bus < N60_SPLITTER_BUS_COUNT; ++bus) values[bus] = 0.0f;
    N60SplitterSet(values, N60_SPLITTER_BUS_LEFT_FULL, left);
    N60SplitterSet(values, N60_SPLITTER_BUS_RIGHT_FULL, right);
    if (!runtime->snapshot.enabled) return;

    const N60SpeakerBusSplitterSnapshot *snapshot = &runtime->snapshot;
    if (snapshot->mode == N60SpeakerCrossoverModeMainsSub) {
        float mainsLeft = N60SplitterProcessSections(
            snapshot->lowerHighPass, runtime->lowerHighLeft,
            snapshot->lowerSectionCount, left
        );
        float mainsRight = N60SplitterProcessSections(
            snapshot->lowerHighPass, runtime->lowerHighRight,
            snapshot->lowerSectionCount, right
        );
        float subMono = 0.5f * (left + right);
        subMono = N60SplitterProcessSections(
            snapshot->lowerLowPass, runtime->lowerLowMono,
            snapshot->lowerSectionCount, subMono
        );
        if (snapshot->subPhaseAlignmentEnabled) {
            subMono = N60CrossoverPreciseProcessSample(
                snapshot->subPhaseAlignmentAllPass,
                &runtime->subPhaseAlignment,
                subMono
            );
        }
        subMono *= snapshot->subGainLinear;
        if (snapshot->subPolarityInverted) subMono = -subMono;
        N60SplitterSet(values, N60_SPLITTER_BUS_LEFT_HIGH, mainsLeft);
        N60SplitterSet(values, N60_SPLITTER_BUS_RIGHT_HIGH, mainsRight);
        N60SplitterSet(values, N60_SPLITTER_BUS_SUB_MONO, subMono);
        return;
    }

    float lowLeft = N60SplitterProcessSections(
        snapshot->lowerLowPass, runtime->lowerLowLeft,
        snapshot->lowerSectionCount, left
    );
    float lowRight = N60SplitterProcessSections(
        snapshot->lowerLowPass, runtime->lowerLowRight,
        snapshot->lowerSectionCount, right
    );

    if (snapshot->mode == N60SpeakerCrossoverModeBiAmp) {
        N60SplitterSet(values, N60_SPLITTER_BUS_LEFT_LOW, lowLeft);
        N60SplitterSet(values, N60_SPLITTER_BUS_RIGHT_LOW, lowRight);
        float highLeft = N60SplitterProcessSections(
            snapshot->lowerHighPass, runtime->lowerHighLeft,
            snapshot->lowerSectionCount, left
        );
        float highRight = N60SplitterProcessSections(
            snapshot->lowerHighPass, runtime->lowerHighRight,
            snapshot->lowerSectionCount, right
        );
        N60SplitterSet(values, N60_SPLITTER_BUS_LEFT_HIGH, highLeft);
        N60SplitterSet(values, N60_SPLITTER_BUS_RIGHT_HIGH, highRight);
        return;
    }

    // Tri-amp Linkwitz-Riley tree:
    //   low  = LP1 · (LP2 + HP2)   (upper all-pass compensation)
    //   mid  = HP1 · LP2
    //   high = HP1 · HP2
    // so low + mid + high = AP1 · AP2, an all-pass with flat magnitude.
    lowLeft = N60SplitterProcessSections(
            snapshot->upperLowPass, runtime->lowAllPassLowLeft,
            snapshot->upperSectionCount, lowLeft
        )
        + N60SplitterProcessSections(
            snapshot->upperHighPass, runtime->lowAllPassHighLeft,
            snapshot->upperSectionCount, lowLeft
        );
    lowRight = N60SplitterProcessSections(
            snapshot->upperLowPass, runtime->lowAllPassLowRight,
            snapshot->upperSectionCount, lowRight
        )
        + N60SplitterProcessSections(
            snapshot->upperHighPass, runtime->lowAllPassHighRight,
            snapshot->upperSectionCount, lowRight
        );
    N60SplitterSet(values, N60_SPLITTER_BUS_LEFT_LOW, lowLeft);
    N60SplitterSet(values, N60_SPLITTER_BUS_RIGHT_LOW, lowRight);

    const float upperLeft = N60SplitterProcessSections(
        snapshot->lowerHighPass, runtime->lowerHighLeft,
        snapshot->lowerSectionCount, left
    );
    const float upperRight = N60SplitterProcessSections(
        snapshot->lowerHighPass, runtime->lowerHighRight,
        snapshot->lowerSectionCount, right
    );
    const float midLeft = N60SplitterProcessSections(
        snapshot->upperLowPass, runtime->upperLowLeft,
        snapshot->upperSectionCount, upperLeft
    );
    const float midRight = N60SplitterProcessSections(
        snapshot->upperLowPass, runtime->upperLowRight,
        snapshot->upperSectionCount, upperRight
    );
    const float highLeft = N60SplitterProcessSections(
        snapshot->upperHighPass, runtime->upperHighLeft,
        snapshot->upperSectionCount, upperLeft
    );
    const float highRight = N60SplitterProcessSections(
        snapshot->upperHighPass, runtime->upperHighRight,
        snapshot->upperSectionCount, upperRight
    );
    N60SplitterSet(values, N60_SPLITTER_BUS_LEFT_MID, midLeft);
    N60SplitterSet(values, N60_SPLITTER_BUS_RIGHT_MID, midRight);
    N60SplitterSet(values, N60_SPLITTER_BUS_LEFT_HIGH, highLeft);
    N60SplitterSet(values, N60_SPLITTER_BUS_RIGHT_HIGH, highRight);
}

/* E20 S11: block form of N60SpeakerBusSplitterProcess. `values` is N60_SPLITTER_BUS_COUNT arrays of `n` samples each
 * (structure of arrays). Every filter section runs over the whole block before the next one starts, so the coefficients
 * and states stay in registers across the block; each state sees the same samples in the same order as in the per-frame
 * form, so the output is bit-identical to `n` Process calls (block-size invariant, tested at the eight rates). n may be
 * any size; it is worked in pieces of N60_SPLITTER_BLOCK_MAX. Stack use about 2.5 KB. Realtime: no allocation or locks. */
#define N60_SPLITTER_BLOCK_MAX 128u

static inline void N60SplitterProcessSectionsBlock(
    const N60CrossoverPreciseCoefficients *coefficients,
    N60CrossoverPreciseState *states,
    uint32_t count,
    const float *in,
    float *out,
    uint32_t n
) {
    if (count == 0) {
        if (out != in) for (uint32_t i = 0; i < n; ++i) out[i] = in[i];
        return;
    }
    for (uint32_t index = 0; index < count; ++index) {
        const float *src = index == 0 ? in : out;
        const N60CrossoverPreciseCoefficients c = coefficients[index];
        N60CrossoverPreciseState *state = &states[index];
        for (uint32_t i = 0; i < n; ++i) out[i] = N60CrossoverPreciseProcessSample(c, state, src[i]);
    }
}

/* dst[i] = src[i] when finite, else 0 (the block form of N60SplitterSet on a zeroed bus). */
static inline void N60SplitterSetBlock(float *dst, const float *src, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) dst[i] = isfinite(src[i]) ? src[i] : 0.0f;
}

static inline void N60SpeakerBusSplitterProcessPiece(
    N60SpeakerBusSplitterRuntime *runtime,
    const float *left,
    const float *right,
    uint32_t n,
    float *const values[N60_SPLITTER_BUS_COUNT]
) {
    for (uint32_t bus = 0; bus < N60_SPLITTER_BUS_COUNT; ++bus)
        for (uint32_t i = 0; i < n; ++i) values[bus][i] = 0.0f;
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_LEFT_FULL], left, n);
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_RIGHT_FULL], right, n);
    if (!runtime->snapshot.enabled) return;

    const N60SpeakerBusSplitterSnapshot *snapshot = &runtime->snapshot;
    float a[N60_SPLITTER_BLOCK_MAX], b[N60_SPLITTER_BLOCK_MAX], c[N60_SPLITTER_BLOCK_MAX];
    if (snapshot->mode == N60SpeakerCrossoverModeMainsSub) {
        N60SplitterProcessSectionsBlock(snapshot->lowerHighPass, runtime->lowerHighLeft, snapshot->lowerSectionCount, left, a, n);
        N60SplitterSetBlock(values[N60_SPLITTER_BUS_LEFT_HIGH], a, n);
        N60SplitterProcessSectionsBlock(snapshot->lowerHighPass, runtime->lowerHighRight, snapshot->lowerSectionCount, right, a, n);
        N60SplitterSetBlock(values[N60_SPLITTER_BUS_RIGHT_HIGH], a, n);
        for (uint32_t i = 0; i < n; ++i) b[i] = 0.5f * (left[i] + right[i]);
        N60SplitterProcessSectionsBlock(snapshot->lowerLowPass, runtime->lowerLowMono, snapshot->lowerSectionCount, b, b, n);
        if (snapshot->subPhaseAlignmentEnabled) {
            for (uint32_t i = 0; i < n; ++i)
                b[i] = N60CrossoverPreciseProcessSample(snapshot->subPhaseAlignmentAllPass, &runtime->subPhaseAlignment, b[i]);
        }
        for (uint32_t i = 0; i < n; ++i) b[i] *= snapshot->subGainLinear;
        if (snapshot->subPolarityInverted) for (uint32_t i = 0; i < n; ++i) b[i] = -b[i];
        N60SplitterSetBlock(values[N60_SPLITTER_BUS_SUB_MONO], b, n);
        return;
    }

    float lowL[N60_SPLITTER_BLOCK_MAX], lowR[N60_SPLITTER_BLOCK_MAX];
    N60SplitterProcessSectionsBlock(snapshot->lowerLowPass, runtime->lowerLowLeft, snapshot->lowerSectionCount, left, lowL, n);
    N60SplitterProcessSectionsBlock(snapshot->lowerLowPass, runtime->lowerLowRight, snapshot->lowerSectionCount, right, lowR, n);

    if (snapshot->mode == N60SpeakerCrossoverModeBiAmp) {
        N60SplitterSetBlock(values[N60_SPLITTER_BUS_LEFT_LOW], lowL, n);
        N60SplitterSetBlock(values[N60_SPLITTER_BUS_RIGHT_LOW], lowR, n);
        N60SplitterProcessSectionsBlock(snapshot->lowerHighPass, runtime->lowerHighLeft, snapshot->lowerSectionCount, left, a, n);
        N60SplitterSetBlock(values[N60_SPLITTER_BUS_LEFT_HIGH], a, n);
        N60SplitterProcessSectionsBlock(snapshot->lowerHighPass, runtime->lowerHighRight, snapshot->lowerSectionCount, right, a, n);
        N60SplitterSetBlock(values[N60_SPLITTER_BUS_RIGHT_HIGH], a, n);
        return;
    }

    /* Tri-amp: the low band passes through the upper crossover's all-pass (LP2 + HP2), as the per-frame form. */
    N60SplitterProcessSectionsBlock(snapshot->upperLowPass, runtime->lowAllPassLowLeft, snapshot->upperSectionCount, lowL, a, n);
    N60SplitterProcessSectionsBlock(snapshot->upperHighPass, runtime->lowAllPassHighLeft, snapshot->upperSectionCount, lowL, b, n);
    for (uint32_t i = 0; i < n; ++i) lowL[i] = a[i] + b[i];
    N60SplitterProcessSectionsBlock(snapshot->upperLowPass, runtime->lowAllPassLowRight, snapshot->upperSectionCount, lowR, a, n);
    N60SplitterProcessSectionsBlock(snapshot->upperHighPass, runtime->lowAllPassHighRight, snapshot->upperSectionCount, lowR, b, n);
    for (uint32_t i = 0; i < n; ++i) lowR[i] = a[i] + b[i];
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_LEFT_LOW], lowL, n);
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_RIGHT_LOW], lowR, n);

    N60SplitterProcessSectionsBlock(snapshot->lowerHighPass, runtime->lowerHighLeft, snapshot->lowerSectionCount, left, c, n);
    N60SplitterProcessSectionsBlock(snapshot->upperLowPass, runtime->upperLowLeft, snapshot->upperSectionCount, c, a, n);
    N60SplitterProcessSectionsBlock(snapshot->upperHighPass, runtime->upperHighLeft, snapshot->upperSectionCount, c, b, n);
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_LEFT_MID], a, n);
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_LEFT_HIGH], b, n);
    N60SplitterProcessSectionsBlock(snapshot->lowerHighPass, runtime->lowerHighRight, snapshot->lowerSectionCount, right, c, n);
    N60SplitterProcessSectionsBlock(snapshot->upperLowPass, runtime->upperLowRight, snapshot->upperSectionCount, c, a, n);
    N60SplitterProcessSectionsBlock(snapshot->upperHighPass, runtime->upperHighRight, snapshot->upperSectionCount, c, b, n);
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_RIGHT_MID], a, n);
    N60SplitterSetBlock(values[N60_SPLITTER_BUS_RIGHT_HIGH], b, n);
}

static inline void N60SpeakerBusSplitterProcessBlock(
    N60SpeakerBusSplitterRuntime *runtime,
    const float *left,
    const float *right,
    uint32_t n,
    float *const values[N60_SPLITTER_BUS_COUNT]
) {
    for (uint32_t at = 0; at < n; at += N60_SPLITTER_BLOCK_MAX) {
        const uint32_t piece = n - at < N60_SPLITTER_BLOCK_MAX ? n - at : N60_SPLITTER_BLOCK_MAX;
        float *v[N60_SPLITTER_BUS_COUNT];
        for (uint32_t bus = 0; bus < N60_SPLITTER_BUS_COUNT; ++bus) v[bus] = values[bus] + at;
        N60SpeakerBusSplitterProcessPiece(runtime, left + at, right + at, piece, v);
    }
}


#ifdef __cplusplus
}
#endif

#endif
