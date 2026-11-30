#ifndef N60_DOWNMIX_H
#define N60_DOWNMIX_H
/* E21 S12 part 6: ported to core C++ from the C original, behaviour unchanged. No allocation, no locks,
 * no exceptions. Latency: none. Rates: not applicable. Channels: up to N60_MAX_PROGRAM_CHANNELS. Reset: plain values. */

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include "n60/channel_router.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    N60DownmixLFEDrop = 0,
    N60DownmixLFEFoldToFronts = 1,
} N60DownmixLFEPolicy;

typedef struct {
    N60ProgramChannelLayout sourceLayout;
    N60ProgramChannelLayout destinationLayout;
    N60DownmixLFEPolicy lfePolicy;
    N60ChannelRoutingMatrix matrix;
    float recommendedPreampDB;
    bool lfeFolded;
} N60DownmixPlan;


bool N60DownmixAddGain(
    N60ChannelRoutingMatrix * _Nonnull matrix,
    uint32_t source,
    int32_t destination,
    float gain
);



int32_t N60DownmixDestinationIndex(
    const N60ProgramChannelLayout * _Nonnull layout,
    N60ProgramChannelRole role
);



bool N60DownmixMapToSide(
    N60ChannelRoutingMatrix * _Nonnull matrix,
    const N60ProgramChannelLayout * _Nonnull destination,
    uint32_t source,
    bool left,
    float gain
);



bool N60DownmixMapToRearOrSide(
    N60ChannelRoutingMatrix * _Nonnull matrix,
    const N60ProgramChannelLayout * _Nonnull destination,
    uint32_t source,
    bool left,
    float gain
);


/// Explicit semantic downmix compiler. Matching roles remain at unity; roles not
/// present in the destination are folded by documented policy. The resulting
/// matrix is ordinary PR53 routing data and adds no hidden render-path behavior.

bool N60DownmixCompile(
    N60ProgramChannelLayout source,
    N60ProgramChannelLayout destination,
    N60DownmixLFEPolicy lfePolicy,
    N60DownmixPlan * _Nonnull planOut
);



#ifdef __cplusplus
}
#endif

#endif
