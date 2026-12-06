// Control-plane design code ported from the header-only C original (E21 S12 part 5, G52); see n60/spatial.h.
#include "n60/spatial.h"

#include <cmath>
#include <cstddef>

// Unqualified C math names, as the C original used them (portable across libc++ and libstdc++).
using std::isfinite;
using std::fabs;
using std::floor;
using std::exp;
using std::sin;
using std::cos;
using std::pow;
using std::atan2;
using std::hypot;
using std::sqrt;
using std::fmin;
using std::fmax;

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

extern "C" {

bool N60SpeakerCrossfeedSnapshotIsValid(N60SpeakerCrossfeedSnapshot snapshot) {
    return isfinite(snapshot.amount)
        && snapshot.amount >= 0.0f
        && snapshot.amount <= 0.5f;
}

bool N60SpeakerCrossfeedDesign(
    double amount,
    bool enabled,
    N60SpeakerCrossfeedSnapshot *snapshotOut
) {
    if (snapshotOut == NULL || !isfinite(amount) || amount < 0.0 || amount > 0.5) return false;
    N60SpeakerCrossfeedSnapshot snapshot = {
        .enabled = enabled,
        .amount = (float)amount,
    };
    if (!N60SpeakerCrossfeedSnapshotIsValid(snapshot)) return false;
    *snapshotOut = snapshot;
    return true;
}

}
