// E21 S12 part 8: ported from NotchSixty/Audio/Realtime/N60SubwooferTuning.h (header-only C) to core C++; same C types and function names.
#include "n60/subwoofer_tuning.h"

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

extern "C" {

bool N60SubwooferOutputSetEnabled(
    N60MultichannelBassManagementSnapshot * _Nonnull snapshot,
    uint32_t subwooferIndex,
    bool enabled
) {
    if (snapshot == NULL || subwooferIndex >= snapshot->subwooferCount) return false;
    snapshot->subwoofers[subwooferIndex].enabled = enabled;
    return true;
}

bool N60SubwooferOutputSetSubsonicHighPass(
    N60MultichannelBassManagementSnapshot * _Nonnull snapshot,
    uint32_t subwooferIndex,
    double frequencyHz,
    double q,
    bool enabled
) {
    if (snapshot == NULL
        || subwooferIndex >= snapshot->subwooferCount
        || !isfinite(frequencyHz)
        || frequencyHz <= 0.0
        || frequencyHz >= snapshot->sampleRate * 0.5
        || !isfinite(q)
        || q <= 0.0) {
        return false;
    }
    return N60SubwooferOutputSetEQBand(
        snapshot,
        subwooferIndex,
        N60_SUBWOOFER_SUBSONIC_SECTION,
        N60BiquadFilterTypeHighPass,
        frequencyHz,
        0.0,
        q,
        enabled
    );
}

bool N60SubwooferOutputSetPhaseAlignment(
    N60MultichannelBassManagementSnapshot * _Nonnull snapshot,
    uint32_t subwooferIndex,
    double frequencyHz,
    double q,
    bool enabled
) {
    if (snapshot == NULL
        || subwooferIndex >= snapshot->subwooferCount
        || !isfinite(frequencyHz)
        || frequencyHz <= 0.0
        || frequencyHz >= snapshot->sampleRate * 0.5
        || !isfinite(q)
        || q <= 0.0) {
        return false;
    }
    return N60SubwooferOutputSetEQBand(
        snapshot,
        subwooferIndex,
        N60_SUBWOOFER_PHASE_ALIGNMENT_SECTION,
        N60BiquadFilterTypeAllPass,
        frequencyHz,
        0.0,
        q,
        enabled
    );
}

bool N60SubwooferOutputSetUserEQBand(
    N60MultichannelBassManagementSnapshot * _Nonnull snapshot,
    uint32_t subwooferIndex,
    uint32_t userBandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
) {
    if (userBandIndex >= N60_SUBWOOFER_USER_EQ_SECTIONS) return false;
    return N60SubwooferOutputSetEQBand(
        snapshot,
        subwooferIndex,
        N60_SUBWOOFER_USER_EQ_FIRST_SECTION + userBandIndex,
        type,
        frequencyHz,
        gainDB,
        q,
        enabled
    );
}

}  // extern "C"
