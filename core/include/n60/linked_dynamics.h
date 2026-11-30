#ifndef N60_LINKED_DYNAMICS_H
#define N60_LINKED_DYNAMICS_H
/* E21 S12 part 6: ported to core C++ from the C original, behaviour unchanged. No allocation, no locks,
 * no exceptions. Latency: none. Rates: not applicable. Channels: up to N60_MAX_PROGRAM_CHANNELS. Reset: plain values. */

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "n60/program_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_LINKED_DYNAMICS_MAX_GROUPS N60_MAX_PROGRAM_CHANNELS

typedef enum {
    N60LinkedDynamicsDetectorPeak = 0,
    N60LinkedDynamicsDetectorRMS = 1,
} N60LinkedDynamicsDetectorMode;

typedef struct {
    uint32_t channelMask;
    N60LinkedDynamicsDetectorMode detectorMode;
} N60LinkedDynamicsGroup;

typedef struct {
    N60ProgramChannelLayout layout;
    uint32_t groupCount;
    N60LinkedDynamicsGroup groups[N60_LINKED_DYNAMICS_MAX_GROUPS];
    int8_t groupForChannel[N60_MAX_PROGRAM_CHANNELS];
} N60LinkedDynamicsLinkMap;


bool N60LinkedDynamicsGroupIsValid(
    N60LinkedDynamicsGroup group,
    uint32_t channelCount
);



bool N60LinkedDynamicsLinkMapMake(
    N60ProgramChannelLayout layout,
    const N60LinkedDynamicsGroup * _Nonnull groups,
    uint32_t groupCount,
    N60LinkedDynamicsLinkMap * _Nonnull mapOut
);



bool N60LinkedDynamicsAppendRolePairOrSingles(
    const N60ProgramChannelLayout * _Nonnull layout,
    N60ProgramChannelRole leftRole,
    N60ProgramChannelRole rightRole,
    N60LinkedDynamicsGroup * _Nonnull groups,
    uint32_t * _Nonnull count
);



bool N60LinkedDynamicsAppendSingletonRole(
    const N60ProgramChannelLayout * _Nonnull layout,
    N60ProgramChannelRole role,
    N60LinkedDynamicsGroup * _Nonnull groups,
    uint32_t * _Nonnull count
);


/// Conservative semantic defaults: stereo pairs share one detector/gain value,
/// while Center and native LFE remain independent. This preserves image motion
/// within symmetric speaker pairs and never links LFE to redirected bass/subs.

bool N60LinkedDynamicsLinkMapMakeSemanticDefaults(
    N60ProgramChannelLayout layout,
    N60LinkedDynamicsLinkMap * _Nonnull mapOut
);


/// Realtime-safe detector extraction. Envelope timing and compressor/limiter gain
/// computation remain owned by the existing dynamics engine; this primitive only
/// defines which channels share the detector signal.

bool N60LinkedDynamicsMeasureFrame(
    const N60LinkedDynamicsLinkMap * _Nonnull map,
    const float * _Nonnull input,
    float * _Nonnull groupDetectorOut
);


/// Applies one already-computed linear gain per linked detector group. Channels
/// outside a configured group pass at unity. Every channel in a group receives
/// exactly the same gain, preserving the pair/group image.

bool N60LinkedDynamicsApplyGroupGains(
    const N60LinkedDynamicsLinkMap * _Nonnull map,
    const float * _Nonnull input,
    const float * _Nonnull groupGainLinear,
    float * _Nonnull output
);



#ifdef __cplusplus
}
#endif

#endif
