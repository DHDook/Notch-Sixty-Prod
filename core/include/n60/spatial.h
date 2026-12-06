#ifndef N60_SPATIAL_H
#define N60_SPATIAL_H
/* E21 S12 part 5 (G52): ported to core C++ from the C original, behaviour unchanged. Control plane only: design and validation
 * functions never run in an audio callback and never allocate. Latency: none. Rates: any finite rate (8 kHz to 384 kHz validated
 * where the design needs it). Channels: not applicable (the snapshots feed the stereo graph). Reset: plain values, nothing to reset.
 * E35 S2: the one-knob crosstalk canceller design is retired; the CROSSTALK stage is a two-in two-out FIR designed by n60/xtc.h. */

#include <math.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool enabled;
    float amount;
} N60SpeakerCrossfeedSnapshot;

bool N60SpeakerCrossfeedSnapshotIsValid(N60SpeakerCrossfeedSnapshot snapshot);

bool N60SpeakerCrossfeedDesign(
    double amount,
    bool enabled,
    N60SpeakerCrossfeedSnapshot *snapshotOut
);

#ifdef __cplusplus
}
#endif

#endif
