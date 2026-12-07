#ifndef N60_DYNAMIC_EQ_H
#define N60_DYNAMIC_EQ_H
/* E21 S12 part 5 (G52): ported to core C++ from the C original, behaviour unchanged. Control plane only: design and validation
 * functions never run in an audio callback and never allocate. Latency: none. Rates: any finite rate (8 kHz to 384 kHz validated
 * where the design needs it). Channels: not applicable (the snapshots feed the stereo graph). Reset: plain values, nothing to reset. */

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_DYNAMIC_EQ_MAX_BANDS 64u

typedef enum {
    N60DynamicEQDirectionCutOnly = 0,
    N60DynamicEQDirectionBoostOnly = 1,
    N60DynamicEQDirectionBoth = 2,
} N60DynamicEQDirection;

typedef enum {
    N60DynamicEQDetectorPeak = 0,
    N60DynamicEQDetectorRMS = 1,
} N60DynamicEQDetectorMode;

typedef enum {
    N60DynamicEQDomainLinkedStereo = 0,
    N60DynamicEQDomainDualMono = 1,
    N60DynamicEQDomainMidSide = 2,
} N60DynamicEQDomain;

typedef enum {
    N60DynamicEQLanePrimary = 0,
    N60DynamicEQLaneSecondary = 1,
} N60DynamicEQLane;

typedef enum {
    N60DynamicEQShapePeak = 0,
    N60DynamicEQShapeLowShelf = 1,
    N60DynamicEQShapeHighShelf = 2,
    N60DynamicEQShapeNotch = 3,
    N60DynamicEQShapeBandPass = 4,
    N60DynamicEQShapeTilt = 5,
} N60DynamicEQShape;

typedef struct {
    double b0;
    double b1;
    double b2;
    double a1;
    double a2;
} N60DynamicEQBiquadCoefficients;

typedef struct {
    bool enabled;
    N60DynamicEQShape shape;
    double frequencyHz;
    float q;
    float staticGainDB;
    float thresholdDB;
    float ratio;
    float rangeDB;
    float attackCoefficient;
    float releaseCoefficient;
    N60DynamicEQDirection direction;
    float boostThresholdDB;
    float boostRatio;
    float maxBoostDB;
    N60DynamicEQDetectorMode detectorMode;
    float rmsCoefficient;
    N60DynamicEQBiquadCoefficients analysisBandPass;
    N60DynamicEQBiquadCoefficients basisPrimary;
    N60DynamicEQBiquadCoefficients basisSecondary;
} N60DynamicEQBandSnapshot;

typedef struct {
    bool enabled;
    N60DynamicEQDomain domain;
    double sampleRate;
    uint32_t bandCount;
    uint32_t secondaryBandCount;
    float bypassTransitionCoefficient;
    N60DynamicEQBandSnapshot bands[N60_DYNAMIC_EQ_MAX_BANDS];
    N60DynamicEQBandSnapshot secondaryBands[N60_DYNAMIC_EQ_MAX_BANDS];
} N60DynamicEQSnapshot;

N60DynamicEQSnapshot N60DynamicEQSnapshotMakeBypassed(double sampleRate);
/// As `N60DynamicEQSnapshotMakeBypassed`, written in place (E23 G114: no 24 KB value on the caller's stack). Control plane.
void N60DynamicEQSnapshotInitBypassed(N60DynamicEQSnapshot *out, double sampleRate);
bool N60DynamicEQSnapshotSetEnabled(N60DynamicEQSnapshot *snapshot, bool enabled);
bool N60DynamicEQSnapshotSetDomain(N60DynamicEQSnapshot *snapshot, N60DynamicEQDomain domain);
bool N60DynamicEQSnapshotSetBand(
    N60DynamicEQSnapshot *snapshot,
    double sampleRate,
    uint32_t index,
    bool enabled,
    double frequencyHz,
    float q,
    float staticGainDB,
    float thresholdDB,
    float ratio,
    float rangeDB,
    float attackMs,
    float releaseMs,
    N60DynamicEQDirection direction,
    float boostThresholdDB,
    float boostRatio,
    float maxBoostDB,
    N60DynamicEQDetectorMode detectorMode,
    float rmsWindowMs
);
bool N60DynamicEQSnapshotSetBandForLane(
    N60DynamicEQSnapshot *snapshot,
    double sampleRate,
    N60DynamicEQLane lane,
    uint32_t index,
    bool enabled,
    N60DynamicEQShape shape,
    double frequencyHz,
    float q,
    float staticGainDB,
    float thresholdDB,
    float ratio,
    float rangeDB,
    float attackMs,
    float releaseMs,
    N60DynamicEQDirection direction,
    float boostThresholdDB,
    float boostRatio,
    float maxBoostDB,
    N60DynamicEQDetectorMode detectorMode,
    float rmsWindowMs
);
bool N60DynamicEQSnapshotIsValid(N60DynamicEQSnapshot snapshot);

#ifdef __cplusplus
}
#endif

#endif
