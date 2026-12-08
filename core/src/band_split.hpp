// libn60core shared Linkwitz-Riley band split (E38 S13): the LR4/LR8 band-pass tree the multiband compressor introduced
// (E28 G42, N bands in E33 S5b), moved here so the dynamics-restore stage runs the same split. Per-lane filter state
// (LaneState) so a stage can split any number of lanes two at a time; the arithmetic is the multiband's, unchanged, and
// its output stays bit-identical (core/tests/test_dynamics_restore.cpp checks golden hashes of the 29/43/44/73-value blocks).
//
// Derivation (public specifications): each corner is a Linkwitz-Riley low-pass and high-pass, LR4 (two cascaded
// 2nd-order Butterworth biquads, Q = 1/sqrt(2)) or LR8 (two cascaded 4th-order Butterworth filters, section Qs 0.5412 and
// 1.3066; Linkwitz and Riley, JAES 1976), designed with the RBJ cookbook biquads. The all-pass AP_c is LP_c + HP_c, which for
// an LRn is the Butterworth-(n/2) all-pass: one Q = 1/sqrt(2) section for LR4, the two Butterworth-4 sections for LR8. The
// tree runs from the top corner down: band c+1 = AP_0..AP_(c-1)(HP_c(y_(c+1))), y_c = LP_c(y_(c+1)), y_(N-1) = x; the lowest
// corner gives bands 0 and 1 as LP_0(y_1) and HP_0(y_1). The band sum is the product of the corner all-passes, flat in
// magnitude (Lipshitz and Vanderkooy, JAES 1986, all-pass compensation of a cascaded split).
//
// Realtime: header-only, no allocation, no locks. splitChunk runs on the audio thread over at most kChunk frames with two
// kChunk-sized double scratch arrays on the stack (4 KB). Coefficients and state are double. The functions are static (one
// copy per translation unit): a test or tool built with other floating-point contraction cannot replace the engine's copy
// through the linker's inline-function merging and change its rounding.
#ifndef N60_CORE_BAND_SPLIT_HPP
#define N60_CORE_BAND_SPLIT_HPP

#include "platform/rt.hpp"
#include "simd/simd.hpp"

#include <cmath>
#include <cstdint>
#include <cstring>

namespace n60 {
namespace bsplit {

constexpr double kPi = 3.14159265358979323846264338327950288;
constexpr double kQ = 0.7071067811865476;
constexpr uint32_t kMaxBands = 5;
constexpr uint32_t kMaxCorners = kMaxBands - 1;
constexpr uint32_t kMaxSections = 4;
constexpr uint32_t kApPairs = 6;  // (band, lower corner) all-pass pairs: bands 2..4 hold 1 + 2 + 3
constexpr uint32_t kChunk = 128;

struct Bq {
    double b0, b1, b2, a1, a2;
};
struct BqState {
    double z1, z2;
};
static_assert(sizeof(Bq) == 5 * sizeof(double), "cascadePair reads the five coefficients as an array");

static inline Bq identityBq() { return Bq{1.0, 0.0, 0.0, 0.0, 0.0}; }

static inline double runBqD(const Bq &c, BqState &s, double in) N60_RT_NONBLOCKING {
    const double out = c.b0 * in + s.z1;
    s.z1 = c.b1 * in - c.a1 * out + s.z2;
    s.z2 = c.b2 * in - c.a2 * out;
    return out;
}

// RBJ low-pass and high-pass, normalised in double (the kernel's N60BiquadDesign). False leaves `out` untouched.
static inline bool designBq(bool highPass, double rate, double f, double q, Bq &out) N60_RT_NONBLOCKING {
    if (!std::isfinite(f) || f <= 0.0 || f >= rate * 0.5 || !std::isfinite(q) || q <= 0.0) return false;
    const double omega = 2.0 * kPi * f / rate;
    const double cosO = std::cos(omega);
    const double sinO = std::sin(omega);
    const double alpha = sinO / (2.0 * q);
    double b0, b1, b2;
    if (!highPass) {
        b0 = (1.0 - cosO) * 0.5; b1 = 1.0 - cosO; b2 = (1.0 - cosO) * 0.5;
    } else {
        b0 = (1.0 + cosO) * 0.5; b1 = -(1.0 + cosO); b2 = (1.0 + cosO) * 0.5;
    }
    const double a0 = 1.0 + alpha, a1 = -2.0 * cosO, a2 = 1.0 - alpha;
    if (!std::isfinite(a0) || std::fabs(a0) < 1.0e-20) return false;
    const Bq c{b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
    if (!std::isfinite(c.b0) || !std::isfinite(c.b1) || !std::isfinite(c.b2) || !std::isfinite(c.a1) || !std::isfinite(c.a2)) return false;
    out = c;
    return true;
}

// RBJ all-pass (same denominator as the low-pass at the same Q).
static inline bool designAllPass(double rate, double f, double q, Bq &out) N60_RT_NONBLOCKING {
    if (!std::isfinite(f) || f <= 0.0 || f >= rate * 0.5 || !std::isfinite(q) || q <= 0.0) return false;
    const double omega = 2.0 * kPi * f / rate;
    const double cosO = std::cos(omega);
    const double alpha = std::sin(omega) / (2.0 * q);
    const double a0 = 1.0 + alpha;
    if (!std::isfinite(a0) || std::fabs(a0) < 1.0e-20) return false;
    const Bq c{(1.0 - alpha) / a0, -2.0 * cosO / a0, 1.0, -2.0 * cosO / a0, (1.0 - alpha) / a0};
    if (!std::isfinite(c.b0) || !std::isfinite(c.b1) || !std::isfinite(c.a1) || !std::isfinite(c.a2)) return false;
    out = c;
    return true;
}

// The kernel's N60CrossoverTopologyQValues.
static inline uint32_t sectionQs(bool lr8, double q[kMaxSections]) N60_RT_NONBLOCKING {
    if (!lr8) {
        q[0] = q[1] = kQ;
        return 2;
    }
    q[0] = q[2] = 0.5411961001461970;
    q[1] = q[3] = 1.3065629648763766;
    return 4;
}

// One crossover set: per corner c the low-pass LP_c and high-pass HP_c (2 or 4 sections) and the all-pass AP_c (1 or 2
// sections). Coefficients and states are split so a crossfade copies both cheaply.
struct XCoef {
    Bq lp[kMaxCorners][kMaxSections], hp[kMaxCorners][kMaxSections], ap[kMaxCorners][2];
};
// One lane's filter state for one crossover set. The tree runs each all-pass once per band above its corner, so the all-pass
// states are per (band, corner) pair.
struct LaneState {
    BqState lp[kMaxCorners][kMaxSections], hp[kMaxCorners][kMaxSections];
    BqState ap[kApPairs][2];
};
static inline uint32_t apPair(uint32_t band, uint32_t corner) { return (band - 1) * (band - 2) / 2 + corner; }  // band >= 2, corner <= band - 2

// Designs corner c of `k` at `hz`: section count `sec` (2 LR4, 4 LR8) and all-pass section count `apN`. A design the rate
// cannot hold leaves identity sections. Bounded libm, no allocation (also called at a live corner edit).
static inline void designCorner(XCoef &k, uint32_t &sec, uint32_t &apN, bool lr8, double rate, uint32_t c, float hz) N60_RT_NONBLOCKING {
    double q[kMaxSections] = {};
    const uint32_t n = sectionQs(lr8, q);
    for (uint32_t i = 0; i < kMaxSections; ++i) {
        k.lp[c][i] = identityBq();
        if (i < n && !designBq(false, rate, double(hz), q[i], k.lp[c][i])) k.lp[c][i] = identityBq();
        k.hp[c][i] = identityBq();
        if (i < n && !designBq(true, rate, double(hz), q[i], k.hp[c][i])) k.hp[c][i] = identityBq();
    }
    apN = lr8 ? 2u : 1u;
    for (uint32_t i = 0; i < 2; ++i) {
        k.ap[c][i] = identityBq();
        if (i < apN && !designAllPass(rate, double(hz), lr8 ? (i == 0 ? q[0] : q[1]) : kQ, k.ap[c][i])) k.ap[c][i] = identityBq();
    }
    sec = n;
}

// E20 S10 part 4 (G14): `n` cascaded sections for two lanes at once over `cn` samples (x element 0 is the first lane, 1 the
// second), the same per-section arithmetic as runBqD with fused multiply-adds (simd::biquadPair).
static inline void cascadePair(const Bq *c, BqState *sl, BqState *sr, uint32_t n, simd::f64x2 *x, uint32_t cn) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i < n; ++i) simd::biquadPair(&c[i].b0, sl[i].z1, sl[i].z2, &sr[i].z1, &sr[i].z2, x, cn);
}
static inline void roundToFloat(simd::f64x2 *x, uint32_t cn) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i < cn; ++i) x[i] = simd::pair(static_cast<double>(static_cast<float>(simd::lane(x[i], 0))), static_cast<double>(static_cast<float>(simd::lane(x[i], 1))));
}
static inline void storePair(const simd::f64x2 *x, float *l, float *r, uint32_t cn) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i < cn; ++i) {
        l[i] = static_cast<float>(simd::lane(x[i], 0));
        r[i] = static_cast<float>(simd::lane(x[i], 1));
    }
}

// One crossover split of a chunk (cn <= kChunk) of two lanes through the set k with states (sl, sr) into `n` bands (output
// pointers per band). `tree` false is the multiband's residual three-band mode: band 1 is left to the caller (dry - low -
// high). Otherwise the band-pass tree of the header derivation.
static inline void splitChunk(const XCoef &k, LaneState &sl, LaneState &sr, const uint32_t *sec, const uint32_t *apN, uint32_t n, bool tree,
                       const simd::f64x2 *xin, uint32_t cn, float *const *bl, float *const *br) N60_RT_NONBLOCKING {
    simd::f64x2 y[kChunk], t[kChunk];
    if (!tree) {
        std::memcpy(y, xin, sizeof(simd::f64x2) * cn);
        cascadePair(k.lp[0], sl.lp[0], sr.lp[0], sec[0], y, cn);
        storePair(y, bl[0], br[0], cn);
        std::memcpy(t, xin, sizeof(simd::f64x2) * cn);
        cascadePair(k.hp[1], sl.hp[1], sr.hp[1], sec[1], t, cn);
        storePair(t, bl[2], br[2], cn);
        return;
    }
    std::memcpy(y, xin, sizeof(simd::f64x2) * cn);
    for (uint32_t c = n - 2; c >= 1; --c) {
        std::memcpy(t, y, sizeof(simd::f64x2) * cn);
        cascadePair(k.hp[c], sl.hp[c], sr.hp[c], sec[c], t, cn);
        roundToFloat(t, cn);
        for (uint32_t a = 0; a < c; ++a) cascadePair(k.ap[a], sl.ap[apPair(c + 1, a)], sr.ap[apPair(c + 1, a)], apN[a], t, cn);
        storePair(t, bl[c + 1], br[c + 1], cn);
        cascadePair(k.lp[c], sl.lp[c], sr.lp[c], sec[c], y, cn);
        roundToFloat(y, cn);
    }
    std::memcpy(t, y, sizeof(simd::f64x2) * cn);
    cascadePair(k.lp[0], sl.lp[0], sr.lp[0], sec[0], t, cn);
    storePair(t, bl[0], br[0], cn);
    cascadePair(k.hp[0], sl.hp[0], sr.hp[0], sec[0], y, cn);
    storePair(y, bl[1], br[1], cn);
}

}  // namespace bsplit
}  // namespace n60

#endif
