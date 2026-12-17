// E38 I10 S32: the static dynamics laws in one place, so the engine stage (core/src/stages_dsp.cpp) and the page curve
// (n60_measure_dynamics_*) agree by construction. Templates on the float type: the stage runs them in float, the measure
// functions in double; the arithmetic order is the same in both.
//
// Sources (equations only; no code reference): Giannoulis, Massberg and Reiss, "Digital dynamic range compressor design - a
// tutorial and analysis", JAES 60(6), 2012 (gain computer, soft knee); Zoelzer (ed.), DAFX, 2nd ed., Wiley 2011, ch. 4
// (upward and downward compression and expansion as one static curve); Reiss and McPherson, Audio Effects: Theory,
// Implementation and Application, CRC Press 2014, ch. 6.
//
// Realtime: pure functions of their arguments; no allocation, no state, no exceptions.
#pragma once

#include <algorithm>
#include <cmath>

namespace n60::dynlaw {

// Downward compression: the gain in dB (<= 0) at `over` = level - threshold dB, with slope = 1/ratio - 1 (<= 0) and a
// quadratic soft knee of width `knee` dB centred on the threshold (C1 at both edges; knee <= 0 is the hard law).
template <typename T>
inline T compression(T over, T slope, T knee) {
    if (knee <= T(0)) return over > T(0) ? slope * over : T(0);
    const T half = knee * T(0.5);
    if (over >= half) return slope * over;
    if (over > -half) {
        const T k = over + half;
        return slope * k * k / (T(2) * knee);
    }
    return T(0);
}

// Downward expansion: the gain in dB (<= 0), slope = ratio - 1 (the compressor's knee mirrored).
template <typename T>
inline T expansion(T over, T slope, T knee) {
    if (knee <= T(0)) return over >= T(0) ? T(0) : slope * over;
    const T half = knee * T(0.5);
    if (over >= half) return T(0);
    if (over > -half) {
        const T position = over - half;
        return -slope * position * position / (T(2) * knee);
    }
    return slope * over;
}

// Upward compression, the lift in dB (>= 0) before the cap and the floor: s = 1 - 1/ratio (>= 0), o = level - threshold.
// u(o) = -s*o for o <= -W/2; s*(o - W/2)^2 / (2W) for |o| < W/2; 0 for o >= W/2. C1 at both edges; W = 0 is the hard law.
template <typename T>
inline T upwardRaw(T over, T s, T knee) {
    if (knee <= T(0)) return over < T(0) ? -s * over : T(0);
    const T half = knee * T(0.5);
    if (over <= -half) return -s * over;
    if (over < half) {
        const T k = over - half;
        return s * k * k / (T(2) * knee);
    }
    return T(0);
}

// The lift in dB (>= 0): capped at maxBoost, then reduced 1 dB per dB below the floor (so it reaches 0 at floor - maxBoost
// and silence or the noise floor is never raised). The stage's gain is this plus the make-up.
template <typename T>
inline T upwardBoost(T level, T threshold, T s, T knee, T maxBoost, T floorDb) {
    const T u = std::min(maxBoost, upwardRaw(level - threshold, s, knee));
    return std::max(T(0), u - std::max(T(0), floorDb - level));
}

// The level whose lift is `boost` (0 < boost <= maxBoost) on the louder side of the floor, in closed form; false when no
// level gives it (ratio 1, boost beyond the cap, or the level would lie below the floor).
inline bool upwardInputForBoost(double threshold, double s, double knee, double maxBoost, double floorDb, double boost,
                                double *level) {
    if (!(s > 0) || !(boost > 0) || boost > maxBoost) return false;
    double over;
    const double half = knee * 0.5;
    if (knee <= 0 || boost >= s * half) {
        over = -boost / s;
    } else {
        over = half - std::sqrt(2 * knee * boost / s);
    }
    const double l = threshold + over;
    if (l < floorDb) return false;
    *level = l;
    return true;
}

}  // namespace n60::dynlaw
