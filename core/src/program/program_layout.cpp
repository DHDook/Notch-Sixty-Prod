#include "n60/program_layout.h"

extern "C" {

N60ProgramChannelLayout N60ProgramChannelLayoutMakeCustom(
    const N60ProgramChannelRole * _Nullable roles,
    uint32_t channelCount
) {
    N60ProgramChannelLayout layout = {};
    layout.identifier = N60ProgramLayoutCustom;
    if (roles == NULL || channelCount == 0u || channelCount > N60_MAX_PROGRAM_CHANNELS) {
        return layout;
    }
    layout.channelCount = channelCount;
    for (uint32_t index = 0; index < channelCount; ++index) {
        layout.channels[index] = roles[index];
    }
    return layout;
}

N60ProgramChannelLayout N60ProgramChannelLayoutMakeStandard(
    N60ProgramLayoutIdentifier identifier
) {
    N60ProgramChannelLayout layout = {};
    layout.identifier = identifier;

    switch (identifier) {
        case N60ProgramLayoutStereo:
            layout.channelCount = 2u;
            layout.channels[0] = N60ProgramChannelRoleFrontLeft;
            layout.channels[1] = N60ProgramChannelRoleFrontRight;
            break;

        case N60ProgramLayoutFiveOne:
            layout.channelCount = 6u;
            layout.channels[0] = N60ProgramChannelRoleFrontLeft;
            layout.channels[1] = N60ProgramChannelRoleFrontRight;
            layout.channels[2] = N60ProgramChannelRoleFrontCenter;
            layout.channels[3] = N60ProgramChannelRoleLowFrequencyEffects;
            layout.channels[4] = N60ProgramChannelRoleSideLeft;
            layout.channels[5] = N60ProgramChannelRoleSideRight;
            break;

        case N60ProgramLayoutSevenOne:
            layout.channelCount = 8u;
            layout.channels[0] = N60ProgramChannelRoleFrontLeft;
            layout.channels[1] = N60ProgramChannelRoleFrontRight;
            layout.channels[2] = N60ProgramChannelRoleFrontCenter;
            layout.channels[3] = N60ProgramChannelRoleLowFrequencyEffects;
            layout.channels[4] = N60ProgramChannelRoleSideLeft;
            layout.channels[5] = N60ProgramChannelRoleSideRight;
            layout.channels[6] = N60ProgramChannelRoleRearLeft;
            layout.channels[7] = N60ProgramChannelRoleRearRight;
            break;

        case N60ProgramLayoutFiveOneTwo:
            layout.channelCount = 8u;
            layout.channels[0] = N60ProgramChannelRoleFrontLeft;
            layout.channels[1] = N60ProgramChannelRoleFrontRight;
            layout.channels[2] = N60ProgramChannelRoleFrontCenter;
            layout.channels[3] = N60ProgramChannelRoleLowFrequencyEffects;
            layout.channels[4] = N60ProgramChannelRoleSideLeft;
            layout.channels[5] = N60ProgramChannelRoleSideRight;
            layout.channels[6] = N60ProgramChannelRoleTopMiddleLeft;
            layout.channels[7] = N60ProgramChannelRoleTopMiddleRight;
            break;

        case N60ProgramLayoutFiveOneFour:
            layout.channelCount = 10u;
            layout.channels[0] = N60ProgramChannelRoleFrontLeft;
            layout.channels[1] = N60ProgramChannelRoleFrontRight;
            layout.channels[2] = N60ProgramChannelRoleFrontCenter;
            layout.channels[3] = N60ProgramChannelRoleLowFrequencyEffects;
            layout.channels[4] = N60ProgramChannelRoleSideLeft;
            layout.channels[5] = N60ProgramChannelRoleSideRight;
            layout.channels[6] = N60ProgramChannelRoleTopFrontLeft;
            layout.channels[7] = N60ProgramChannelRoleTopFrontRight;
            layout.channels[8] = N60ProgramChannelRoleTopRearLeft;
            layout.channels[9] = N60ProgramChannelRoleTopRearRight;
            break;

        case N60ProgramLayoutSevenOneFour:
            layout.channelCount = 12u;
            layout.channels[0] = N60ProgramChannelRoleFrontLeft;
            layout.channels[1] = N60ProgramChannelRoleFrontRight;
            layout.channels[2] = N60ProgramChannelRoleFrontCenter;
            layout.channels[3] = N60ProgramChannelRoleLowFrequencyEffects;
            layout.channels[4] = N60ProgramChannelRoleSideLeft;
            layout.channels[5] = N60ProgramChannelRoleSideRight;
            layout.channels[6] = N60ProgramChannelRoleRearLeft;
            layout.channels[7] = N60ProgramChannelRoleRearRight;
            layout.channels[8] = N60ProgramChannelRoleTopFrontLeft;
            layout.channels[9] = N60ProgramChannelRoleTopFrontRight;
            layout.channels[10] = N60ProgramChannelRoleTopRearLeft;
            layout.channels[11] = N60ProgramChannelRoleTopRearRight;
            break;

        case N60ProgramLayoutNineOneSix:
            layout.channelCount = 16u;
            layout.channels[0] = N60ProgramChannelRoleFrontLeft;
            layout.channels[1] = N60ProgramChannelRoleFrontRight;
            layout.channels[2] = N60ProgramChannelRoleFrontCenter;
            layout.channels[3] = N60ProgramChannelRoleLowFrequencyEffects;
            layout.channels[4] = N60ProgramChannelRoleSideLeft;
            layout.channels[5] = N60ProgramChannelRoleSideRight;
            layout.channels[6] = N60ProgramChannelRoleRearLeft;
            layout.channels[7] = N60ProgramChannelRoleRearRight;
            layout.channels[8] = N60ProgramChannelRoleWideLeft;
            layout.channels[9] = N60ProgramChannelRoleWideRight;
            layout.channels[10] = N60ProgramChannelRoleTopFrontLeft;
            layout.channels[11] = N60ProgramChannelRoleTopFrontRight;
            layout.channels[12] = N60ProgramChannelRoleTopMiddleLeft;
            layout.channels[13] = N60ProgramChannelRoleTopMiddleRight;
            layout.channels[14] = N60ProgramChannelRoleTopRearLeft;
            layout.channels[15] = N60ProgramChannelRoleTopRearRight;
            break;

        case N60ProgramLayoutCustom:
        default:
            layout.identifier = N60ProgramLayoutCustom;
            layout.channelCount = 0u;
            break;
    }

    return layout;
}

bool N60ProgramChannelLayoutIsValid(
    const N60ProgramChannelLayout * _Nullable layout
) {
    if (layout == NULL || layout->channelCount == 0u || layout->channelCount > N60_MAX_PROGRAM_CHANNELS) {
        return false;
    }

    for (uint32_t index = 0; index < layout->channelCount; ++index) {
        const N60ProgramChannelRole role = layout->channels[index];
        if (!N60ProgramChannelRoleIsSemantic(role)) {
            return false;
        }
        for (uint32_t previous = 0; previous < index; ++previous) {
            if (layout->channels[previous] == role) {
                return false;
            }
        }
    }

    if (layout->identifier != N60ProgramLayoutCustom) {
        const N60ProgramChannelLayout canonical = N60ProgramChannelLayoutMakeStandard(layout->identifier);
        if (canonical.channelCount != layout->channelCount) {
            return false;
        }
        for (uint32_t index = 0; index < layout->channelCount; ++index) {
            if (canonical.channels[index] != layout->channels[index]) {
                return false;
            }
        }
    }

    return true;
}

int32_t N60ProgramChannelLayoutIndexOfRole(
    const N60ProgramChannelLayout * _Nullable layout,
    N60ProgramChannelRole role
) {
    if (layout == NULL || !N60ProgramChannelRoleIsSemantic(role)) {
        return -1;
    }
    for (uint32_t index = 0; index < layout->channelCount && index < N60_MAX_PROGRAM_CHANNELS; ++index) {
        if (layout->channels[index] == role) {
            return (int32_t)index;
        }
    }
    return -1;
}

bool N60ProgramChannelLayoutIsStereoCompatible(
    const N60ProgramChannelLayout * _Nullable layout
) {
    return layout != NULL
        && layout->channelCount == 2u
        && layout->channels[0] == N60ProgramChannelRoleFrontLeft
        && layout->channels[1] == N60ProgramChannelRoleFrontRight;
}

}  // extern "C"
