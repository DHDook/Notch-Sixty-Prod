#ifndef N60BinauralProfile_h
#define N60BinauralProfile_h

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#include "n60/program_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    N60BinauralProfileKindHRTF = 0,
    N60BinauralProfileKindBRIR = 1,
} N60BinauralProfileKind;

typedef enum {
    N60BinauralLFEModeEqualEar = 0,
    N60BinauralLFEModeDirectional = 1,
} N60BinauralLFEMode;

typedef struct {
    N60ProgramChannelRole role;
    double azimuthDegrees;
    double elevationDegrees;
    double distanceMeters;
} N60BinauralSourcePosition;

typedef struct {
    double sampleRate;
    N60ProgramChannelLayout programLayout;
    N60BinauralProfileKind kind;
    N60BinauralLFEMode lfeMode;
    uint32_t tapCount;
    uint32_t declaredLatencyFrames;
    N60BinauralSourcePosition sources[N60_MAX_PROGRAM_CHANNELS];
} N60BinauralProfileDescriptor;

/// Normalized two-receiver SOFA-style HRIR view used by the proprietary renderer.
/// A file/parser adapter must convert SOFA SourcePosition to spherical degrees/metres,
/// expose exactly two receiver IRs, and bake any SOFA Data.Delay into the IRs before
/// creating this view. The realtime renderer never parses HDF5/NetCDF/SOFA files.
typedef struct {
    double sampleRate;
    uint32_t measurementCount;
    uint32_t tapCount;
    const double * _Nonnull azimuthDegrees;
    const double * _Nonnull elevationDegrees;
    const double * _Nonnull distanceMeters;
    const float * _Nonnull leftIR;
    const float * _Nonnull rightIR;
} N60SOFAHRTFNormalizedView;

N60BinauralSourcePosition N60BinauralDefaultPositionForRole(
    N60ProgramChannelRole role
);

N60BinauralProfileDescriptor N60BinauralProfileDescriptorMake(
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    N60BinauralProfileKind kind,
    uint32_t tapCount
);

bool N60BinauralProfileDescriptorSetSourcePosition(
    N60BinauralProfileDescriptor * _Nonnull descriptor,
    uint32_t channelIndex,
    double azimuthDegrees,
    double elevationDegrees,
    double distanceMeters
);

bool N60BinauralProfileDescriptorIsValid(
    const N60BinauralProfileDescriptor * _Nullable descriptor,
    uint32_t maximumTapCount
);

bool N60SOFAHRTFNormalizedViewIsValid(
    const N60SOFAHRTFNormalizedView * _Nullable view,
    uint32_t maximumTapCount
);

void N60BinauralUnitVector(
    double azimuthDegrees,
    double elevationDegrees,
    double * _Nonnull x,
    double * _Nonnull y,
    double * _Nonnull z
);

/// Control-plane nearest-direction selection for a normalized SOFA HRIR view.
/// Direction dominates; distance is used only as a small tie-break term.
int32_t N60SOFAFindNearestMeasurement(
    const N60SOFAHRTFNormalizedView * _Nonnull view,
    N60BinauralSourcePosition target
);

#ifdef __cplusplus
}
#endif

#endif
