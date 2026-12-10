// E38 S18 (G68, owner decision 9 Dec 2026): the Contrast law of the HPR dynamics restore, a smooth S-shaped gain with no knee.
//
// x is the momentary loudness of the harmonic part above its gated reference (LU). With the Contrast control c in 0..1 and the
// Range r (dB) the gain is
//     R(x) = c k x (1 - exp(-x^2 / (2 s^2)))    for x > 0, else 0,
//     g(x) = r tanh(R(x) / r).
// R is C-infinity and C^2 at 0 (R ~ c k x^3 / (2 s^2) near 0: flat start, no knee, no dead zone), and linear with slope c k for x >>
// s. The tanh replaces the old law's hard min(Range, .) so the top is smooth too. k = 2.8 is the slope of the replaced knee
// law (E38 S13, kContrastWeight); s = 1.2 LU sets where the S turns from flat to linear. Against the old law
// min(r, knee(2.8 c x)) with the 3 dB quadratic knee, |g_new - g_old| stays below 2.4 dB over x in 0..6 LU for every c and r
// (largest measured 2.31 dB, at the saturating top where the old law clips hard; E38 Log, S18, test_restore_hpr).
#ifndef N60_CORE_RESTORE_HPR_CONTRAST_LAW_HPP
#define N60_CORE_RESTORE_HPR_CONTRAST_LAW_HPP

#include <cmath>

namespace n60::restore_hpr {

constexpr double kContrastSlope = 2.8;   // dB of gain per LU far above the S
constexpr double kContrastSpanLu = 1.2;  // s: LU over which the S turns from flat to linear

// Control thread or the realtime thread at a 100 ms step (libm: exp, tanh). Pure.
inline double contrastGainDb(double xLu, double contrast, double rangeDb) {
    if (!(xLu > 0.0) || !(contrast > 0.0) || !(rangeDb > 0.0)) return 0.0;
    const double s2 = 2.0 * kContrastSpanLu * kContrastSpanLu;
    const double rise = contrast * kContrastSlope * xLu * (1.0 - std::exp(-xLu * xLu / s2));
    return rangeDb * std::tanh(rise / rangeDb);
}

}  // namespace n60::restore_hpr

#endif
