#include "n60/channel_router.h"

#include <math.h>
#include <string.h>

extern "C" {

bool N60ChannelRoutingMatrixCompile(
    uint32_t sourceChannelCount,
    uint32_t destinationChannelCount,
    const N60ChannelRoute * _Nullable routes,
    uint32_t routeCount,
    N60ChannelRoutingMatrix * _Nonnull matrixOut
) {
    if (matrixOut == NULL
        || routes == NULL
        || routeCount == 0u
        || routeCount > N60_CHANNEL_ROUTER_MAX_ROUTES) {
        return false;
    }

    N60ChannelRoutingMatrix result = N60ChannelRoutingMatrixMakeZero(
        sourceChannelCount,
        destinationChannelCount
    );
    if (result.sourceChannelCount == 0u || result.destinationChannelCount == 0u) {
        return false;
    }

    bool assigned[N60_CHANNEL_ROUTER_MAX_ROUTES] = {false};
    for (uint32_t routeIndex = 0; routeIndex < routeCount; ++routeIndex) {
        const N60ChannelRoute route = routes[routeIndex];
        if (route.sourceChannelIndex >= sourceChannelCount
            || route.destinationChannelIndex >= destinationChannelCount
            || !isfinite(route.gainLinear)) {
            return false;
        }
        const size_t offset = N60ChannelRoutingMatrixOffset(
            route.sourceChannelIndex,
            route.destinationChannelIndex
        );
        if (assigned[offset]) {
            return false;
        }
        assigned[offset] = true;
        result.matrix[offset] = route.gainLinear;
    }

    *matrixOut = result;
    return true;
}

bool N60ChannelRoutingMatrixCompileSemanticReorder(
    const N60ProgramChannelLayout * _Nonnull sourceLayout,
    const N60ProgramChannelLayout * _Nonnull destinationLayout,
    N60ChannelRoutingMatrix * _Nonnull matrixOut
) {
    if (sourceLayout == NULL
        || destinationLayout == NULL
        || matrixOut == NULL
        || !N60ProgramChannelLayoutIsValid(sourceLayout)
        || !N60ProgramChannelLayoutIsValid(destinationLayout)
        || sourceLayout->channelCount != destinationLayout->channelCount) {
        return false;
    }

    N60ChannelRoutingMatrix result = N60ChannelRoutingMatrixMakeZero(
        sourceLayout->channelCount,
        destinationLayout->channelCount
    );

    for (uint32_t destination = 0; destination < destinationLayout->channelCount; ++destination) {
        const N60ProgramChannelRole role = destinationLayout->channels[destination];
        const int32_t source = N60ProgramChannelLayoutIndexOfRole(sourceLayout, role);
        if (source < 0) {
            return false;
        }
        result.matrix[N60ChannelRoutingMatrixOffset((uint32_t)source, destination)] = 1.0f;
    }

    for (uint32_t source = 0; source < sourceLayout->channelCount; ++source) {
        if (N60ProgramChannelLayoutIndexOfRole(destinationLayout, sourceLayout->channels[source]) < 0) {
            return false;
        }
    }

    *matrixOut = result;
    return true;
}

bool N60ChannelRoutingMatrixIsIdentity(
    const N60ChannelRoutingMatrix * _Nullable matrix
) {
    if (!N60ChannelRoutingMatrixIsStructurallyValid(matrix)
        || matrix->sourceChannelCount != matrix->destinationChannelCount) {
        return false;
    }
    for (uint32_t destination = 0; destination < matrix->destinationChannelCount; ++destination) {
        for (uint32_t source = 0; source < matrix->sourceChannelCount; ++source) {
            const float expected = source == destination ? 1.0f : 0.0f;
            if (matrix->matrix[N60ChannelRoutingMatrixOffset(source, destination)] != expected) {
                return false;
            }
        }
    }
    return true;
}

}  // extern "C"
