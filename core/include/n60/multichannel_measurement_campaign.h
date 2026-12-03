#ifndef N60MultichannelMeasurementCampaign_h
#define N60MultichannelMeasurementCampaign_h

#include "n60/nullability.h"
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

#include "n60/multichannel_calibration.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_CALIBRATION_OUTPUT_CHANNEL_UNMAPPED UINT32_MAX

typedef struct {
    N60CalibrationSourceDescriptor source;
    uint32_t calibrationSourceIndex;
    uint32_t physicalOutputChannelIndex;
} N60MeasurementSourceRoute;

typedef struct {
    uint32_t seatIndex;
    uint32_t sourceRouteIndex;
    uint32_t calibrationSourceIndex;
    uint32_t physicalOutputChannelIndex;
    N60CalibrationSourceDescriptor source;
    bool valid;
} N60MeasurementTarget;

typedef struct {
    uint32_t seatCount;
    uint32_t sourceRouteCount;
    N60MeasurementSourceRoute routes[N60_CALIBRATION_MAX_SOURCES];
    bool seatIncluded[N60_CALIBRATION_MAX_SEATS];
    uint32_t totalMeasurementCount;
    uint32_t completedMeasurementCount;
    uint32_t cursorSeat;
    uint32_t cursorRoute;
    bool started;
    bool complete;
} N60MultichannelMeasurementCampaign;

/// Creates a campaign from the calibration matrix plus an explicit physical-output
/// map. Mapping remains a control-plane responsibility: semantic program roles are
/// never assumed to equal Core Audio channel indices.
bool N60MultichannelMeasurementCampaignMake(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const uint32_t * N60_NONNULL physicalOutputChannelsBySource,
    N60MultichannelMeasurementCampaign * N60_NONNULL campaignOut
);

N60MeasurementTarget N60MultichannelMeasurementCampaignCurrentTarget(
    const N60MultichannelMeasurementCampaign * N60_NULLABLE campaign
);

bool N60MultichannelMeasurementCampaignStart(
    N60MultichannelMeasurementCampaign * N60_NONNULL campaign
);

/// Advances only after the caller has fully materialized/analyzed the current
/// source/seat measurement. This keeps asynchronous analysis ownership explicit.
bool N60MultichannelMeasurementCampaignCompleteCurrentTarget(
    N60MultichannelMeasurementCampaign * N60_NONNULL campaign
);

float N60MultichannelMeasurementCampaignProgress(
    const N60MultichannelMeasurementCampaign * N60_NULLABLE campaign
);

#ifdef __cplusplus
}
#endif

#endif

