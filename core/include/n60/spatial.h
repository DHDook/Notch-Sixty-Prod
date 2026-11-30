#ifndef N60_SPATIAL_H
#define N60_SPATIAL_H
/* E21 S12 part 5 (G52): ported to core C++ from the C original, behaviour unchanged. Control plane only: design and validation
 * functions never run in an audio callback and never allocate. Latency: none. Rates: any finite rate (8 kHz to 384 kHz validated
 * where the design needs it). Channels: not applicable (the snapshots feed the stereo graph). Reset: plain values, nothing to reset. */

#include <math.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool enabled;
    double position;
    float leftGainLinear;
    float rightGainLinear;
} N60SymmetryBalanceSnapshot;

typedef struct {
    bool enabled;
    float amount;
} N60SpeakerCrossfeedSnapshot;

typedef struct {
    bool enabled;
    float amount;
    double headShadowFrequencyHz;
    float headShadowAlpha;
} N60CrosstalkCancellationSnapshot;

bool N60CrosstalkCancellationSnapshotIsValid(N60CrosstalkCancellationSnapshot snapshot);

bool N60CrosstalkCancellationDesign(
    double sampleRate,
    double amount,
    double headShadowFrequencyHz,
    bool enabled,
    N60CrosstalkCancellationSnapshot *snapshotOut
);

bool N60SpeakerCrossfeedSnapshotIsValid(N60SpeakerCrossfeedSnapshot snapshot);

bool N60SpeakerCrossfeedDesign(
    double amount,
    bool enabled,
    N60SpeakerCrossfeedSnapshot *snapshotOut
);

bool N60SymmetryBalanceSnapshotIsValid(N60SymmetryBalanceSnapshot snapshot);

bool N60SymmetryBalanceDesign(
    double position,
    bool enabled,
    N60SymmetryBalanceSnapshot *snapshotOut
);

#ifdef __cplusplus
}
#endif

#endif
