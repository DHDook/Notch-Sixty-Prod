#ifndef N60_PROGRAM_LAYOUT_H
#define N60_PROGRAM_LAYOUT_H

#include "n60/nullability.h"
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Maximum semantic program-channel count supported by the post-v1 architecture.
/// The realtime representation remains fixed-size/allocation-free while leaving
/// substantial room beyond the currently named 9.1.6 standard layout.
#define N60_MAX_PROGRAM_CHANNELS 32u

/// Stable semantic identities for program channels. These are intentionally
/// independent of Core Audio stream order and physical output channel numbers.
/// Custom1...Custom16 are stable manually-assigned identities for future/custom
/// layouts; automatic Core Audio label mapping must never infer them.
typedef enum {
    N60ProgramChannelRoleUnused = 0,
    N60ProgramChannelRoleFrontLeft,
    N60ProgramChannelRoleFrontRight,
    N60ProgramChannelRoleFrontCenter,
    N60ProgramChannelRoleLowFrequencyEffects,
    N60ProgramChannelRoleSideLeft,
    N60ProgramChannelRoleSideRight,
    N60ProgramChannelRoleRearLeft,
    N60ProgramChannelRoleRearRight,
    N60ProgramChannelRoleWideLeft,
    N60ProgramChannelRoleWideRight,
    N60ProgramChannelRoleTopFrontLeft,
    N60ProgramChannelRoleTopFrontRight,
    N60ProgramChannelRoleTopMiddleLeft,
    N60ProgramChannelRoleTopMiddleRight,
    N60ProgramChannelRoleTopRearLeft,
    N60ProgramChannelRoleTopRearRight,
    N60ProgramChannelRoleCustom1,
    N60ProgramChannelRoleCustom2,
    N60ProgramChannelRoleCustom3,
    N60ProgramChannelRoleCustom4,
    N60ProgramChannelRoleCustom5,
    N60ProgramChannelRoleCustom6,
    N60ProgramChannelRoleCustom7,
    N60ProgramChannelRoleCustom8,
    N60ProgramChannelRoleCustom9,
    N60ProgramChannelRoleCustom10,
    N60ProgramChannelRoleCustom11,
    N60ProgramChannelRoleCustom12,
    N60ProgramChannelRoleCustom13,
    N60ProgramChannelRoleCustom14,
    N60ProgramChannelRoleCustom15,
    N60ProgramChannelRoleCustom16,
} N60ProgramChannelRole;

/// Canonical internal layouts. A custom layout remains available for future
/// layouts without changing the fixed realtime representation.
typedef enum {
    N60ProgramLayoutCustom = 0,
    N60ProgramLayoutStereo,
    N60ProgramLayoutFiveOne,
    N60ProgramLayoutSevenOne,
    N60ProgramLayoutFiveOneTwo,
    N60ProgramLayoutFiveOneFour,
    N60ProgramLayoutSevenOneFour,
    N60ProgramLayoutNineOneSix,
} N60ProgramLayoutIdentifier;

typedef struct {
    N60ProgramLayoutIdentifier identifier;
    uint32_t channelCount;
    N60ProgramChannelRole channels[N60_MAX_PROGRAM_CHANNELS];
} N60ProgramChannelLayout;

static inline bool N60ProgramChannelRoleIsSemantic(N60ProgramChannelRole role) {
    return role > N60ProgramChannelRoleUnused && role <= N60ProgramChannelRoleCustom16;
}

static inline bool N60ProgramChannelRoleIsNamedSpeaker(N60ProgramChannelRole role) {
    return role > N60ProgramChannelRoleUnused && role <= N60ProgramChannelRoleTopRearRight;
}

static inline bool N60ProgramChannelRoleIsCustom(N60ProgramChannelRole role) {
    return role >= N60ProgramChannelRoleCustom1 && role <= N60ProgramChannelRoleCustom16;
}

N60ProgramChannelLayout N60ProgramChannelLayoutMakeCustom(
    const N60ProgramChannelRole * N60_NULLABLE roles,
    uint32_t channelCount
);

/// Internal canonical order is semantic and explicit; it must never be assumed
/// to equal a device's Core Audio stream order. The router performs that mapping
/// explicitly from channel labels/layout metadata.
N60ProgramChannelLayout N60ProgramChannelLayoutMakeStandard(
    N60ProgramLayoutIdentifier identifier
);

/// Structural validation is control-plane safe and allocation-free. Standard
/// layouts must exactly match their canonical semantic order. Custom layouts may
/// use any unique semantic roles within the fixed 32-channel limit.
bool N60ProgramChannelLayoutIsValid(
    const N60ProgramChannelLayout * N60_NULLABLE layout
);

int32_t N60ProgramChannelLayoutIndexOfRole(
    const N60ProgramChannelLayout * N60_NULLABLE layout,
    N60ProgramChannelRole role
);

/// Compatibility gate for the existing shipping stereo render kernel.
bool N60ProgramChannelLayoutIsStereoCompatible(
    const N60ProgramChannelLayout * N60_NULLABLE layout
);

#ifdef __cplusplus
}
#endif

#endif