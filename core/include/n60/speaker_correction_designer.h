#ifndef N60SpeakerCorrectionDesigner_h
#define N60SpeakerCorrectionDesigner_h

#include "n60/nullability.h"
#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

#include "n60/multichannel_calibration.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_SPEAKER_CORRECTION_MAX_BANDS 8u
#define N60_SPEAKER_CORRECTION_PI 3.14159265358979323846

typedef struct {
    uint32_t maximumBandCount;
    float maximumBoostDB;
    float maximumCutDB;
    float minimumCorrectionHz;
    float maximumCorrectionHz;
    float minimumUsefulErrorDB;
    float correctionDamping;
    float defaultQ;
    float minimumBandSpacingOctaves;
} N60SpeakerCorrectionSettings;

typedef struct {
    bool valid;
    N60ProgramChannelRole role;
    float trimDB;
    uint32_t delayFrames;
    bool polarityInverted;
    uint32_t bandCount;
    N60BiquadBandSnapshot bands[N60_SPEAKER_CORRECTION_MAX_BANDS];
    float preCorrectionRMSErrorDB;
    float postCorrectionRMSErrorDB;
    float seatVarianceDBSquared;
} N60SpeakerCorrectionSourceDesign;

typedef struct {
    uint32_t sourceCount;
    N60SpeakerCorrectionSourceDesign sources[N60_MAX_PROGRAM_CHANNELS];
} N60SpeakerCorrectionPlan;

N60SpeakerCorrectionSettings N60SpeakerCorrectionSettingsMakeDefault(void);

bool N60SpeakerCorrectionSettingsIsValid(
    N60SpeakerCorrectionSettings settings,
    double sampleRate
);

float N60SpeakerCorrectionClampGain(
    float requestedGainDB,
    N60SpeakerCorrectionSettings settings
);

float N60SpeakerCorrectionBiquadMagnitudeDB(
    N60BiquadCoefficients coefficients,
    double sampleRate,
    double frequencyHz
);

float N60SpeakerCorrectionPlanResponseDB(
    const N60SpeakerCorrectionSourceDesign * N60_NONNULL design,
    double sampleRate,
    double frequencyHz
);

float N60SpeakerCorrectionRMSError(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const float * N60_NONNULL measuredMagnitudeDB,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60SpeakerCorrectionSourceDesign * N60_NONNULL design,
    N60SpeakerCorrectionSettings settings
);

bool N60SpeakerCorrectionFrequencyIsSpaced(
    const N60SpeakerCorrectionSourceDesign * N60_NONNULL design,
    float frequencyHz,
    float minimumBandSpacingOctaves
);

bool N60SpeakerCorrectionMakePeakingBand(
    double sampleRate,
    float frequencyHz,
    float gainDB,
    float q,
    N60BiquadBandSnapshot * N60_NONNULL bandOut
);

/// Offline/control-plane bounded PEQ fitter. It operates on the weighted spatial
/// magnitude response, never averages seat phase, limits boost aggressively, and
/// refuses to retain a new band unless the full-band RMS target error improves.
bool N60SpeakerCorrectionDesignSource(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    uint32_t calibrationSourceIndex,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60SpeakerAlignmentPlan * N60_NULLABLE alignment,
    N60SpeakerCorrectionSettings settings,
    N60SpeakerCorrectionSourceDesign * N60_NONNULL designOut
);

bool N60SpeakerCorrectionDesignPlan(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const float * N60_NONNULL targetMagnitudeDB,
    N60SpeakerCorrectionSettings settings,
    N60SpeakerCorrectionPlan * N60_NONNULL planOut
);

#ifdef __cplusplus
}
#endif

#endif

