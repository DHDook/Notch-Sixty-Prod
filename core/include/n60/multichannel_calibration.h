#ifndef N60MultichannelCalibration_h
#define N60MultichannelCalibration_h

#include "n60/nullability.h"
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

#include "n60/bass_management.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_CALIBRATION_MAX_SEATS 8u
/// E8 A4: the offline designers cover 8 subwoofers, decoupled from the frozen legacy-kernel `N60_MAX_SUBWOOFER_OUTPUTS` (4).
#define N60_CALIBRATION_MAX_SUBWOOFERS 8u
#define N60_CALIBRATION_MAX_SOURCES (N60_MAX_PROGRAM_CHANNELS + N60_CALIBRATION_MAX_SUBWOOFERS)
#define N60_CALIBRATION_MAX_FREQUENCY_BINS 128u
#define N60_CALIBRATION_MAX_TRIM_ATTENUATION_DB 24.0f

typedef enum {
    N60CalibrationSourceKindProgramSpeaker = 0,
    N60CalibrationSourceKindSubwoofer = 1,
} N60CalibrationSourceKind;

typedef struct {
    N60CalibrationSourceKind kind;
    N60ProgramChannelRole role;
    uint32_t subwooferIndex;
} N60CalibrationSourceDescriptor;

typedef struct {
    bool included;
    float weight;
} N60CalibrationSeat;

typedef struct {
    bool valid;
    uint32_t directArrivalFrame;
    int8_t directPolarity;
    float broadbandLevelDB;
    float magnitudeDB[N60_CALIBRATION_MAX_FREQUENCY_BINS];
    float phaseRadians[N60_CALIBRATION_MAX_FREQUENCY_BINS];
} N60CalibrationMeasuredResponse;

typedef struct {
    double sampleRate;
    uint32_t seatCount;
    uint32_t sourceCount;
    uint32_t frequencyCount;
    float frequenciesHz[N60_CALIBRATION_MAX_FREQUENCY_BINS];
    N60CalibrationSeat seats[N60_CALIBRATION_MAX_SEATS];
    N60CalibrationSourceDescriptor sources[N60_CALIBRATION_MAX_SOURCES];
    N60CalibrationMeasuredResponse responses[N60_CALIBRATION_MAX_SOURCES][N60_CALIBRATION_MAX_SEATS];
} N60MultichannelCalibrationMatrix;

typedef struct {
    bool valid;
    float trimDB;
    uint32_t delayFrames;
    bool polarityInverted;
    float weightedArrivalFrame;
    float weightedLevelDB;
    float seatVarianceDBSquared;
} N60SpeakerAlignmentResult;

typedef struct {
    uint32_t sourceCount;
    uint32_t referenceArrivalFrame;
    float commonLevelDB;
    N60SpeakerAlignmentResult sources[N60_CALIBRATION_MAX_SOURCES];
} N60SpeakerAlignmentPlan;

bool N60CalibrationSourceDescriptorIsValid(
    N60CalibrationSourceDescriptor source,
    uint32_t subwooferCount
);

/// Control-plane campaign model. Native LFE is not a physical acoustic source;
/// all non-LFE semantic speaker roles are measured individually, followed by
/// each physical subwoofer destination. Returns the matrix by value (about 334 KB): tests and the 8 MB main thread
/// only; anything that may run on a 512 KB worker uses `N60MultichannelCalibrationMatrixInit` (E23 G114).
N60MultichannelCalibrationMatrix N60MultichannelCalibrationMatrixMake(
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    uint32_t subwooferCount,
    uint32_t seatCount,
    const float * N60_NULLABLE frequenciesHz,
    uint32_t frequencyCount
);

/// As `N60MultichannelCalibrationMatrixMake`, written in place into caller storage (heap or preallocated) so no
/// 334 KB value lands on a thread stack (E23 G114). On invalid input `matrixOut` is left zeroed and false is returned.
/// Control plane only; no allocation.
bool N60MultichannelCalibrationMatrixInit(
    N60MultichannelCalibrationMatrix * N60_NONNULL matrixOut,
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    uint32_t subwooferCount,
    uint32_t seatCount,
    const float * N60_NULLABLE frequenciesHz,
    uint32_t frequencyCount
);

bool N60MultichannelCalibrationSetSeat(
    N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    uint32_t seatIndex,
    bool included,
    float weight
);

bool N60MultichannelCalibrationSetResponse(
    N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    uint32_t sourceIndex,
    uint32_t seatIndex,
    uint32_t directArrivalFrame,
    int8_t directPolarity,
    float broadbandLevelDB,
    const float * N60_NONNULL magnitudeDB,
    const float * N60_NONNULL phaseRadians
);

bool N60MultichannelCalibrationMatrixIsValid(
    const N60MultichannelCalibrationMatrix * N60_NULLABLE matrix,
    uint32_t expectedSubwooferCount
);

float N60CalibrationIncludedWeight(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix
);

bool N60MultichannelCalibrationWeightedMagnitude(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    uint32_t sourceIndex,
    float * N60_NONNULL magnitudeDBOut,
    float * N60_NULLABLE seatVarianceDBSquaredOut
);

/// Creates a safe speaker-alignment plan from all included seats. The latest
/// weighted acoustic arrival becomes the time reference, so compensation adds
/// delay only. The quietest weighted program speaker becomes the level reference,
/// so calibration trim never adds digital gain/headroom pressure.
bool N60MultichannelCalibrationMakeSpeakerAlignmentPlan(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    N60SpeakerAlignmentPlan * N60_NONNULL planOut
);

int32_t N60MultichannelCalibrationSourceIndexForRole(
    const N60MultichannelCalibrationMatrix * N60_NULLABLE matrix,
    N60ProgramChannelRole role
);

int32_t N60MultichannelCalibrationSourceIndexForSubwoofer(
    const N60MultichannelCalibrationMatrix * N60_NULLABLE matrix,
    uint32_t subwooferIndex
);

#ifdef __cplusplus
}
#endif

#endif

