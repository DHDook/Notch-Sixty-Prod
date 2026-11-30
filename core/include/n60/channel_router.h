#ifndef N60_CHANNEL_ROUTER_H
#define N60_CHANNEL_ROUTER_H
/* E21 S12 part 6: ported to core C++ from the C original, behaviour unchanged. No allocation, no locks,
 * no exceptions. Latency: none. Rates: not applicable. Channels: up to N60_MAX_PROGRAM_CHANNELS. Reset: plain values. */

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include "n60/program_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_CHANNEL_ROUTER_MAX_ROUTES (N60_MAX_PROGRAM_CHANNELS * N60_MAX_PROGRAM_CHANNELS)

typedef struct {
    uint32_t sourceChannelIndex;
    uint32_t destinationChannelIndex;
    float gainLinear;
} N60ChannelRoute;

/// Fixed-size N×M matrix. Matrix storage is destination-major:
/// matrix[destination * N60_MAX_PROGRAM_CHANNELS + source].
typedef struct {
    uint32_t sourceChannelCount;
    uint32_t destinationChannelCount;
    float matrix[N60_CHANNEL_ROUTER_MAX_ROUTES];
} N60ChannelRoutingMatrix;


static inline size_t N60ChannelRoutingMatrixOffset(uint32_t source, uint32_t destination) {
    return ((size_t)destination * (size_t)N60_MAX_PROGRAM_CHANNELS) + (size_t)source;
}



static inline N60ChannelRoutingMatrix N60ChannelRoutingMatrixMakeZero(
    uint32_t sourceChannelCount,
    uint32_t destinationChannelCount
) {
#ifdef __cplusplus
    N60ChannelRoutingMatrix result = {};
#else
    N60ChannelRoutingMatrix result = {0};
#endif
    if (sourceChannelCount == 0u
        || sourceChannelCount > N60_MAX_PROGRAM_CHANNELS
        || destinationChannelCount == 0u
        || destinationChannelCount > N60_MAX_PROGRAM_CHANNELS) {
        return result;
    }
    result.sourceChannelCount = sourceChannelCount;
    result.destinationChannelCount = destinationChannelCount;
    return result;
}



static inline bool N60ChannelRoutingMatrixIsStructurallyValid(
    const N60ChannelRoutingMatrix * _Nullable matrix
) {
    if (matrix == NULL
        || matrix->sourceChannelCount == 0u
        || matrix->sourceChannelCount > N60_MAX_PROGRAM_CHANNELS
        || matrix->destinationChannelCount == 0u
        || matrix->destinationChannelCount > N60_MAX_PROGRAM_CHANNELS) {
        return false;
    }

    for (uint32_t destination = 0; destination < matrix->destinationChannelCount; ++destination) {
        for (uint32_t source = 0; source < matrix->sourceChannelCount; ++source) {
            if (!isfinite(matrix->matrix[N60ChannelRoutingMatrixOffset(source, destination)])) {
                return false;
            }
        }
    }
    return true;
}


/// Compile an explicit matrix from control-plane routes. Duplicate source→
/// destination edges are rejected rather than silently summed. Multiple sources
/// may feed one destination and one source may feed multiple destinations.

bool N60ChannelRoutingMatrixCompile(
    uint32_t sourceChannelCount,
    uint32_t destinationChannelCount,
    const N60ChannelRoute * _Nullable routes,
    uint32_t routeCount,
    N60ChannelRoutingMatrix * _Nonnull matrixOut
);


/// Compile a lossless semantic reorder. This helper intentionally refuses to
/// drop, duplicate, invent, or mix channels: source and destination must contain
/// exactly the same unique semantic roles. Downmix/upmix policies are separate
/// product decisions and must use an explicit matrix.

bool N60ChannelRoutingMatrixCompileSemanticReorder(
    const N60ProgramChannelLayout * _Nonnull sourceLayout,
    const N60ProgramChannelLayout * _Nonnull destinationLayout,
    N60ChannelRoutingMatrix * _Nonnull matrixOut
);



bool N60ChannelRoutingMatrixIsIdentity(
    const N60ChannelRoutingMatrix * _Nullable matrix
);


/// Allocation-free, stateless single-frame application primitive. The caller
/// owns fixed input/output storage. It is suitable for a future realtime path,
/// but PR53 does not wire it into the shipping stereo callback.

static inline bool N60ChannelRoutingMatrixProcessFrame(
    const N60ChannelRoutingMatrix * _Nonnull matrix,
    const float * _Nonnull input,
    float * _Nonnull output
) {
    if (!N60ChannelRoutingMatrixIsStructurallyValid(matrix)
        || input == NULL
        || output == NULL) {
        return false;
    }

    for (uint32_t destination = 0; destination < matrix->destinationChannelCount; ++destination) {
        float sum = 0.0f;
        for (uint32_t source = 0; source < matrix->sourceChannelCount; ++source) {
            const float gain = matrix->matrix[N60ChannelRoutingMatrixOffset(source, destination)];
            sum += input[source] * gain;
        }
        output[destination] = sum;
    }
    return true;
}



#ifdef __cplusplus
}
#endif

#endif
