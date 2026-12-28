// libn60core ABI v4 system stages (E6 S5, design note section 5). Portable C++20,
// standard library only, no Apple framework.
//
// Realtime documentation (docs/REALTIME_RULES.md), for runSystem:
//  - allocation: none. All state lives in the snapshot arena (lane state and stage-shared
//    state), laid out on the control thread. Nothing is allocated, locked or logged.
//  - synchronisation: none between stages. The howl-guard status and the ANC capture ring
//    are relaxed/acquire/release atomics the control thread reads; everything else is owned
//    by the realtime thread once the snapshot is published.
//  - latency: every stage adds 0 frames except CROSSTALK (256 + its modelling delay, xtc/stage.hpp) and PROTECTION, whose latency is the half-band
//    oversampling delay (32 frames at 2x, 48 at 4x) plus ceil(look-ahead high samples / factor). It applies whenever the
//    factor is above 1, also with the limiter and the clipper off (E6 S12f); only factor 1 with both off is a bypass.
//    BASS_MGMT in a phase mode (graph ABI v61, E38 S8) adds 256 + L frames on every output lane: its FIRs run on the
//    uniform-partition engine (conv/nufir.hpp, 256 frames for any length) and the LFE input and every lane it does not
//    filter pass through an in-stage ring of 256 + L frames (a copy, no arithmetic), so all lanes leave aligned.
//    Mode 0 (or no trailer) adds 0 and is the ABI v60 stage bit for bit. In modes 1 and 2 the bass sum passes the FIR in
//    float (the mains are float lanes already), so the sub path is float precision there; mode 0 stays double. The FIR
//    work is per callback and serial on the audio thread (no tail host or parallel path yet; the host keeps L within its
//    latency budget, gap G25).
//  - sample rate: any rate in [8 kHz, 768 kHz]. Times are converted to frames from the
//    snapshot rate. Filters and one-pole detectors are double precision.
//  - channels: 1..64 lanes. Pair stages need two distinct lanes. Protection and the pause
//    gate link all of their lanes (one detector); bass management reads its main lanes and
//    replaces its sub lane.
//  - reset: a fresh snapshot starts with zero filter, delay and detector memory, gains at
//    their targets (the injection gain and the pause gate start at their open/silent
//    values as documented per stage). BASS_MGMT phase modes are silent on every lane they write until their FIR lanes
//    have reached the history epoch (budgeted steps, as the FIR stage), and a new epoch restarts their rings at silence. A topology change is a new snapshot; the ANC capture
//    ring and the guard history restart with it (continuity across swaps belongs to S6).
//  - authorisation: ANC injection and capture are enabled only by a snapshot parameter
//    that the core never sets and a live post can never change.
#include "stages_system.hpp"
#include "idle.hpp"

#include <algorithm>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstring>
#include <type_traits>
#include <new>

#include "n60/rate_capacity.h"
#include "n60/xover.h"
#include "conv/nufir.hpp"
#include "simd/simd.hpp"
#include "xtc/stage.hpp"
#include "upmix/stage.hpp"

namespace n60 {
namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr uint32_t kMaxLanes = N60_GRAPH_MAX_CHANNELS;
constexpr uint32_t kBassFixed = 9;     // BASS_MGMT: globals plus subwoofer 0 (its lane, gain, polarity, section count)
constexpr uint32_t kBassMaxSubs = 8;
constexpr uint32_t kBassMaxEq = 8;
constexpr uint32_t kBassPhaseHead = 4;  // ABI v61 phase-mode trailer: mode, L, Nh, Nb (then Nh + Nb taps)
constexpr uint32_t kBassPhaseBlock = 256;  // the long FIR engine's latency (conv::kBlock)

size_t up(size_t v) { return (v + 15) & ~size_t(15); }
double db2lin(double db) { return std::pow(10.0, db / 20.0); }
bool inR(double v, double lo, double hi) { return std::isfinite(v) && v >= lo && v <= hi; }
bool isInt(float v) { return std::isfinite(v) && v == std::floor(v); }

struct Ramp {
    float cur, target, step;
    uint32_t remaining;
};
void rampInit(Ramp &r, float v) {
    r.cur = r.target = v;
    r.step = 0.0f;
    r.remaining = 0;
}
void rampSet(Ramp &r, float t, uint32_t frames) {
    if (frames == 0) {
        rampInit(r, t);
        return;
    }
    r.target = t;
    r.remaining = frames;
    r.step = (t - r.cur) / static_cast<float>(frames);
}
// Same formula as the GAIN stage: computed from the destination so the last sample is exact.
inline float rampNext(Ramp &r) {
    if (r.remaining != 0) {
        --r.remaining;
        r.cur = std::fma(-r.step, static_cast<float>(r.remaining), r.target);  // explicit fma, as simd::rampFill
    }
    return r.cur;
}

struct Bq {
    double z1, z2;
};
inline double bqRun(const double *c, Bq &s, double x) {  // transposed direct form II
    const double y = c[0] * x + s.z1;
    s.z1 = c[1] * x - c[3] * y + s.z2;
    s.z2 = c[2] * x - c[4] * y;
    return y;
}
inline void bqFlush(Bq &s) {
    // E20 S3: denormals are flushed in hardware (platform/fpenv.hpp); only a non-finite burst needs healing.
    if (!std::isfinite(s.z1)) s.z1 = 0.0;
    if (!std::isfinite(s.z2)) s.z2 = 0.0;
}

constexpr double kButterQ = 0.70710678118654752440;

// ---- lane rules --------------------------------------------------------------------

enum class Lanes { MaskOnly, MaskOrOne, Pair, Single };

bool lanesOk(const n60_stage_desc &s, uint32_t outCh, Lanes rule) {
    const bool maskInRange = outCh >= 64 || (s.laneMask >> outCh) == 0;
    switch (rule) {
        case Lanes::MaskOnly: return s.laneMask != 0 && s.laneA == 0 && s.laneB == 0 && maskInRange;
        case Lanes::MaskOrOne:
            if (s.laneMask != 0) return s.laneA == 0 && s.laneB == 0 && maskInRange;
            return s.laneB == 0 && (s.laneA == N60_LANE_ALL || s.laneA < outCh);
        case Lanes::Pair: return s.laneMask == 0 && s.laneA < outCh && s.laneB < outCh && s.laneA != s.laneB;
        case Lanes::Single: return s.laneMask == 0 && s.laneB == 0 && s.laneA < outCh;
    }
    return false;
}

inline bool isAnalyserTap(uint32_t kind) {
    return kind == N60_STAGE_ANALYSER_TAP_EQ || kind == N60_STAGE_ANALYSER_TAP_DYN;
}

Lanes ruleOf(uint32_t kind) {
    switch (kind) {
        case N60_STAGE_BASS_MGMT:
        case N60_STAGE_PAUSE_GATE:
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_DITHER:  // ABI v52
        case N60_STAGE_UPMIX:   // ABI v60 (E14 S2)
        case N60_STAGE_ANC_CAPTURE: return Lanes::MaskOnly;
        case N60_STAGE_CROSSFEED:
        case N60_STAGE_CROSSTALK:
        case N60_STAGE_STEREO_CROSSOVER:
        case N60_STAGE_HEADPHONE: return Lanes::Pair;
        case N60_STAGE_ANC_GUARD:
        case N60_STAGE_ANC_INJECT: return Lanes::Single;
        default: return Lanes::MaskOrOne;
    }
}

// ---- parameter layouts ---------------------------------------------------------------

constexpr uint32_t kHpFixed = 11;
constexpr uint32_t kAmbMaxTrailer = 17;                // ABI v32: live peaking sections after the three bands
constexpr uint32_t kAmbMaxSec = 3 + kAmbMaxTrailer;
constexpr double kAmbMinDb = -8.0, kAmbMaxDb = 0.0;    // trailer sections cut only
constexpr double kAmbMinQ = 0.3, kAmbMaxQ = 20.0;
constexpr uint32_t kProtParamsV12 = 18;
constexpr uint32_t kProtWordParams7 = 8, kProtWordParams18 = 19;  // ABI v43 (E32 S5): the sound-fixes word is the last value
constexpr uint32_t kProtCapAttack = 1u, kProtRateFactor = 2u, kProtAutoRelease = 4u;
// ABI v46 (E33 S14): programme-dependent release. Release rate (1 / time constant) is blended between a fast and a slow time
// constant by `sustain`, a one-pole average of "the limiter is holding gain reduction" (the look-ahead window peak is over
// the ceiling) that rises with kAutoSusRiseMs and falls with kAutoSusFallMs. The two-time-constant (dual-release) form is the
// standard programme-dependent release of dynamic range processors: Giannoulis, Massberg and Reiss, "Digital Dynamic Range
// Compressor Design - A Tutorial and Analysis", JAES 60(6), 2012, section on release; Zolzer (ed.), DAFX, 2nd ed., chapter 4.
constexpr double kAutoFastMs = 30.0, kAutoSlowMs = 400.0, kAutoSusRiseMs = 150.0, kAutoSusFallMs = 1000.0;
constexpr uint32_t kGuardParams = 12 + N60_ANC_GUARD_BANDS;
constexpr uint32_t kHpRing = 512;

bool sectionOk(const float *p, double rate) {
    double c[5];
    return isInt(p[0]) && p[0] >= 0.0f && p[0] <= 7.0f &&
           designBiquad(static_cast<uint32_t>(p[0]), rate, p[1], p[2], p[3], c);
}

// BASS_MGMT parameter layout (ABI v7). Subwoofer 0 is the v6 fixed block: [2] lane, [6] gain, [7] polarity, [8] section
// count n0, then 4 per section. When more follow, the next value is the extension word w (0..15): m = w mod 8 extra
// subs, and w >= 8 selects host-weighted mode (no 1/N). Each extra sub is: lane, gain dB, polarity, section count n,
// then 4 per section. A v6 parameter list is a one-sub list in the default mode (1/N, which is 1 for one sub).
struct BassSubIdx {
    uint32_t lane, gain, pol, nEq, eq;
};
struct BassLayout {
    uint32_t subs, end, ext;  // ext: index of the extension word, 0 when absent
    uint32_t spec;            // ABI v17: index of the 4-value filter-spec trailer, 0 when absent
    uint32_t phase;           // ABI v61 (E38 S8): index of the phase-mode trailer (mode, L, Nh, Nb, taps), 0 when absent
    bool weighted;
    BassSubIdx s[kBassMaxSubs];
};
bool parseBass(const float *p, uint32_t have, BassLayout &L) {
    if (have < kBassFixed || !isInt(p[8]) || p[8] < 0.0f || p[8] > static_cast<float>(kBassMaxEq)) return false;
    L.subs = 1;
    L.ext = 0;
    L.spec = 0;
    L.phase = 0;
    L.weighted = false;
    L.s[0] = {2, 6, 7, 8, 9};
    uint32_t pos = kBassFixed + 4u * static_cast<uint32_t>(p[8]);
    if (have < pos) return false;
    if (have > pos) {
        if (!isInt(p[pos]) || p[pos] < 0.0f || p[pos] > 15.0f) return false;
        const uint32_t w = static_cast<uint32_t>(p[pos]);
        L.ext = pos++;
        L.weighted = w >= 8;
        const uint32_t m = w & 7u;
        for (uint32_t k = 0; k < m; ++k) {
            if (have < pos + 4) return false;
            const float n = p[pos + 3];
            if (!isInt(n) || n < 0.0f || n > static_cast<float>(kBassMaxEq)) return false;
            L.s[L.subs++] = {pos, pos + 1, pos + 2, pos + 3, pos + 4};
            pos += 4u + 4u * static_cast<uint32_t>(n);
            if (have < pos) return false;
        }
        if (have >= pos + 4) {  // ABI v17: filter-spec trailer (needs the extension word)
            L.spec = pos;
            pos += 4;
            if (have > pos) {  // ABI v61: phase-mode trailer (needs the filter-spec trailer)
                if (have < pos + kBassPhaseHead) return false;
                const float mode = p[pos], lat = p[pos + 1], nh = p[pos + 2], nb = p[pos + 3];
                if (!isInt(mode) || !isInt(lat) || !isInt(nh) || !isInt(nb) || mode < 0.0f || mode > 2.0f || lat < 0.0f ||
                    nh < 0.0f || nb < 0.0f) {
                    return false;
                }
                if (mode == 0.0f) {
                    if (lat != 0.0f || nh != 0.0f || nb != 0.0f) return false;
                } else if (lat > static_cast<float>(N60_BASS_PHASE_MAX_LATENCY_FRAMES) || nh < 1.0f || nb < 1.0f ||
                           nh > static_cast<float>(N60_FIR_MAX_TAPS_LONG) || nb > static_cast<float>(N60_FIR_MAX_TAPS_LONG)) {
                    return false;
                }
                L.phase = pos;
                pos += kBassPhaseHead + static_cast<uint32_t>(nh) + static_cast<uint32_t>(nb);
                if (have < pos) return false;
            }
        }
    }
    L.end = pos;
    return true;
}

uint32_t expectedParamCount(uint32_t kind, const float *p, uint32_t have) {
    switch (kind) {
        case N60_STAGE_BASS_MGMT: {
            BassLayout L;
            return parseBass(p, have, L) ? L.end : 0u;
        }
        case N60_STAGE_AMBIENT:  // ABI v32: 10, or 11 + 3 n with the section trailer (n 0..17)
            if (have == 10) return 10;
            return have >= 11 && isInt(p[10]) && p[10] >= 0.0f && p[10] <= static_cast<float>(kAmbMaxTrailer)
                       ? 11u + 3u * static_cast<uint32_t>(p[10])
                       : 0u;
        case N60_STAGE_CROSSFEED: return 1;
        case N60_STAGE_CROSSTALK: return xtc::paramCount(p, have);  // ABI v58 (E35 S2): 4 + 4 T
        case N60_STAGE_UPMIX: return have >= 4 ? have : 0u;  // ABI v60: 2 + mask lanes, checked with the mask below
        case N60_STAGE_HEADPHONE:
            return have >= kHpFixed && isInt(p[9]) && isInt(p[10]) && p[9] >= 0.0f && p[9] <= 16.0f && p[10] >= 0.0f &&
                           p[10] <= 16.0f
                       ? kHpFixed + 4u * (static_cast<uint32_t>(p[9]) + static_cast<uint32_t>(p[10]))
                       : 0u;
        case N60_STAGE_PAUSE_GATE: return 5;
        case N60_STAGE_PROTECTION:
            return have == 7 || have == kProtWordParams7 || have == kProtParamsV12 || have == kProtWordParams18 ? have : 0u;
        case N60_STAGE_STEREO_CROSSOVER: return have == 8 || have == 12 ? have : 0u;  // ABI v19: 8, or 12 with a filter-spec trailer
        case N60_STAGE_MUTE: return 1;
        case N60_STAGE_THERMAL_LIMIT: return 2;  // ABI v49: level dBFS, time constant ms
        case N60_STAGE_DITHER: return 1;         // ABI v52: bits
        case N60_STAGE_EXTERNAL: return 1;
        case N60_STAGE_FRAC_DELAY: return 2;
        case N60_STAGE_ANC_GUARD: return kGuardParams;
        case N60_STAGE_ANC_INJECT: return have == 4 ? 4u : 3u;
        case N60_STAGE_ANC_CAPTURE:
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN: return 1;
        default: return 0;
    }
}

struct ProtCfg {
    bool limiter;
    float ceilLin;
    uint32_t factor;
    bool guard;                            // the true-peak guard is on with the limiter (the factor may be 1 at high rates, E32 G10)
    uint32_t laHigh;
    uint32_t atkHigh;
    double relCoef;
    bool autoRel;                          // ABI v46: programme-dependent release (the fixed relCoef is unused)
    double relRateFast, relRateSlow;       // 1 / (time constant in oversampled samples)
    double susRise, susFall;               // sustain follower coefficients per oversampled sample
    uint32_t latency;
    // ABI v12: soft clipper (per oversampled sample, before the limiter) and gain rider (per frame).
    bool clipper;
    uint32_t curve;
    float drive, threshold, knee, comp, trimPos, trimNeg;
    bool riderCfg;  // the stage carries the v12 parameters: the rider state tracks even while it is off
    bool rider;
    float riderTarget, riderMax;
    double riderMeasCoef, riderRespCoef;  // double: float cannot hold 1 - 9e-8 (30 s at 384 kHz)
};

// The trailing sound-fixes word (ABI v43), 0 when the stage carries none.
inline float protWordValue(const float *p, uint32_t n) {
    return (n == kProtWordParams7 || n == kProtWordParams18) ? p[n - 1u] : 0.0f;
}

uint32_t osLatency(uint32_t factor) { return factor == 2 ? 32u : (factor == 4 ? 48u : 0u); }

inline float dbToLin(float db) { return std::pow(10.0f, db / 20.0f); }

// ABI v43: the true-peak factor by rate: the smallest of 1, 2, 4 with rate x factor at least 176.4 kHz.
uint32_t tpFactorForRate(double rate) { return rate >= 176399.0 ? 1u : (rate * 2.0 >= 176399.0 ? 2u : 4u); }

// n is the stage's parameter count: 7 (limiter only), 18 (ABI v12), or either plus the sound-fixes word (ABI v43: 8, 19).
ProtCfg protCfg(const float *p, double rate, uint32_t n) {
    ProtCfg c{};
    c.limiter = p[0] != 0.0f;
    const bool tp = p[5] != 0.0f;
    c.clipper = n >= kProtParamsV12 && p[7] != 0.0f;
    // The user's oversampling factor applies whenever it is above 1, as in the kernel: with the limiter and the clipper
    // both off the stage is a pure half-band round trip (E6 S12f, ABI v27), and a factor of 1 with both off is a bypass.
    const bool hasWord = n == kProtWordParams7 || n == kProtWordParams18;
    const uint32_t word = hasWord ? static_cast<uint32_t>(p[n - 1u]) : 0u;
    c.factor = (c.limiter && tp) ? ((word & kProtRateFactor) != 0u ? tpFactorForRate(rate) : 4u) : static_cast<uint32_t>(p[6]);
    c.guard = c.limiter && tp;
    const double highRate = rate * static_cast<double>(c.factor);
    c.ceilLin = std::pow(10.0f, p[1] / 20.0f);
    c.laHigh = c.limiter ? n60::framesFor(static_cast<double>(p[4]) * 0.001, highRate) : 0u;
    c.atkHigh = c.limiter ? static_cast<uint32_t>(std::fmax(1.0, std::ceil(static_cast<double>(p[2]) * 0.001 * highRate))) : 1u;
    c.relCoef = c.limiter ? std::exp(-1.0 / std::fmax(1.0, static_cast<double>(p[3]) * 0.001 * highRate)) : 0.0;
    // ABI v43 (flag e32.dynamics-sound): the attack ramp cannot be longer than the look-ahead, or the gain is still moving when
    // the peak arrives and the safety clamp does the limiting. Zero look-ahead is an instant attack.
    if (c.limiter && (word & kProtCapAttack) != 0u) c.atkHigh = std::min(c.atkHigh, std::max(1u, c.laHigh));
    if (c.limiter && (word & kProtAutoRelease) != 0u) {
        c.autoRel = true;
        c.relRateFast = 1.0 / (kAutoFastMs * 0.001 * highRate);
        c.relRateSlow = 1.0 / (kAutoSlowMs * 0.001 * highRate);
        c.susRise = 1.0 - std::exp(-1.0 / (kAutoSusRiseMs * 0.001 * highRate));
        c.susFall = 1.0 - std::exp(-1.0 / (kAutoSusFallMs * 0.001 * highRate));
    }
    const uint32_t laFrames = c.laHigh == 0 ? 0u : (c.laHigh + c.factor - 1u) / c.factor;
    c.latency = osLatency(c.factor) + laFrames;
    if (c.clipper) {
        c.drive = dbToLin(p[8]);
        c.threshold = dbToLin(p[9]);
        c.knee = p[10];
        c.curve = static_cast<uint32_t>(p[11]);
        c.comp = p[12] != 0.0f ? 1.0f / c.drive : 1.0f;
        c.trimPos = dbToLin(p[13]);
        c.trimNeg = dbToLin(-p[13]);
    }
    if (n >= kProtParamsV12) {
        c.riderCfg = true;
        c.rider = p[14] != 0.0f;
        c.riderTarget = p[15];
        c.riderMax = p[16];
        const float seconds = p[17] == 0.0f ? 3.0f : (p[17] == 2.0f ? 30.0f : 10.0f);
        c.riderMeasCoef = std::exp(-1.0 / std::fmax(1.0, static_cast<double>(rate)));
        c.riderRespCoef = std::exp(-1.0 / std::fmax(1.0, static_cast<double>(seconds) * static_cast<double>(rate)));
    }
    return c;
}

// ---- state layouts ------------------------------------------------------------------

struct AmbLane {
    Ramp g;
    float seen;
    float pad;
    Bq z[kAmbMaxSec];
    Bq zN[kAmbMaxSec];  // incoming section during a coefficient crossfade
};
struct AmbShared {
    double coef[kAmbMaxSec][5];
    double coefN[kAmbMaxSec][5];
    float seen[kAmbMaxSec][3];  // Hz, dB, Q the current design was made from (or is fading to)
    uint32_t xf[kAmbMaxSec];    // frames left in a section's coefficient crossfade
    uint32_t n;                 // sections in use: 3 + trailer count
    uint32_t pad;
};
struct CfShared {
    Ramp a;
    float seen;
};
// HEADPHONE (E13 S3): headroom, crossfeed amount, angle, radius, low-pass, gains and every section's type / Hz / dB / Q are
// live. Sections are indexed 0..nA-1 (A) then nA..nA+nB-1 (B). A changed section crossfades old and new coefficients over
// the ramp window; a changed angle or radius crossfades between the old and new ring tap; the low-pass coefficient ramps.
struct HpShared {
    Ramp mix, gA, gB, hr;
    float seenMix, seenGA, seenGB, seenHr;
    float seenAngle, seenRadius, seenLp, pad0;
    float polA, polB;
    uint32_t delay, delayN, delayLeft, nA, nB, wp;
    double alpha, alphaTarget, alphaStep, lowA, lowB, dlowA, dlowB;
    uint32_t alphaLeft, pad1;
    float ringA[kHpRing], ringB[kHpRing];
    Bq z[32], zN[32];
    float seenSec[32][4];
    uint32_t xf[32];
    double coef[32][5], coefN[32][5];
};
struct GateShared {
    double env, gain;
    uint32_t open, below, holdFrames;
    // ABI v70 readback: the gain at the end of the last block (linear, float bits) and whether the gate was open then.
    std::atomic<uint32_t> gainBits, openNow;
    double thr, hystLin, atk, rel, cOut, cIn;
};
constexpr uint32_t kBassSplitSec = N60_XOVER_MAX_SECTIONS;
struct BassLane {
    Bq hp[kBassSplitSec], lp[kBassSplitSec];
    Bq nhp[kBassSplitSec], nlp[kBassSplitSec];  // incoming crossover during a coefficient crossfade
};
// One subwoofer output of BASS_MGMT (ABI v7): own gain, polarity and EQ sections, all live.
struct BassSub {
    Ramp g, pol;                        // gain and polarity (+1 / -1) ramps: a flip passes through zero
    float seenG, seenPol;
    float seenEq[kBassMaxEq][3];        // last acted-on Hz, dB, Q of each section
    double eq[kBassMaxEq][5], eqN[kBassMaxEq][5];  // live and incoming coefficients
    Bq z[kBassMaxEq], zN[kBassMaxEq];
    uint32_t xf[kBassMaxEq];            // frames left in a section's coefficient crossfade
    uint32_t lane, nEq, gainIdx, polIdx, eqIdx;
};
struct BassShared {
    double hp[kBassSplitSec][5], lp[kBassSplitSec][5], lfe[5];  // split sections (default: LR4 = two identical Butterworth biquads)
    Bq lfe1, lfe2;
    double hpN[kBassSplitSec][5], lpN[kBassSplitSec][5], lfeN[5];  // incoming coefficients during a crossfade
    n60_xover_prototype hpProto, lpProto;  // ABI v17 filter spec (general == 1)
    uint32_t nHp, nLp, general, phaseMode;  // phaseMode: ABI v61 N60_BASS_PHASE_* (0 when there is no trailer)
    Bq lfe1n, lfe2n;
    uint32_t xfX, xfLfe;             // frames left in the crossover and LFE low-pass crossfades
    Ramp redirect, lfeG;
    float seenX, seenR, seenLfeHz, seenLfeG;
    uint32_t nSubs, clearLfe;
    double norm;  // 1/N in the default mode, 1 when host-weighted
    int32_t lfeLane;
    BassSub sub[kBassMaxSubs];
};
// ABI v61 (E38 S8): phase-mode state, after BassShared in the stage-shared block when the mode is LINEAR or COMPENSATED.
// The shared block is then [BassShared][BassPhase][conv shared H][conv shared B][conv lane B][rings], each 16-aligned;
// the per-lane block is [BassLane][conv lane H]. Every ring is `delay` floats and they share one position and fill count.
struct BassPhase {
    uint32_t latency, delay, nH, nB;   // L, 256 + L, tap counts
    uint32_t pos, fill, epoch, rings;  // ring position, frames written since the last reset (saturating), history epoch, count
    int32_t lfeRing;                   // ring of the LFE lane, -1 when there is none
    uint32_t pad;
    uint64_t offH, offB, offBLane, offRings, laneOff;  // byte offsets in the shared block; laneOff in the per-lane block
    uint8_t ringLane[kMaxLanes];       // lane of each ring
};
// ABI v61 (E38 S8): the phase-mode trailer of a validated parameter list, and the lanes the stage delays (the LFE input
// first, when there is an LFE lane, then every lane below outCh outside the mask that is neither a sub nor the LFE).
struct BassPhaseSpec {
    uint32_t mode, latency, nH, nB;
    const float *tapsH, *tapsB;
};
BassPhaseSpec bassPhaseSpec(const float *p, const BassLayout &L) {
    BassPhaseSpec ps{0, 0, 0, 0, nullptr, nullptr};
    if (L.phase == 0 || p[L.phase] == 0.0f) return ps;
    ps.mode = static_cast<uint32_t>(p[L.phase]);
    ps.latency = static_cast<uint32_t>(p[L.phase + 1]);
    ps.nH = static_cast<uint32_t>(p[L.phase + 2]);
    ps.nB = static_cast<uint32_t>(p[L.phase + 3]);
    ps.tapsH = p + L.phase + kBassPhaseHead;
    ps.tapsB = ps.tapsH + ps.nH;
    return ps;
}
uint32_t bassRingLanes(const float *p, const BassLayout &L, uint64_t mask, uint32_t outCh, uint8_t *lanes, int32_t *lfeRing) {
    uint64_t subs = 0;
    for (uint32_t q = 0; q < L.subs; ++q) subs |= uint64_t{1} << static_cast<uint32_t>(p[L.s[q].lane]);
    uint32_t n = 0;
    *lfeRing = -1;
    const int32_t lfe = static_cast<int32_t>(p[3]);
    if (lfe >= 0) {
        *lfeRing = 0;
        lanes[n++] = static_cast<uint8_t>(lfe);
    }
    for (uint32_t l = 0; l < outCh && l < kMaxLanes; ++l) {
        if (((mask | subs) >> l) & 1u) continue;
        if (static_cast<int32_t>(l) == lfe) continue;
        lanes[n++] = static_cast<uint8_t>(l);
    }
    return n;
}
// Shared and per-lane bytes of a phase mode beyond the mode-0 state (0 for mode 0), and the offsets in BassPhase.
void bassPhaseSizes(const BassPhaseSpec &ps, uint32_t rings, size_t &laneExtra, size_t &sharedExtra, BassPhase *out) {
    laneExtra = sharedExtra = 0;
    if (ps.mode == 0) return;
    size_t off = up(sizeof(BassShared)) + up(sizeof(BassPhase));
    const size_t offH = off;
    off += up(conv::sharedBytes(ps.tapsH, ps.nH));
    const size_t offB = off;
    off += up(conv::sharedBytes(ps.tapsB, ps.nB));
    const size_t offBLane = off;
    off += up(conv::laneBytes(ps.tapsB, ps.nB));
    const size_t offRings = off;
    off += up(static_cast<size_t>(rings) * (kBassPhaseBlock + ps.latency) * sizeof(float));
    sharedExtra = off - up(sizeof(BassShared));
    laneExtra = up(conv::laneBytes(ps.tapsH, ps.nH));
    if (out != nullptr) {
        out->offH = offH;
        out->offB = offB;
        out->offBLane = offBLane;
        out->offRings = offRings;
        out->laneOff = up(sizeof(BassLane));
    }
}

// Fractional delay (ABI v11): the kernel's causal Thiran all-pass (core/src/program/fractional_delay.cpp), designed in double.
constexpr uint32_t kFdCapacity = 8192;
struct FdLane {
    uint32_t wp, order, intFrames, pad;
    float den[4];
    float inH[3], outH[3];
    float ring[kFdCapacity];
};
void fdDesign(double total, FdLane &d) {
    d.order = 0;
    d.den[0] = 1.0f;
    const double fl = std::floor(total);
    const double fr = total - fl;
    if (fr < 1.0e-6 || (1.0 - fr) < 1.0e-6) {
        d.intFrames = static_cast<uint32_t>(std::llround(total));
        return;
    }
    const uint32_t floorFrames = static_cast<uint32_t>(fl);
    const uint32_t order = floorFrames >= 2u ? 3u : floorFrames + 1u;
    const uint32_t designedInt = floorFrames - (order - 1u);
    d.intFrames = floorFrames;  // plain integer delay if the design below is rejected
    const double want = static_cast<double>(order - 1u) + fr;
    static const double binom[4][4] = {{1, 0, 0, 0}, {1, 1, 0, 0}, {1, 2, 1, 0}, {1, 3, 3, 1}};
    float den[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    for (uint32_t k = 1; k <= order; ++k) {
        double prod = 1.0;
        for (uint32_t n = 0; n <= order; ++n) {
            prod *= (want - order + n) / (want - order + k + n);
        }
        const double c = ((k & 1u) ? -1.0 : 1.0) * binom[order][k] * prod;
        if (!std::isfinite(c) || std::fabs(c) >= 1.0) return;  // unreachable for validated ranges: stay a plain integer delay
        den[k] = static_cast<float>(c);
    }
    d.order = order;
    d.intFrames = designedInt;
    for (uint32_t k = 0; k <= order; ++k) d.den[k] = den[k];
}
struct MuteLane {
    Ramp g;
    float seen;
};
// ABI v49 (E8 S13): the long-term power limit. `ms` is the one-pole mean square of the lane's input; `thr` is the level
// as an amplitude, smoothed over 5 ms so a live level edit never steps the gain.
struct ThermalLane {
    double ms;
    double thr;
    std::atomic<uint32_t> grNowBits;  // gain reduction (dB, >= 0) at the end of the last block; read by the control thread
    std::atomic<uint32_t> grMaxBits;  // deepest reduction since the previous read; reset by the read
};
// ABI v52 (E17 S4): output dither. One xoshiro128+ per lane (Blackman and Vigna, 2018, public domain).
struct DitherLane {
    uint32_t s[4];
};
inline uint32_t ditherSplit(uint32_t &x) {  // splitmix32
    uint32_t z = (x += 0x9E3779B9u);
    z = (z ^ (z >> 16)) * 0x85EBCA6Bu;
    z = (z ^ (z >> 13)) * 0xC2B2AE35u;
    return z ^ (z >> 16);
}
inline void ditherSeed(DitherLane &d, uint32_t stageId, uint32_t lane) {
    uint32_t x = stageId * 0x01000193u ^ (lane + 1u) * 0x9E3779B1u ^ 0x51ED270Bu;
    for (uint32_t &w : d.s) w = ditherSplit(x);
    if ((d.s[0] | d.s[1] | d.s[2] | d.s[3]) == 0u) d.s[0] = 1u;
}
inline uint32_t ditherNext(DitherLane &d) {  // xoshiro128+
    const uint32_t result = d.s[0] + d.s[3];
    const uint32_t t = d.s[1] << 9;
    d.s[2] ^= d.s[0];
    d.s[3] ^= d.s[1];
    d.s[1] ^= d.s[2];
    d.s[0] ^= d.s[3];
    d.s[2] ^= t;
    d.s[3] = (d.s[3] << 11) | (d.s[3] >> 21);
    return result;
}

struct InjectShared {
    Ramp g;
    Ramp hold;        // 10 ms mute ramp driven by rebuilds (E6 S6): 1 = passing, 0 = held
    float seen;
    float seenRev;    // last re-arm revision acted on (params[3])
    float holdWant;   // target the hold ramp was last aimed at
    uint32_t authorised;
    uint32_t held;    // set by a rebuild; cleared only by a change of the re-arm revision
};
struct CapShared {
    std::atomic<uint64_t> written;  // frames fully published
    std::atomic<uint64_t> claimed;  // frames the writer has started overwriting (seqlock)
};
struct Hb {
    float s[130];  // history stored twice (at i and i+65) so a read window never wraps
    uint32_t w;
};
struct ProtLane {
    Hb up1, up2, dn2, dn1;
    std::atomic<uint32_t> inTpBits;   // ABI v8: peak at the oversampled limiter input, since the last read
    std::atomic<uint32_t> outTpBits;  // and at its output
    std::atomic<uint32_t> grMaxBits;  // deepest limiter reduction (dB) since the last read (the same on every lane)
    std::atomic<uint32_t> grNowBits;  // reduction at the end of the last block
    // ABI v68, since the last read (every lane keeps its own, so reading one lane leaves the others whole):
    std::atomic<uint32_t> preTpBits;         // peak at the limiter input with the rider's attenuation taken out
    std::atomic<uint32_t> riderMaxBits;      // most the rider took (dB)
    float held[5];                           // E38 S50 (G196), realtime thread only: this block's readings while a rebuild runs (ProtShared::hold)
    // followed by float ring[laHigh + 2]
};
enum : uint32_t { kProtInTp, kProtOutTp, kProtGrMax, kProtPreTp, kProtRiderMax, kProtReadings };
inline std::atomic<uint32_t> &protReading(ProtLane &p, uint32_t which) {
    switch (which) {
        case kProtInTp: return p.inTpBits;
        case kProtOutTp: return p.outTpBits;
        case kProtGrMax: return p.grMaxBits;
        case kProtPreTp: return p.preTpBits;
        default: return p.riderMaxBits;
    }
}
struct ProtShared {
    uint64_t seq;
    double gain;
    uint32_t ph2, ph1, head, count, cap, cfgValid;
    double sustain;                          // ABI v46: auto-release sustain, 0 (a single peak) .. 1 (held limiting)
    std::atomic<uint32_t> effRelBits;        // ABI v46: effective release time (ms, float bits) at the end of the last block; 0 when off
    double riderSustained, riderAtten;       // ABI v12: sustained limiter reduction and rider attenuation (dB)
    double sustainedRead;                    // ABI v68, readback only: the sustained reduction (dB), also followed on a stage without the v12 parameters
    // Readback only (E38 S47, G184): the limiter as it would run without the rider, followed while the rider holds anything.
    uint32_t preOn, preHoldLeft;             // 1 while followed; frames left in the current hold window
    double preGain, preSustain, preSustained;  // its gain, auto-release sustain and sustained reduction (dB)
    float preWindow, preHold[2];             // the last frame's window peak; clipped peaks of this and the previous hold window
    float seenCeil, seenAtk, seenRel, seenWord;  // protCfg inputs the cached cfg was derived from
    std::atomic<uint32_t> guardActive;       // ABI v8: 1 when the limiter runs with oversampling or the true-peak guard is on (E32 G10: also at factor 1)
    std::atomic<uint32_t> riderNowBits;      // ABI v68: rider attenuation (dB, float bits) at the end of the last block
    std::atomic<uint32_t> sustainedNowBits;  // ABI v68: sustained limiter reduction (dB, float bits) at the end of the last block
    std::atomic<uint32_t> sustainedPreBits;  // ABI v68: the same with the rider's needed share added
    std::atomic<uint32_t> clamps;            // ABI v43: safety-clamp events since the last read (relaxed; read and reset by the control thread)
    HeldCount events;                         // E38 S49/S50 (G192, G196), realtime thread only: the same events across a rebuild
    uint32_t hold;                            // 1 while a rebuild runs: readings wait for commitProtectionReadings
    ProtCfg cfg;                              // cached: pow/exp are not redone every block
    // followed by float val[cap]; uint64_t idx[cap]
};

inline void protCountClamp(ProtShared &sh) {
    if (sh.hold == 0) sh.clamps.fetch_add(1u, std::memory_order_relaxed);
    ++sh.events.all;
}
inline void protRaise(const ProtShared &sh, ProtLane &p, uint32_t which, float v) {
    if (sh.hold != 0) p.held[which] = std::fmax(p.held[which], v);
    else atomicMaxFloat(protReading(p, which), v);
}

constexpr uint32_t kXoSections = 4;
struct XoLane {  // a pair stage has one state slot: the mains high-pass sections of both lanes
    Bq hp[2][kXoSections];
};
struct XoShared {
    double hp[kXoSections][5];
    double lp[kXoSections][5];
    double ap[5];
    Bq lpState[kXoSections];
    Bq apState;
    uint32_t nHp, nLp, mode;
    uint32_t align, invert;
    float gain, pad;
};

struct GuardBand {
    double b0, b2, a1, a2, z1, z2;
};
struct GuardState {
    uint32_t hasBaseline, growthBlocks, errBlocks, blockFrames, decimation, rampFrames;
    int32_t errLane, refLane;
    float ceiling, seenRev;
    double growthRatio, refAllow, errRatio, floorLin;
    double baseline[N60_ANC_GUARD_BANDS];
    GuardBand bands[N60_ANC_GUARD_BANDS];
    uint32_t blockPos, blocksSeen, decPos, bandCount, growthRun, errRun, rampRemaining, pad;
    double outSum, refSum, outHist[2], refHist[2], decSum;
    double bandSum[N60_ANC_GUARD_BANDS];
    uint64_t framesSinceArm;
    float gain, rampStart, gainTarget, pad2;
    std::atomic<uint32_t> trip, muted;
    std::atomic<uint64_t> tripFrame, processed, tripCount;
};

double fromDb10(double db) { return std::pow(10.0, db / 10.0); }

// E32 S4 (R12): the limiter's ring and window deque hold a power-of-two count (at least laHigh + 2), so every wrap is a mask
// rather than a 64-bit modulo per high-rate sample. Only the capacity differs; the delayed samples and the window are the same.
uint32_t protCapFor(uint32_t laHigh) {
    uint32_t cap = 4u;
    while (cap < laHigh + 2u) cap <<= 1;
    return cap;
}
size_t protRingBytes(const ProtCfg &c) { return up(size_t(protCapFor(c.laHigh)) * sizeof(float)); }
size_t protSharedBytes(const ProtCfg &c) {
    const size_t cap = protCapFor(c.laHigh);
    return up(sizeof(ProtShared) + cap * sizeof(float)) + up(cap * sizeof(uint64_t));
}
inline float *protVal(ProtShared *s) { return reinterpret_cast<float *>(s + 1); }
inline uint64_t *protIdx(ProtShared *s) {
    return reinterpret_cast<uint64_t *>(reinterpret_cast<uint8_t *>(s) + up(sizeof(ProtShared) + size_t(s->cap) * sizeof(float)));
}
inline float *protRing(ProtLane *l) { return reinterpret_cast<float *>(l + 1); }

}  // namespace

bool isSystemKind(uint32_t kind) N60_RT_NONBLOCKING {
    switch (kind) {
        case N60_STAGE_BASS_MGMT:
        case N60_STAGE_AMBIENT:
        case N60_STAGE_CROSSFEED:
        case N60_STAGE_CROSSTALK:
        case N60_STAGE_UPMIX:
        case N60_STAGE_HEADPHONE:
        case N60_STAGE_PAUSE_GATE:
        case N60_STAGE_ANC_GUARD:
        case N60_STAGE_ANC_INJECT:
        case N60_STAGE_PROTECTION:
        case N60_STAGE_MUTE:
        case N60_STAGE_THERMAL_LIMIT:
        case N60_STAGE_DITHER:
        case N60_STAGE_FRAC_DELAY:
        case N60_STAGE_STEREO_CROSSOVER:
        case N60_STAGE_EXTERNAL:
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_ANC_CAPTURE: return true;
        default: return false;
    }
}

// ---- validation ----------------------------------------------------------------------

namespace {

bool paramOk(uint32_t kind, uint32_t i, float v, const float *p, double rate, uint32_t outCh, uint32_t n) {
    switch (kind) {
        case N60_STAGE_BASS_MGMT:
            switch (i) {
                case 0: return inR(v, 20.0, std::min(20000.0, rate * 0.45));
                case 1: return inR(v, -24.0, 12.0);
                case 2: return isInt(v) && v >= 0.0f && v < static_cast<float>(outCh);
                case 3: return isInt(v) && v >= -1.0f && v < static_cast<float>(outCh);
                case 4: return inR(v, 20.0, std::min(500.0, rate * 0.45));
                case 5: return inR(v, -24.0, 24.0);
                case 6: return inR(v, -60.0, 24.0);
                case 7: return v == 0.0f || v == 1.0f;
                case 8: return true;  // checked by expectedParamCount
                default: return true;  // extra subs and sections: checked by parseBass and the full validation
            }
        case N60_STAGE_AMBIENT: {
            if (i == 0) return inR(v, -60.0, 24.0);
            if (i == 10) return isInt(v) && v >= 0.0f && v <= static_cast<float>(kAmbMaxTrailer);
            // A band or trailer section field: the section as it would be with this value must design.
            const uint32_t sec = i <= 9 ? (i - 1) / 3 : 3 + (i - 11) / 3;
            const uint32_t base = i <= 9 ? 1 + 3 * sec : 11 + 3 * (sec - 3);
            double t[3];
            for (uint32_t f = 0; f < 3; ++f) t[f] = base + f == i ? static_cast<double>(v) : static_cast<double>(p[base + f]);
            double c[5];
            if (!designBiquad(i <= 9 ? (sec == 0 ? 1u : (sec == 2 ? 2u : 0u)) : 0u, rate, t[0], t[1], t[2], c)) return false;
            if (i >= 11) return inR(t[0], 20.0, rate * 0.45) && inR(t[1], kAmbMinDb, kAmbMaxDb) && inR(t[2], kAmbMinQ, kAmbMaxQ);
            return true;
        }
        case N60_STAGE_CROSSFEED: return inR(v, 0.0, 0.5);
        case N60_STAGE_CROSSTALK: return xtc::paramOk(i, v, p);
        case N60_STAGE_UPMIX: return upmixstage::paramOk(i, v);
        case N60_STAGE_HEADPHONE:
            switch (i) {
                case 0: return inR(v, -30.0, 0.0);
                case 1: return inR(v, 0.0, 1.0);
                case 2: return inR(v, 15.0, 90.0);
                case 3: return inR(v, 0.06, 0.12);
                case 4: return inR(v, 200.0, 2000.0);
                case 5:
                case 6: return inR(v, -24.0, 24.0);
                case 7:
                case 8: return v == 0.0f || v == 1.0f;
                default: return true;
            }
        case N60_STAGE_PAUSE_GATE:
            switch (i) {
                case 0: return inR(v, -120.0, -20.0);
                case 1: return inR(v, 0.0, 24.0);
                case 2: return inR(v, 0.0, 5000.0);
                case 3: return inR(v, 0.05, 1000.0);
                default: return inR(v, 0.05, 5000.0);
            }
        case N60_STAGE_PROTECTION:
            switch (i) {
                case 0:
                case 5: return v == 0.0f || v == 1.0f;
                case 1: return inR(v, -20.0, 0.0);
                case 2: return inR(v, 0.1, 50.0);
                case 3: return inR(v, 5.0, 500.0);
                case 4: return inR(v, 0.0, 20.0);
                case 6: return v == 1.0f || v == 2.0f || v == 4.0f;
                case 7:
                    if (n == kProtWordParams7) return isInt(v) && v >= 0.0f && v <= 7.0f;
                    return v == 0.0f || v == 1.0f;
                case 12:
                case 14: return v == 0.0f || v == 1.0f;
                case 8: return inR(v, 0.0, 12.0);
                case 9: return inR(v, -6.0, 0.0);
                case 10: return inR(v, 0.0, 1.0);
                case 11: return v == 0.0f || v == 1.0f || v == 2.0f || v == 3.0f;
                case 13: return inR(v, -3.0, 3.0);
                case 15: return inR(v, 0.5, 6.0);
                case 16: return inR(v, 3.0, 12.0);
                case 18: return isInt(v) && v >= 0.0f && v <= 7.0f;  // ABI v43: the sound-fixes word (v46: bit 2 is auto release)
                default: return v == 0.0f || v == 1.0f || v == 2.0f;  // 17: rider speed
            }
        case N60_STAGE_STEREO_CROSSOVER:
            switch (i) {
                case 0:
                case 6: return v > 0.0f && static_cast<double>(v) < rate * 0.5;
                case 1:
                case 4:
                case 5: return v == 0.0f || v == 1.0f;
                case 2: return v == 0.0f || v == 1.0f || v == 2.0f;
                case 3: return v >= 0.0f;
                case 7: return v > 0.0f;  // alignment Q
                default: return isInt(v) && v >= 0.0f && v <= 8.0f;  // 8..11: trailer family / order (checked as a pair below)
            }
        case N60_STAGE_MUTE: return v == 0.0f || v == 1.0f;
        case N60_STAGE_THERMAL_LIMIT: return i == 0 ? inR(v, -60.0, 0.0) : inR(v, 100.0, 30000.0);
        case N60_STAGE_DITHER: return isInt(v) && v >= 8.0f && v <= 24.0f;
        case N60_STAGE_EXTERNAL: return v == 0.0f || v == 1.0f;
        case N60_STAGE_FRAC_DELAY: return i == 0 ? (isInt(v) && v >= 0.0f && v <= static_cast<float>(kFdCapacity - 2u)) : inR(v, 0.0, 1.0);
        case N60_STAGE_ANC_GUARD:
            switch (i) {
                case 0:
                case 1: return isInt(v) && v >= -1.0f && v < static_cast<float>(outCh);
                case 2: return inR(v, 0.5, 40.0);
                case 3:
                case 6: return isInt(v) && v >= 1.0f && v <= 10.0f;
                case 4: return inR(v, 0.0, 20.0);
                case 5: return inR(v, 0.5, 40.0);
                case 7: return v > 0.0f && v <= 1.0f && std::isfinite(v);
                case 8: return inR(v, -160.0, 0.0);
                case 9: return inR(v, 0.001, 0.1);
                case 10: return v == 0.0f || v == 1.0f;
                case 11: return isInt(v) && v >= 0.0f && v <= 16777216.0f;
                default: return p[10] == 0.0f || inR(v, -200.0, 0.0);
            }
        case N60_STAGE_ANC_INJECT:
            switch (i) {
                case 0: return isInt(v) && v >= 0.0f && v < static_cast<float>(outCh);
                case 1: return v == 0.0f || v == 1.0f;
                case 3: return isInt(v) && v >= 0.0f && v <= 16777216.0f;
                default: return inR(v, -96.0, 0.0);
            }
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_ANC_CAPTURE: return v == 0.0f || v == 1.0f;
        default: return false;
    }
}

}  // namespace

n60_status validateSystemStage(const n60_stage_desc &s, double rate, uint32_t outCh) {
    if (!lanesOk(s, outCh, ruleOf(s.kind))) return N60_STATUS_BAD_ARGUMENT;
    if (s.kind == N60_STAGE_ANC_CAPTURE || isAnalyserTap(s.kind)) {
        if (s.capacityFrames < 1 || s.capacityFrames > N60_GRAPH_MAX_DELAY_FRAMES) return N60_STATUS_BAD_ARGUMENT;
    } else if (s.kind == N60_STAGE_EXTERNAL) {
        if (s.capacityFrames > N60_GRAPH_MAX_DELAY_FRAMES) return N60_STATUS_BAD_ARGUMENT;
    } else if (s.capacityFrames != 0) {
        return N60_STATUS_BAD_ARGUMENT;
    }
    if (s.params == nullptr) return N60_STATUS_BAD_ARGUMENT;
    const uint32_t expect = expectedParamCount(s.kind, s.params, s.paramCount);
    if (expect == 0 || s.paramCount != expect) return N60_STATUS_BAD_ARGUMENT;
    const float *p = s.params;
    for (uint32_t i = 0; i < s.paramCount; ++i) {
        if (!paramOk(s.kind, i, p[i], p, rate, outCh, s.paramCount)) return N60_STATUS_BAD_ARGUMENT;
    }
    switch (s.kind) {
        case N60_STAGE_UPMIX:  // ABI v60 (E14 S2): one role per mask lane, a valid engine layout at this rate
            if (s.paramCount != upmixstage::paramCount(s.laneMask) || !upmixstage::stageOk(p, s.laneMask, rate)) return N60_STATUS_BAD_ARGUMENT;
            break;
        case N60_STAGE_STEREO_CROSSOVER:
            if (s.paramCount == 12) {  // ABI v19 filter-spec trailer: HP family, order, LP family, order
                for (uint32_t k = 8; k < 12; k += 2) {
                    n60_xover_prototype pr;
                    if (p[k] > 2.0f || n60_xover_prototype_design(static_cast<uint32_t>(p[k]), static_cast<uint32_t>(p[k + 1]), &pr) != N60_XOVER_OK) {
                        return N60_STATUS_BAD_ARGUMENT;
                    }
                    n60_xover_cascade c;  // the corner must also realise at this rate
                    if (n60_xover_realise(&pr, k == 8, static_cast<double>(p[0]), rate, &c) != N60_XOVER_OK) {
                        return N60_STATUS_BAD_ARGUMENT;
                    }
                }
            }
            break;
        case N60_STAGE_BASS_MGMT: {
            BassLayout L;
            if (!parseBass(p, s.paramCount, L)) return N60_STATUS_BAD_ARGUMENT;
            uint64_t seen = 0;
            for (uint32_t q = 0; q < L.subs; ++q) {
                const BassSubIdx &x = L.s[q];
                if (!isInt(p[x.lane]) || p[x.lane] < 0.0f || p[x.lane] >= static_cast<float>(outCh)) return N60_STATUS_BAD_ARGUMENT;
                const uint32_t sub = static_cast<uint32_t>(p[x.lane]);
                if (((s.laneMask >> sub) & 1u) != 0 || ((seen >> sub) & 1u) != 0) return N60_STATUS_BAD_ARGUMENT;
                seen |= uint64_t(1) << sub;
                if (!inR(p[x.gain], -60.0, 24.0) || (p[x.pol] != 0.0f && p[x.pol] != 1.0f)) return N60_STATUS_BAD_ARGUMENT;
                for (uint32_t k = 0; k < static_cast<uint32_t>(p[x.nEq]); ++k) {
                    if (!sectionOk(p + x.eq + 4 * k, rate)) return N60_STATUS_BAD_ARGUMENT;
                }
            }
            if (p[3] >= 0.0f) {
                const uint32_t lfe = static_cast<uint32_t>(p[3]);
                if (((s.laneMask >> lfe) & 1u) != 0) return N60_STATUS_BAD_ARGUMENT;
            }
            if (L.spec != 0) {  // filter-spec trailer: HP family, order, LP family, order (no OFF)
                for (uint32_t k = 0; k < 4; k += 2) {
                    const float fam = p[L.spec + k], ord = p[L.spec + k + 1];
                    n60_xover_prototype pr;
                    if (!isInt(fam) || !isInt(ord) || fam < 0.0f || fam > 2.0f || ord < 1.0f ||
                        n60_xover_prototype_design(static_cast<uint32_t>(fam), static_cast<uint32_t>(ord), &pr) != N60_XOVER_OK) {
                        return N60_STATUS_BAD_ARGUMENT;
                    }
                }
            }
            if (L.phase != 0) {  // ABI v61: phase-mode taps are finite (counts and ranges: parseBass)
                const BassPhaseSpec ps = bassPhaseSpec(p, L);
                for (uint32_t k = 0; k < ps.nH + ps.nB; ++k) {
                    if (!std::isfinite(ps.tapsH[k])) return N60_STATUS_BAD_ARGUMENT;
                }
            }
            break;
        }
        case N60_STAGE_AMBIENT:
            for (uint32_t k = 0; k < 3; ++k) {
                double c[5];
                if (!designBiquad(0, rate, p[1 + 3 * k], p[2 + 3 * k], p[3 + 3 * k], c)) return N60_STATUS_BAD_ARGUMENT;
            }
            break;  // trailer sections: paramOk (range) and the full-parameter loop above
        case N60_STAGE_HEADPHONE: {
            const uint32_t n = static_cast<uint32_t>(p[9]) + static_cast<uint32_t>(p[10]);
            for (uint32_t k = 0; k < n; ++k) {
                if (!sectionOk(p + kHpFixed + 4 * k, rate)) return N60_STATUS_BAD_ARGUMENT;
            }
            break;
        }
        case N60_STAGE_ANC_GUARD: {
            const uint32_t src = s.laneA;
            if ((p[0] >= 0.0f && static_cast<uint32_t>(p[0]) == src) || (p[1] >= 0.0f && static_cast<uint32_t>(p[1]) == src)) {
                return N60_STATUS_BAD_ARGUMENT;
            }
            if (rate < 8000.0) return N60_STATUS_BAD_ARGUMENT;
            break;
        }
        case N60_STAGE_ANC_INJECT:
            if (static_cast<uint32_t>(p[0]) == s.laneA) return N60_STATUS_BAD_ARGUMENT;
            break;
        case N60_STAGE_PROTECTION: {
            const ProtCfg c = protCfg(p, rate, s.paramCount);
            if (c.laHigh > 65536u) return N60_STATUS_BAD_ARGUMENT;
            break;
        }
        default: break;
    }
    return N60_STATUS_OK;
}

void systemSizes(const n60_stage_desc &s, double rate, uint32_t outCh, size_t &perLane, size_t &shared) {
    perLane = 0;
    shared = 0;
    switch (s.kind) {
        case N60_STAGE_AMBIENT: perLane = up(sizeof(AmbLane)); shared = up(sizeof(AmbShared)); break;
        case N60_STAGE_CROSSFEED: shared = up(sizeof(CfShared)); break;
        case N60_STAGE_CROSSTALK: shared = up(xtc::sharedBytes(s.params)); break;
        case N60_STAGE_UPMIX: shared = up(upmixstage::sharedBytes(s.params, s.laneMask, rate)); break;
        case N60_STAGE_HEADPHONE: shared = up(sizeof(HpShared)); break;
        case N60_STAGE_PAUSE_GATE: shared = up(sizeof(GateShared)); break;
        case N60_STAGE_BASS_MGMT: {
            perLane = up(sizeof(BassLane));
            shared = up(sizeof(BassShared));
            BassLayout L;
            if (s.params == nullptr || !parseBass(s.params, s.paramCount, L)) break;
            const BassPhaseSpec ps = bassPhaseSpec(s.params, L);
            uint8_t lanes[kMaxLanes];
            int32_t lfeRing = -1;
            const uint32_t rings = ps.mode != 0 ? bassRingLanes(s.params, L, s.laneMask, outCh, lanes, &lfeRing) : 0u;
            size_t laneExtra = 0, sharedExtra = 0;
            bassPhaseSizes(ps, rings, laneExtra, sharedExtra, nullptr);
            perLane += laneExtra;
            shared += sharedExtra;
            break;
        }
        case N60_STAGE_MUTE: perLane = up(sizeof(MuteLane)); break;
        case N60_STAGE_THERMAL_LIMIT: perLane = up(sizeof(ThermalLane)); break;
        case N60_STAGE_DITHER: perLane = up(sizeof(DitherLane)); break;
        case N60_STAGE_FRAC_DELAY: perLane = up(sizeof(FdLane)); break;
        case N60_STAGE_STEREO_CROSSOVER: perLane = up(sizeof(XoLane)); shared = up(sizeof(XoShared)); break;
        case N60_STAGE_ANC_INJECT: shared = up(sizeof(InjectShared)); break;
        case N60_STAGE_ANC_GUARD: shared = up(sizeof(GuardState)); break;
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_ANC_CAPTURE:
            perLane = up(size_t(s.capacityFrames) * sizeof(std::atomic<uint32_t>));
            shared = up(sizeof(CapShared));
            break;
        case N60_STAGE_PROTECTION: {
            const ProtCfg c = protCfg(s.params, rate, s.paramCount);
            perLane = up(sizeof(ProtLane)) + protRingBytes(c);
            shared = protSharedBytes(c);
            break;
        }
        default: break;
    }
}

// ---- initialisation ---------------------------------------------------------------------

namespace {

// Same RBJ designs as the kernel's N60CrossoverPreciseDesign (double precision, normalised by a0).
// type: 0 low-pass, 1 high-pass, 2 all-pass.
void xoDesign(uint32_t type, double rate, double hz, double q, double *c) {
    const double omega = 2.0 * kPi * hz / rate;
    const double cosine = std::cos(omega);
    const double alpha = std::sin(omega) / (2.0 * q);
    const double a0 = 1.0 + alpha;
    c[3] = (-2.0 * cosine) / a0;
    c[4] = (1.0 - alpha) / a0;
    if (type == 0) {
        c[0] = (1.0 - cosine) / (2.0 * a0);
        c[1] = 2.0 * c[0];
        c[2] = c[0];
    } else if (type == 1) {
        c[0] = (1.0 + cosine) / (2.0 * a0);
        c[1] = -2.0 * c[0];
        c[2] = c[0];
    } else {
        c[0] = (1.0 - alpha) / a0;
        c[1] = (-2.0 * cosine) / a0;
        c[2] = 1.0;
    }
}

uint32_t hpDelay(double rate, double angleDeg, double radiusM) {
    const double d = std::llround(rate * (radiusM / 343.0) * std::sin(angleDeg * kPi / 180.0));
    return static_cast<uint32_t>(std::min<double>(d, kHpRing - 1));
}

void designInto(uint32_t type, double rate, double f, double db, double q, double *out) {
    double c[5];
    if (designBiquad(type, rate, f, db, q, c)) std::memcpy(out, c, sizeof c);
}

// The mains high-pass and sub low-pass at one corner. Default (no filter-spec trailer): the v16 Butterworth biquad
// squared. General: the stored prototypes realised by the crossover library (realtime-safe).
void designBassSplit(const BassShared &s, double rate, double fc, double hp[][5], double lp[][5]) {
    if (s.general == 0) {
        designInto(4, rate, fc, 0.0, kButterQ, hp[0]);
        std::memcpy(hp[1], hp[0], sizeof hp[1]);
        designInto(3, rate, fc, 0.0, kButterQ, lp[0]);
        std::memcpy(lp[1], lp[0], sizeof lp[1]);
        return;
    }
    n60_xover_cascade c;
    if (n60_xover_realise(&s.hpProto, 1, fc, rate, &c) == N60_XOVER_OK) {
        for (uint32_t k = 0; k < c.count; ++k) std::memcpy(hp[k], &c.sections[k], sizeof hp[k]);
    }
    if (n60_xover_realise(&s.lpProto, 0, fc, rate, &c) == N60_XOVER_OK) {
        for (uint32_t k = 0; k < c.count; ++k) std::memcpy(lp[k], &c.sections[k], sizeof lp[k]);
    }
}

void guardArm(GuardState &g) {
    g.blockPos = g.blocksSeen = g.decPos = g.bandCount = g.growthRun = g.errRun = 0;
    g.outSum = g.refSum = g.decSum = 0.0;
    g.outHist[0] = g.outHist[1] = g.refHist[0] = g.refHist[1] = 0.0;
    for (double &b : g.bandSum) b = 0.0;
    for (GuardBand &b : g.bands) b.z1 = b.z2 = 0.0;
    g.framesSinceArm = 0;
    g.rampStart = g.gain;
    g.gainTarget = 1.0f;
    g.rampRemaining = g.gain == 1.0f ? 0u : g.rampFrames;
    g.muted.store(0, std::memory_order_release);
    g.trip.store(0, std::memory_order_release);
}

}  // namespace

void systemInit(SnapHeader *h, const StageRec &r) {
    float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    uint8_t *sh = sharedState(h, r);
    const uint32_t ramp = h->rampFrames;
    switch (r.kind) {
        case N60_STAGE_AMBIENT: {
            AmbShared *s = reinterpret_cast<AmbShared *>(sh);
            s->n = r.paramCount > 10 ? 3u + static_cast<uint32_t>(p[10]) : 3u;
            for (uint32_t k = 0; k < s->n; ++k) {
                const float *q = k < 3 ? p + 1 + 3 * k : p + 11 + 3 * (k - 3);
                designInto(k == 0 ? 1u : (k == 2 ? 2u : 0u), rate, q[0], q[1], q[2], s->coef[k]);
                std::memcpy(s->seen[k], q, sizeof s->seen[k]);
                s->xf[k] = 0;
            }
            for (uint32_t l = 0; l < r.laneCount; ++l) {
                AmbLane *a = reinterpret_cast<AmbLane *>(laneState(h, r, l));
                rampInit(a->g, static_cast<float>(db2lin(p[0])));
                a->seen = p[0];
            }
            break;
        }
        case N60_STAGE_CROSSFEED: {
            CfShared *s = reinterpret_cast<CfShared *>(sh);
            rampInit(s->a, p[0]);
            s->seen = p[0];
            break;
        }
        case N60_STAGE_CROSSTALK: xtc::init(h, r); break;
        case N60_STAGE_UPMIX: upmixstage::init(h, r); break;
        case N60_STAGE_HEADPHONE: {
            HpShared *s = reinterpret_cast<HpShared *>(sh);
            rampInit(s->hr, static_cast<float>(db2lin(p[0])));
            s->seenHr = p[0];
            s->seenAngle = p[2];
            s->seenRadius = p[3];
            s->seenLp = p[4];
            rampInit(s->mix, 0.5f * p[1]);
            rampInit(s->gA, static_cast<float>(db2lin(p[5])));
            rampInit(s->gB, static_cast<float>(db2lin(p[6])));
            s->seenMix = p[1];
            s->seenGA = p[5];
            s->seenGB = p[6];
            s->polA = p[7] != 0.0f ? -1.0f : 1.0f;
            s->polB = p[8] != 0.0f ? -1.0f : 1.0f;
            s->nA = static_cast<uint32_t>(p[9]);
            s->nB = static_cast<uint32_t>(p[10]);
            const double f = p[4];
            s->alpha = s->alphaTarget = 1.0 - std::exp(-2.0 * kPi * f / rate);
            s->delay = s->delayN = hpDelay(rate, p[2], p[3]);
            for (uint32_t k = 0; k < s->nA + s->nB; ++k) {
                const float *q = p + kHpFixed + 4 * k;
                designInto(static_cast<uint32_t>(q[0]), rate, q[1], q[2], q[3], s->coef[k]);
                std::memcpy(s->seenSec[k], q, sizeof s->seenSec[k]);
            }
            break;
        }
        case N60_STAGE_PAUSE_GATE: {
            GateShared *s = reinterpret_cast<GateShared *>(sh);
            s->env = 0.0;
            s->gain = 1.0;
            s->open = 1;
            s->below = 0;
            s->gainBits.store(floatToBits(1.0f), std::memory_order_relaxed);
            s->openNow.store(1u, std::memory_order_relaxed);
            s->thr = db2lin(p[0]);
            s->hystLin = db2lin(p[1]);
            s->holdFrames = static_cast<uint32_t>(std::lround(static_cast<double>(p[2]) * 0.001 * rate));
            s->atk = std::exp(-1.0 / (rate * 0.001));
            s->rel = std::exp(-1.0 / (rate * 0.010));
            s->cOut = std::exp(-1.0 / (rate * static_cast<double>(p[3]) * 0.001));
            s->cIn = std::exp(-1.0 / (rate * static_cast<double>(p[4]) * 0.001));
            break;
        }
        case N60_STAGE_BASS_MGMT: {
            BassShared *s = reinterpret_cast<BassShared *>(sh);
            BassLayout L;
            if (!parseBass(p, r.paramCount, L)) break;  // unreachable: validated at build
            s->nHp = s->nLp = 2;
            if (L.spec != 0) {
                s->general = 1;
                n60_xover_prototype_design(static_cast<uint32_t>(p[L.spec]), static_cast<uint32_t>(p[L.spec + 1]), &s->hpProto);
                n60_xover_prototype_design(static_cast<uint32_t>(p[L.spec + 2]), static_cast<uint32_t>(p[L.spec + 3]), &s->lpProto);
                s->nHp = s->hpProto.count * s->hpProto.copies;
                s->nLp = s->lpProto.count * s->lpProto.copies;
            }
            designBassSplit(*s, rate, p[0], s->hp, s->lp);
            designInto(3, rate, p[4], 0.0, kButterQ, s->lfe);
            s->nSubs = L.subs;
            s->norm = L.weighted ? 1.0 : 1.0 / static_cast<double>(L.subs);
            s->clearLfe = p[3] >= 0.0f ? 1u : 0u;
            for (uint32_t q = 0; q < L.subs; ++q) {
                const BassSubIdx &x = L.s[q];
                BassSub &b = s->sub[q];
                b.nEq = static_cast<uint32_t>(p[x.nEq]);
                b.lane = static_cast<uint32_t>(p[x.lane]);
                b.gainIdx = x.gain;
                b.polIdx = x.pol;
                b.eqIdx = x.eq;
                for (uint32_t k = 0; k < b.nEq; ++k) {
                    const float *e = p + x.eq + 4 * k;
                    designInto(static_cast<uint32_t>(e[0]), rate, e[1], e[2], e[3], b.eq[k]);
                    b.seenEq[k][0] = e[1];
                    b.seenEq[k][1] = e[2];
                    b.seenEq[k][2] = e[3];
                }
                if (static_cast<int32_t>(b.lane) == static_cast<int32_t>(p[3])) s->clearLfe = 0u;
                rampInit(b.g, static_cast<float>(db2lin(p[x.gain])));
                rampInit(b.pol, p[x.pol] != 0.0f ? -1.0f : 1.0f);
                b.seenG = p[x.gain];
                b.seenPol = p[x.pol];
            }
            rampInit(s->redirect, static_cast<float>(db2lin(p[1])));
            rampInit(s->lfeG, static_cast<float>(db2lin(p[5])));
            s->seenX = p[0];
            s->seenR = p[1];
            s->seenLfeHz = p[4];
            s->seenLfeG = p[5];
            s->lfeLane = static_cast<int32_t>(p[3]);
            const BassPhaseSpec ps = bassPhaseSpec(p, L);
            if (ps.mode != 0) {  // ABI v61 (E38 S8): FIR engines and delay rings (arena zeroed: rings silent, fill 0)
                BassPhase *ph = reinterpret_cast<BassPhase *>(sh + up(sizeof(BassShared)));
                s->phaseMode = ps.mode;
                ph->latency = ps.latency;
                ph->delay = kBassPhaseBlock + ps.latency;
                ph->nH = ps.nH;
                ph->nB = ps.nB;
                ph->rings = bassRingLanes(p, L, r.laneMask, h->outputChannels, ph->ringLane, &ph->lfeRing);
                size_t laneExtra = 0, sharedExtra = 0;
                bassPhaseSizes(ps, ph->rings, laneExtra, sharedExtra, ph);
                ph->pos = ph->fill = 0;
                ph->epoch = h->historyEpoch;
                conv::init(sh + ph->offH, ps.tapsH, ps.nH);
                conv::init(sh + ph->offB, ps.tapsB, ps.nB);
            }
            break;
        }
        case N60_STAGE_FRAC_DELAY:
            for (uint32_t l = 0; l < r.laneCount; ++l) {
                FdLane *d = reinterpret_cast<FdLane *>(laneState(h, r, l));
                fdDesign(static_cast<double>(p[0]) + static_cast<double>(p[1]), *d);
            }
            break;
        case N60_STAGE_STEREO_CROSSOVER: {
            XoShared *x = reinterpret_cast<XoShared *>(sh);
            if (r.paramCount == 12) {  // ABI v19 filter spec: the crossover library realises the prototypes
                n60_xover_prototype hpP, lpP;
                n60_xover_cascade c;
                n60_xover_prototype_design(static_cast<uint32_t>(p[8]), static_cast<uint32_t>(p[9]), &hpP);
                n60_xover_prototype_design(static_cast<uint32_t>(p[10]), static_cast<uint32_t>(p[11]), &lpP);
                x->nHp = x->nLp = 0;
                if (n60_xover_realise(&hpP, 1, static_cast<double>(p[0]), rate, &c) == N60_XOVER_OK) {
                    x->nHp = c.count;
                    for (uint32_t k = 0; k < c.count; ++k) std::memcpy(x->hp[k], &c.sections[k], sizeof x->hp[k]);
                }
                if (n60_xover_realise(&lpP, 0, static_cast<double>(p[0]), rate, &c) == N60_XOVER_OK) {
                    x->nLp = c.count;
                    for (uint32_t k = 0; k < c.count; ++k) std::memcpy(x->lp[k], &c.sections[k], sizeof x->lp[k]);
                }
            } else {  // no trailer: exactly the v18 LR24 / LR48 arithmetic
                static const double q24[2] = {0.7071067811865476, 0.7071067811865476};
                static const double q48[4] = {0.5411961001461970, 1.3065629648763766, 0.5411961001461970, 1.3065629648763766};
                const bool lr48 = p[1] != 0.0f;
                x->nHp = x->nLp = lr48 ? 4u : 2u;
                for (uint32_t k = 0; k < x->nHp; ++k) {
                    const double q = lr48 ? q48[k] : q24[k];
                    xoDesign(1, rate, static_cast<double>(p[0]), q, x->hp[k]);
                    xoDesign(0, rate, static_cast<double>(p[0]), q, x->lp[k]);
                }
            }
            x->mode = static_cast<uint32_t>(p[2]);
            x->gain = p[3];
            x->invert = p[4] != 0.0f ? 1u : 0u;
            x->align = p[5] != 0.0f ? 1u : 0u;
            if (x->align != 0u) xoDesign(2, rate, static_cast<double>(p[6]), static_cast<double>(p[7]), x->ap);
            break;
        }
        case N60_STAGE_MUTE:
            for (uint32_t l = 0; l < r.laneCount; ++l) {
                MuteLane *m = reinterpret_cast<MuteLane *>(laneState(h, r, l));
                rampInit(m->g, p[0] != 0.0f ? 0.0f : 1.0f);
                m->seen = p[0];
            }
            break;
        case N60_STAGE_DITHER:
            for (uint32_t l = 0; l < r.laneCount; ++l) ditherSeed(*reinterpret_cast<DitherLane *>(laneState(h, r, l)), r.id, laneOf(r, l));
            break;
        case N60_STAGE_THERMAL_LIMIT:
            for (uint32_t l = 0; l < r.laneCount; ++l) {
                ThermalLane *t = reinterpret_cast<ThermalLane *>(laneState(h, r, l));
                t->thr = db2lin(p[0]);
                t->ms = t->thr * t->thr;  // starts at the level: a new snapshot never opens a window of unlimited level
                t->grNowBits.store(0u, std::memory_order_relaxed);
                t->grMaxBits.store(0u, std::memory_order_relaxed);
            }
            break;
        case N60_STAGE_ANC_INJECT: {
            InjectShared *s = reinterpret_cast<InjectShared *>(sh);
            s->authorised = p[1] != 0.0f ? 1u : 0u;
            s->seen = p[2];
            s->seenRev = r.paramCount > 3 ? p[3] : 0.0f;
            s->holdWant = 1.0f;
            rampInit(s->hold, 1.0f);
            rampInit(s->g, 0.0f);
            if (s->authorised != 0) rampSet(s->g, static_cast<float>(db2lin(p[2])), ramp);  // fade in, no click
            break;
        }
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_ANC_CAPTURE: new (sh) CapShared{};
            for (uint32_t l = 0; l < r.laneCount; ++l) {
                std::atomic<uint32_t> *ring = reinterpret_cast<std::atomic<uint32_t> *>(laneState(h, r, l));
                for (uint32_t i = 0; i < r.capacity; ++i) new (&ring[i]) std::atomic<uint32_t>(0);
            }
            break;
        case N60_STAGE_PROTECTION: {
            const ProtCfg c = protCfg(p, rate, r.paramCount);
            ProtShared *s = reinterpret_cast<ProtShared *>(sh);
            s->gain = 1.0;
            s->cap = protCapFor(c.laHigh);
            break;
        }
        case N60_STAGE_ANC_GUARD: {
            GuardState *g = new (sh) GuardState{};
            g->hasBaseline = p[10] != 0.0f ? 1u : 0u;
            g->growthBlocks = static_cast<uint32_t>(p[3]);
            g->errBlocks = static_cast<uint32_t>(p[6]);
            g->blockFrames = std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(rate * 0.010)));
            g->decimation = std::max<uint32_t>(1u, static_cast<uint32_t>(rate / 4000.0));
            g->rampFrames = std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(rate * static_cast<double>(p[9]))));
            g->errLane = static_cast<int32_t>(p[0]);
            g->refLane = static_cast<int32_t>(p[1]);
            g->ceiling = p[7];
            g->seenRev = p[11];
            g->growthRatio = fromDb10(p[2]);
            g->refAllow = fromDb10(p[4]);
            g->errRatio = fromDb10(p[5]);
            g->floorLin = fromDb10(p[8]);
            const double decRate = rate / g->decimation;
            for (uint32_t k = 0; k < N60_ANC_GUARD_BANDS; ++k) {
                g->baseline[k] = fromDb10(p[12 + k]);
                const double hz = 20.0 * std::pow(500.0 / 20.0, k / double(N60_ANC_GUARD_BANDS - 1));
                const double w0 = 2.0 * kPi * hz / decRate;
                const double alpha = std::sin(w0) / (2.0 * 4.3);
                const double a0 = 1.0 + alpha;
                g->bands[k].b0 = alpha / a0;
                g->bands[k].b2 = -alpha / a0;
                g->bands[k].a1 = -2.0 * std::cos(w0) / a0;
                g->bands[k].a2 = (1.0 - alpha) / a0;
            }
            g->gain = 1.0f;
            guardArm(*g);
            break;
        }
        default: break;
    }
}

// ---- live parameters and latency --------------------------------------------------------

n60_status validateSystemParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING {
    if (idx >= r.paramCount) return N60_STATUS_BAD_ARGUMENT;
    bool live = false;
    switch (r.kind) {
        case N60_STAGE_BASS_MGMT: {
            // Live: crossover, redirect, LFE low-pass and gain, and per sub the gain, polarity and each section's
            // Hz / dB / Q (a section's type is fixed). Sub lanes and counts need a new snapshot (a rebuild).
            if (idx == 0) {  // ABI v61: in a phase mode the FIRs are designed for the crossover, so it is topology
                const BassShared &bs = *reinterpret_cast<const BassShared *>(bytes(h) + r.sharedOff);
                if (bs.phaseMode != 0) {
                    return paramOk(r.kind, idx, value, paramsOf(h, r), h->sampleRate, h->outputChannels, r.paramCount)
                               ? N60_STATUS_UNSUPPORTED
                               : N60_STATUS_BAD_ARGUMENT;
                }
            }
            if (idx <= 1 || idx == 4 || idx == 5) {
                live = true;
                break;
            }
            BassLayout L;
            const float *bp = paramsOf(h, r);
            if (!parseBass(bp, r.paramCount, L)) return N60_STATUS_BAD_ARGUMENT;
            for (uint32_t q = 0; q < L.subs; ++q) {
                const BassSubIdx &x = L.s[q];
                if (idx == x.gain) {
                    if (!inR(value, -60.0, 24.0)) return N60_STATUS_BAD_ARGUMENT;
                    return N60_STATUS_OK;
                }
                if (idx == x.pol) {
                    if (value != 0.0f && value != 1.0f) return N60_STATUS_BAD_ARGUMENT;
                    return N60_STATUS_OK;
                }
                if (idx >= x.eq && idx < x.eq + 4u * static_cast<uint32_t>(bp[x.nEq])) {
                    float sec[4];
                    std::memcpy(sec, bp + x.eq + 4 * ((idx - x.eq) / 4), sizeof sec);
                    const uint32_t f = (idx - x.eq) % 4;
                    sec[f] = value;
                    if (!sectionOk(sec, h->sampleRate)) return N60_STATUS_BAD_ARGUMENT;
                    return f == 0 ? N60_STATUS_UNSUPPORTED : N60_STATUS_OK;
                }
            }
            if (L.ext != 0 && idx == L.ext) return N60_STATUS_UNSUPPORTED;  // mode and counts are topology
            if (idx == 2 || idx == 3 || idx == 8) return paramOk(r.kind, idx, value, bp, h->sampleRate, h->outputChannels, r.paramCount) ? N60_STATUS_UNSUPPORTED : N60_STATUS_BAD_ARGUMENT;
            return N60_STATUS_UNSUPPORTED;  // lane indexes, section counts, extra-sub count
        }
        case N60_STAGE_AMBIENT: live = idx != 10; break;  // ABI v32: bands and trailer sections are live; the count is topology
        case N60_STAGE_CROSSFEED: live = true; break;
        case N60_STAGE_CROSSTALK: live = idx == 2; break;  // strength; taps, delay and headroom need a new snapshot
        case N60_STAGE_UPMIX: live = idx == 0; break;  // strength; seed and roles need a new snapshot
        case N60_STAGE_HEADPHONE: {
            if (idx >= kHpFixed) {  // section type / Hz / dB / Q (E13 S3); counts and polarity stay topology
                const float *hp = paramsOf(h, r);
                float sec[4];
                const uint32_t k = (idx - kHpFixed) / 4;
                std::memcpy(sec, hp + kHpFixed + 4 * k, sizeof sec);
                sec[(idx - kHpFixed) % 4] = value;
                return sectionOk(sec, h->sampleRate) ? N60_STATUS_OK : N60_STATUS_BAD_ARGUMENT;
            }
            live = idx <= 6;
            break;
        }
        case N60_STAGE_PROTECTION: live = idx >= 1 && idx <= 3; break;
        case N60_STAGE_MUTE: live = true; break;
        case N60_STAGE_THERMAL_LIMIT: live = true; break;
        case N60_STAGE_EXTERNAL: live = idx == 0; break;
        case N60_STAGE_ANC_GUARD: live = idx == 11; break;
        case N60_STAGE_ANC_INJECT: live = idx == 2 || idx == 3; break;
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN: live = idx == 0; break;  // the demand switch
        default: live = false; break;  // pause gate, ANC capture, authorisation: new snapshot only
    }
    const float *p = paramsOf(h, r);
    if (!paramOk(r.kind, idx, value, p, h->sampleRate, h->outputChannels, r.paramCount)) return N60_STATUS_BAD_ARGUMENT;
    return live ? N60_STATUS_OK : N60_STATUS_UNSUPPORTED;
}

namespace {
const BassPhase *bassPhaseOf(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    if (r.kind != N60_STAGE_BASS_MGMT) return nullptr;
    const uint8_t *sh = bytes(h) + r.sharedOff;
    if (reinterpret_cast<const BassShared *>(sh)->phaseMode == 0) return nullptr;
    return reinterpret_cast<const BassPhase *>(sh + up(sizeof(BassShared)));
}
}  // namespace

bool systemLatencyAllLanes(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING { return bassPhaseOf(h, r) != nullptr; }

uint32_t systemHistoryFrames(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    const BassPhase *ph = bassPhaseOf(h, r);
    return ph != nullptr ? kBassPhaseBlock + std::max(std::max(ph->nH, ph->nB), ph->delay) : 0u;
}

uint32_t systemLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    if (const BassPhase *ph = bassPhaseOf(h, r)) return ph->delay;  // ABI v61: 256 + L on every output lane
    if (r.kind == N60_STAGE_FRAC_DELAY) return static_cast<uint32_t>(paramsOf(h, r)[0]);
    if (r.kind == N60_STAGE_EXTERNAL) return r.capacity;
    if (r.kind == N60_STAGE_CROSSTALK) return xtc::latency(paramsOf(h, r));
    if (r.kind == N60_STAGE_UPMIX) return upmixstage::latency(h->sampleRate);
    if (r.kind != N60_STAGE_PROTECTION) return 0;
    return protCfg(paramsOf(h, r), h->sampleRate, r.paramCount).latency;
}

// ---- run ----------------------------------------------------------------------------------

namespace {

// E20 R3: AMBIENT in three steps so its lanes can run as jobs: prepare (designs and crossfade starts, serial), one lane, finish.
void ambientPrepare(SnapHeader *h, StageRec &r) {
    const float *p = paramsOf(h, r);
    AmbShared &s = *reinterpret_cast<AmbShared *>(sharedState(h, r));
    const uint32_t ramp = h->rampFrames;
    const double rate = h->sampleRate;
    // A changed section runs as a second instance (new coefficients, state continued from the old one) and the
    // two are crossfaded over the ramp window; an edit that arrives mid-crossfade is picked up when it ends.
    for (uint32_t k = 0; k < s.n; ++k) {
        const float *q = k < 3 ? p + 1 + 3 * k : p + 11 + 3 * (k - 3);
        if ((q[0] != s.seen[k][0] || q[1] != s.seen[k][1] || q[2] != s.seen[k][2]) && s.xf[k] == 0) {
            std::memcpy(s.seen[k], q, sizeof s.seen[k]);
            designInto(k == 0 ? 1u : (k == 2 ? 2u : 0u), rate, q[0], q[1], q[2], s.coefN[k]);
            if (ramp == 0) {
                std::memcpy(s.coef[k], s.coefN[k], sizeof s.coef[k]);
            } else {
                for (uint32_t l = 0; l < r.laneCount; ++l) {
                    AmbLane &a = *reinterpret_cast<AmbLane *>(laneState(h, r, l));
                    a.zN[k] = a.z[k];
                }
                s.xf[k] = ramp;
            }
        }
    }
}

void ambientLane(SnapHeader *h, const StageRec &r, uint32_t l, float *buf, uint32_t frames) {
    const float *p = paramsOf(h, r);
    const AmbShared &s = *reinterpret_cast<const AmbShared *>(sharedState(h, r));
    const uint32_t ramp = h->rampFrames;
    const double invRamp = ramp != 0 ? 1.0 / static_cast<double>(ramp) : 0.0;
    AmbLane &a = *reinterpret_cast<AmbLane *>(laneState(h, r, l));
    if (p[0] != a.seen) {
        a.seen = p[0];
        rampSet(a.g, static_cast<float>(db2lin(p[0])), ramp);
    }
    uint32_t left[kAmbMaxSec];
    const double *cur[kAmbMaxSec];
    bool idle[kAmbMaxSec];
    for (uint32_t k = 0; k < s.n; ++k) {
        left[k] = s.xf[k];
        cur[k] = s.coef[k];
        // Trailer sections at 0 dB with no state are an exact identity: skipped at no cost.
        idle[k] = k >= 3 && left[k] == 0 && s.seen[k][1] == 0.0f && a.z[k].z1 == 0.0 && a.z[k].z2 == 0.0;
    }
    for (uint32_t i = 0; i < frames; ++i) {
        double x = buf[i];
        for (uint32_t b = 0; b < s.n; ++b) {
            if (idle[b]) continue;
            double o = bqRun(cur[b], a.z[b], x);
            if (left[b] != 0) {
                const double on = bqRun(s.coefN[b], a.zN[b], x);
                o += (static_cast<double>(ramp - left[b] + 1) * invRamp) * (on - o);
                if (--left[b] == 0) {
                    a.z[b] = a.zN[b];
                    cur[b] = s.coefN[b];
                }
            }
            x = o;
        }
        buf[i] = static_cast<float>(x) * rampNext(a.g);
    }
    for (uint32_t k = 0; k < s.n; ++k) {
        bqFlush(a.z[k]);
        if (left[k] != 0) bqFlush(a.zN[k]);
    }
}

void ambientFinish(SnapHeader *h, StageRec &r, uint32_t frames) {
    AmbShared &s = *reinterpret_cast<AmbShared *>(sharedState(h, r));
    for (uint32_t k = 0; k < s.n; ++k) {  // adopt finished designs (every lane has run the same frames)
        if (s.xf[k] == 0) continue;
        if (s.xf[k] <= frames) {
            std::memcpy(s.coef[k], s.coefN[k], sizeof s.coef[k]);
            s.xf[k] = 0;
        } else {
            s.xf[k] -= frames;
        }
    }
}

void runAmbient(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    ambientPrepare(h, r);
    for (uint32_t l = 0; l < r.laneCount; ++l) ambientLane(h, r, l, lanes[laneOf(r, l)], frames);
    ambientFinish(h, r, frames);
}

constexpr uint32_t kPairChunk = 256;  // chunk of the pair stages' ramp buffers

void runCrossfeed(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    CfShared &s = *reinterpret_cast<CfShared *>(sharedState(h, r));
    const float amt = paramsOf(h, r)[0];
    if (amt != s.seen) {
        s.seen = amt;
        rampSet(s.a, amt, h->rampFrames);
    }
    float *a = lanes[r.laneA];
    float *b = lanes[r.laneB];
    // E20 S10 part 4 (G14): the blend ramp is filled a chunk at a time and the blend runs four frames per step:
    // a = fma(d, l, c * r), b = fma(d, r, c * l) with d = 1 - c, the same arithmetic in the vector body and the tail.
    float cv[kPairChunk];
    for (uint32_t done = 0; done < frames;) {
        const uint32_t n = std::min(kPairChunk, frames - done);
        simd::rampFill(cv, s.a.cur, s.a.target, s.a.step, s.a.remaining, n);
        float *pa = a + done, *pb = b + done;
        uint32_t i = 0;
        const simd::f32x4 one = simd::splat4(1.0f);
        for (; i + 4 <= n; i += 4) {
            const simd::f32x4 c = simd::load4(cv + i), d = simd::sub(one, c);
            const simd::f32x4 l = simd::load4(pa + i), rr = simd::load4(pb + i);
            simd::store4(pa + i, simd::fma(d, l, simd::mul(c, rr)));
            simd::store4(pb + i, simd::fma(d, rr, simd::mul(c, l)));
        }
        for (; i < n; ++i) {
            const float c = cv[i], d = 1.0f - c, l = pa[i], rr = pb[i];
            pa[i] = std::fma(d, l, c * rr);
            pb[i] = std::fma(d, rr, c * l);
        }
        done += n;
    }
}

void runHeadphone(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    HpShared &s = *reinterpret_cast<HpShared *>(sharedState(h, r));
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    const uint32_t ramp = h->rampFrames;
    if (p[0] != s.seenHr) {
        s.seenHr = p[0];
        rampSet(s.hr, static_cast<float>(db2lin(p[0])), ramp);
    }
    if (p[1] != s.seenMix) {
        s.seenMix = p[1];
        rampSet(s.mix, 0.5f * p[1], ramp);
    }
    if (p[5] != s.seenGA) {
        s.seenGA = p[5];
        rampSet(s.gA, static_cast<float>(db2lin(p[5])), ramp);
    }
    if (p[6] != s.seenGB) {
        s.seenGB = p[6];
        rampSet(s.gB, static_cast<float>(db2lin(p[6])), ramp);
    }
    if ((p[2] != s.seenAngle || p[3] != s.seenRadius) && s.delayLeft == 0) {
        s.seenAngle = p[2];
        s.seenRadius = p[3];
        s.delayN = hpDelay(rate, p[2], p[3]);
        if (s.delayN != s.delay) {
            if (ramp == 0) s.delay = s.delayN;
            else s.delayLeft = ramp;
        }
    }
    if (p[4] != s.seenLp && s.alphaLeft == 0) {
        s.seenLp = p[4];
        s.alphaTarget = 1.0 - std::exp(-2.0 * kPi * static_cast<double>(p[4]) / rate);
        if (ramp == 0) {
            s.alpha = s.alphaTarget;
        } else {
            s.alphaLeft = ramp;  // ramped, not stepped: a step changes the filter output by d(alpha)*(x-s)
            s.alphaStep = (s.alphaTarget - s.alpha) / static_cast<double>(ramp);
        }
    }
    const uint32_t nSec = s.nA + s.nB;
    for (uint32_t k = 0; k < nSec; ++k) {
        const float *e = p + kHpFixed + 4 * k;
        if (s.xf[k] == 0 && (e[0] != s.seenSec[k][0] || e[1] != s.seenSec[k][1] || e[2] != s.seenSec[k][2] || e[3] != s.seenSec[k][3])) {
            // validateSystemParam has already vetted type/Hz/dB/Q, so the design cannot fail here.
            std::memcpy(s.seenSec[k], e, sizeof s.seenSec[k]);
            designInto(static_cast<uint32_t>(e[0]), rate, e[1], e[2], e[3], s.coefN[k]);
            if (ramp == 0) {
                std::memcpy(s.coef[k], s.coefN[k], sizeof s.coef[k]);
            } else {
                s.zN[k] = s.z[k];  // incoming section continues from the live one's state
                s.xf[k] = ramp;
            }
        }
    }
    float *a = lanes[r.laneA];
    float *b = lanes[r.laneB];
    uint32_t wp = s.wp;
    const double invRamp = ramp != 0 ? 1.0 / static_cast<double>(ramp) : 0.0;
    for (uint32_t i = 0; i < frames; ++i) {
        const float hr = rampNext(s.hr);
        float xa = a[i], xb = b[i];
        xa = std::isfinite(xa) ? xa * hr : 0.0f;
        xb = std::isfinite(xb) ? xb * hr : 0.0f;
        s.ringA[wp] = xa;
        s.ringB[wp] = xb;
        if (s.alphaLeft != 0) {
            --s.alphaLeft;
            s.alpha = s.alphaTarget - s.alphaStep * static_cast<double>(s.alphaLeft);
        }
        const uint32_t rp = (wp + kHpRing - s.delay) & (kHpRing - 1);
        double dA = s.ringA[rp], dB = s.ringB[rp];
        if (s.delayLeft != 0) {
            const uint32_t rn = (wp + kHpRing - s.delayN) & (kHpRing - 1);
            const double t = static_cast<double>(ramp - s.delayLeft + 1) * invRamp;
            dA += t * (static_cast<double>(s.ringA[rn]) - dA);
            dB += t * (static_cast<double>(s.ringB[rn]) - dB);
            if (--s.delayLeft == 0) s.delay = s.delayN;
        }
        s.lowA += s.alpha * (static_cast<double>(xa) - s.lowA);
        s.lowB += s.alpha * (static_cast<double>(xb) - s.lowB);
        s.dlowA += s.alpha * (dA - s.dlowA);
        s.dlowB += s.alpha * (dB - s.dlowB);
        const double mix = rampNext(s.mix);
        double ya = (xa - s.lowA) + (1.0 - mix) * s.lowA + mix * s.dlowB;
        double yb = (xb - s.lowB) + (1.0 - mix) * s.lowB + mix * s.dlowA;
        for (uint32_t k = 0; k < nSec; ++k) {
            double &y = k < s.nA ? ya : yb;
            double o = bqRun(s.coef[k], s.z[k], y);
            if (s.xf[k] != 0) {
                const double on = bqRun(s.coefN[k], s.zN[k], y);
                o += (static_cast<double>(ramp - s.xf[k] + 1) * invRamp) * (on - o);
                if (--s.xf[k] == 0) {
                    std::memcpy(s.coef[k], s.coefN[k], sizeof s.coef[k]);
                    s.z[k] = s.zN[k];
                }
            }
            y = o;
        }
        a[i] = static_cast<float>(ya) * rampNext(s.gA) * s.polA;
        b[i] = static_cast<float>(yb) * rampNext(s.gB) * s.polB;
        wp = (wp + 1) & (kHpRing - 1);
    }
    s.wp = wp;
}

void runGate(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    GateShared &s = *reinterpret_cast<GateShared *>(sharedState(h, r));
    float *ptr[kMaxLanes];
    for (uint32_t l = 0; l < r.laneCount; ++l) ptr[l] = lanes[laneOf(r, l)];
    double env = s.env;
    double gain = s.gain;
    for (uint32_t i = 0; i < frames; ++i) {
        double x = 0.0;
        for (uint32_t l = 0; l < r.laneCount; ++l) {
            if (!std::isfinite(ptr[l][i])) ptr[l][i] = 0.0f;  // a gate never passes NaN or Inf through
            x = std::max(x, std::fabs(static_cast<double>(ptr[l][i])));
        }
        const double coef = x > env ? s.atk : s.rel;
        env = x + coef * (env - x);
        if (s.open == 0) {
            if (env >= s.thr * s.hystLin) {
                s.open = 1;
                s.below = 0;
            }
        } else if (env < s.thr) {
            if (++s.below >= s.holdFrames) s.open = 0;
        } else {
            s.below = 0;
        }
        const double target = s.open != 0 ? 1.0 : 0.0;
        const double c = s.open != 0 ? s.cIn : s.cOut;
        gain = target + c * (gain - target);
        if (s.open == 0 && gain < 1e-9) gain = 0.0;
        if (s.open != 0 && gain > 1.0 - 1e-9) gain = 1.0;
        const float g = static_cast<float>(gain);
        for (uint32_t l = 0; l < r.laneCount; ++l) ptr[l][i] *= g;
    }
    s.env = std::isfinite(env) ? env : 0.0;
    s.gain = std::isfinite(gain) ? gain : 1.0;
    s.gainBits.store(floatToBits(static_cast<float>(s.gain)), std::memory_order_relaxed);
    s.openNow.store(s.open, std::memory_order_relaxed);
}

// ABI v61 (E38 S8): x := ring delayed by len frames, in place (a copy, no arithmetic). Frames whose ring slot has not been
// written since the last reset (fill < len) read as silence, so a reset costs O(1).
void bassRingDelay(float *ring, uint32_t len, uint32_t pos, uint32_t fill, float *x, uint32_t n) N60_RT_NONBLOCKING {
    for (uint32_t i = 0; i < n;) {
        const uint32_t c = std::min(n - i, len - pos);
        std::swap_ranges(x + i, x + i + c, ring + pos);
        i += c;
        pos += c;
        if (pos == len) pos = 0;
    }
    if (fill < len) std::fill(x, x + std::min(n, len - fill), 0.0f);
}

// ABI v61: the start of a phase-mode block. Brings the FIR lanes onto the history epoch (in budgeted steps; the stage's
// lanes are silent until every one is ready) and delays the LFE input and the unfiltered lanes by 256 + L. False: silent.
bool bassPhaseBegin(SnapHeader *h, const StageRec &r, BassShared &s, BassPhase &ph, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    uint8_t *sh = sharedState(h, r);
    bool ready = true;
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        uint8_t *lb = laneState(h, r, l) + ph.laneOff;
        if (conv::laneEpoch(lb) != h->historyEpoch && !conv::resetStep(sh + ph.offH, lb, h->historyEpoch, h->rtBudget)) ready = false;
    }
    uint8_t *bl = sh + ph.offBLane;
    if (conv::laneEpoch(bl) != h->historyEpoch && !conv::resetStep(sh + ph.offB, bl, h->historyEpoch, h->rtBudget)) ready = false;
    if (ph.epoch != h->historyEpoch) {
        ph.epoch = h->historyEpoch;
        ph.fill = 0;
    }
    if (!ready) {
        for (uint32_t l = 0; l < r.laneCount; ++l) std::fill(lanes[laneOf(r, l)], lanes[laneOf(r, l)] + frames, 0.0f);
        for (uint32_t q = 0; q < s.nSubs; ++q) std::fill(lanes[s.sub[q].lane], lanes[s.sub[q].lane] + frames, 0.0f);
        for (uint32_t k = 0; k < ph.rings; ++k) std::fill(lanes[ph.ringLane[k]], lanes[ph.ringLane[k]] + frames, 0.0f);
        return false;
    }
    float *rings = reinterpret_cast<float *>(sh + ph.offRings);
    for (uint32_t k = 0; k < ph.rings; ++k) {
        bassRingDelay(rings + static_cast<size_t>(k) * ph.delay, ph.delay, ph.pos, ph.fill, lanes[ph.ringLane[k]], frames);
    }
    ph.pos = static_cast<uint32_t>((static_cast<uint64_t>(ph.pos) + frames) % ph.delay);
    ph.fill = static_cast<uint32_t>(std::min<uint64_t>(ph.delay, static_cast<uint64_t>(ph.fill) + frames));
    return true;
}

void runBass(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    BassShared &s = *reinterpret_cast<BassShared *>(sharedState(h, r));
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    const uint32_t ramp = h->rampFrames;
    float *ptr[kMaxLanes];
    BassLane *st[kMaxLanes];
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        ptr[l] = lanes[laneOf(r, l)];
        st[l] = reinterpret_cast<BassLane *>(laneState(h, r, l));
    }
    // ABI v61 (E38 S8): phase modes. Mode 0 never enters these branches, so its arithmetic is the v58 stage's bit for bit.
    BassPhase *ph = s.phaseMode != 0 ? reinterpret_cast<BassPhase *>(sharedState(h, r) + up(sizeof(BassShared))) : nullptr;
    if (ph != nullptr && !bassPhaseBegin(h, r, s, *ph, lanes, frames)) return;
    const bool linear = s.phaseMode == N60_BASS_PHASE_LINEAR;
    // A changed crossover runs as a second instance (new coefficients, state continued from the
    // old one) and the two are crossfaded over the ramp window; an edit that arrives while a
    // crossfade runs is picked up when it ends (seenX still differs).
    if (p[0] != s.seenX && s.xfX == 0) {
        s.seenX = p[0];
        designBassSplit(s, rate, p[0], s.hpN, s.lpN);
        for (uint32_t l = 0; l < r.laneCount; ++l) {
            std::memcpy(st[l]->nhp, st[l]->hp, sizeof st[l]->nhp);
            std::memcpy(st[l]->nlp, st[l]->lp, sizeof st[l]->nlp);
        }
        s.xfX = ramp;
    }
    if (p[1] != s.seenR) {
        s.seenR = p[1];
        rampSet(s.redirect, static_cast<float>(db2lin(p[1])), ramp);
    }
    if (p[4] != s.seenLfeHz && s.xfLfe == 0) {
        s.seenLfeHz = p[4];
        designInto(3, rate, p[4], 0.0, kButterQ, s.lfeN);
        s.lfe1n = s.lfe1;
        s.lfe2n = s.lfe2;
        s.xfLfe = ramp;
    }
    if (p[5] != s.seenLfeG) {
        s.seenLfeG = p[5];
        rampSet(s.lfeG, static_cast<float>(db2lin(p[5])), ramp);
    }
    for (uint32_t q = 0; q < s.nSubs; ++q) {
        BassSub &b = s.sub[q];
        if (p[b.gainIdx] != b.seenG) {
            b.seenG = p[b.gainIdx];
            rampSet(b.g, static_cast<float>(db2lin(p[b.gainIdx])), ramp);
        }
        if (p[b.polIdx] != b.seenPol) {
            b.seenPol = p[b.polIdx];
            rampSet(b.pol, b.seenPol != 0.0f ? -1.0f : 1.0f, ramp);
        }
        for (uint32_t k = 0; k < b.nEq; ++k) {
            const float *e = p + b.eqIdx + 4 * k;
            if ((e[1] != b.seenEq[k][0] || e[2] != b.seenEq[k][1] || e[3] != b.seenEq[k][2]) && b.xf[k] == 0) {
                b.seenEq[k][0] = e[1];
                b.seenEq[k][1] = e[2];
                b.seenEq[k][2] = e[3];
                designInto(static_cast<uint32_t>(e[0]), rate, e[1], e[2], e[3], b.eqN[k]);
                if (ramp == 0) {
                    std::memcpy(b.eq[k], b.eqN[k], sizeof b.eq[k]);
                } else {
                    b.zN[k] = b.z[k];  // incoming section continues from the live one's state
                    b.xf[k] = ramp;
                }
            }
        }
    }
    float *sub[kBassMaxSubs];
    for (uint32_t q = 0; q < s.nSubs; ++q) sub[q] = lanes[s.sub[q].lane];
    float *lfe = s.lfeLane >= 0 ? lanes[static_cast<uint32_t>(s.lfeLane)] : nullptr;
    const bool clearLfe = lfe != nullptr && s.clearLfe != 0;
    const double invRamp = 1.0 / static_cast<double>(ramp);
    // E20 S10 (G14): the split cascades run for lane pairs (one f64x2 per state variable, simd::biquadPair) a chunk at a time;
    // the bass sum, redirect, LFE and per-sub chains then run per frame as before. Chunks end where a crossover crossfade ends,
    // so the swap to the incoming instance happens on a chunk boundary. The per-lane sum keeps its order (lane 0, 1, 2 ...), so
    // the result equals a per-frame run to rounding of the fused multiply-adds (lanes never mix before the sum).
    constexpr uint32_t kBassChunk = 256;
    static_assert(5 * sizeof(simd::f64x2) * kBassChunk + 2 * sizeof(double) * kBassChunk + sizeof(float) * kBassChunk <= 32768,
                  "stack scratch");
    simd::f64x2 xs[kBassChunk], hpv[kBassChunk], lpv[kBassChunk], hnv[kBassChunk], lnv[kBassChunk];
    double accv[kBassChunk], tv[kBassChunk];
    float bt[kBassChunk];  // ABI v61: the bass sum through its FIR
    for (uint32_t done = 0; done < frames;) {
        uint32_t n = std::min(kBassChunk, frames - done);
        const bool xf = s.xfX != 0;
        if (xf) {
            n = std::min(n, s.xfX);
            for (uint32_t i = 0; i < n; ++i) tv[i] = static_cast<double>(ramp - s.xfX + i + 1) * invRamp;
        }
        for (uint32_t i = 0; i < n; ++i) accv[i] = 0.0;
        for (uint32_t l = 0; l < r.laneCount; l += 2) {
            const bool two = l + 1 < r.laneCount;
            BassLane &la = *st[l];
            BassLane *lb = two ? st[l + 1] : nullptr;
            float *bufA = ptr[l] + done;
            float *bufB = two ? ptr[l + 1] + done : bufA;
            if (linear) {  // ABI v61 linear phase: no IIR split; the FIRs below make both branches
                for (uint32_t i = 0; i < n; ++i) accv[i] += static_cast<double>(bufA[i]);
                if (two) {
                    for (uint32_t i = 0; i < n; ++i) accv[i] += static_cast<double>(bufB[i]);
                }
                continue;
            }
            for (uint32_t i = 0; i < n; ++i) xs[i] = simd::toDouble(bufA[i], bufB[i]);
            std::memcpy(hpv, xs, sizeof(simd::f64x2) * n);
            std::memcpy(lpv, xs, sizeof(simd::f64x2) * n);
            for (uint32_t k = 0; k < s.nHp; ++k) simd::biquadPair(s.hp[k], la.hp[k].z1, la.hp[k].z2, lb ? &lb->hp[k].z1 : nullptr, lb ? &lb->hp[k].z2 : nullptr, hpv, n);
            for (uint32_t k = 0; k < s.nLp; ++k) simd::biquadPair(s.lp[k], la.lp[k].z1, la.lp[k].z2, lb ? &lb->lp[k].z1 : nullptr, lb ? &lb->lp[k].z2 : nullptr, lpv, n);
            if (xf) {
                std::memcpy(hnv, xs, sizeof(simd::f64x2) * n);
                std::memcpy(lnv, xs, sizeof(simd::f64x2) * n);
                for (uint32_t k = 0; k < s.nHp; ++k) simd::biquadPair(s.hpN[k], la.nhp[k].z1, la.nhp[k].z2, lb ? &lb->nhp[k].z1 : nullptr, lb ? &lb->nhp[k].z2 : nullptr, hnv, n);
                for (uint32_t k = 0; k < s.nLp; ++k) simd::biquadPair(s.lpN[k], la.nlp[k].z1, la.nlp[k].z2, lb ? &lb->nlp[k].z1 : nullptr, lb ? &lb->nlp[k].z2 : nullptr, lnv, n);
                for (uint32_t i = 0; i < n; ++i) {
                    const simd::f64x2 t = simd::splat2(tv[i]);
                    hpv[i] = simd::fma(t, simd::sub(hnv[i], hpv[i]), hpv[i]);
                    lpv[i] = simd::fma(t, simd::sub(lnv[i], lpv[i]), lpv[i]);
                }
            }
            for (uint32_t i = 0; i < n; ++i) {
                accv[i] += simd::lane(lpv[i], 0);
                bufA[i] = static_cast<float>(simd::lane(hpv[i], 0));
            }
            if (two) {
                for (uint32_t i = 0; i < n; ++i) {
                    accv[i] += simd::lane(lpv[i], 1);
                    bufB[i] = static_cast<float>(simd::lane(hpv[i], 1));
                }
            }
        }
        if (xf && (s.xfX -= n) == 0) {  // finished: the incoming instance becomes the live one
            std::memcpy(s.hp, s.hpN, sizeof s.hp);
            std::memcpy(s.lp, s.lpN, sizeof s.lp);
            for (uint32_t l = 0; l < r.laneCount; ++l) {
                std::memcpy(st[l]->hp, st[l]->nhp, sizeof st[l]->hp);
                std::memcpy(st[l]->lp, st[l]->nlp, sizeof st[l]->lp);
            }
        }
        if (ph != nullptr) {  // ABI v61: the bass sum through its FIR (low-pass or C) before the redirect and the LFE
            uint8_t *sh = sharedState(h, r);
            for (uint32_t i = 0; i < n; ++i) bt[i] = static_cast<float>(accv[i]);
            conv::process(sh + ph->offB, sh + ph->offBLane, bt, n, nullptr);
            for (uint32_t i = 0; i < n; ++i) accv[i] = static_cast<double>(bt[i]);
        }
        for (uint32_t j = 0; j < n; ++j) {
            const uint32_t i = done + j;
            double v = accv[j] * rampNext(s.redirect);
            if (lfe != nullptr) {
                double lf = bqRun(s.lfe, s.lfe2, bqRun(s.lfe, s.lfe1, static_cast<double>(lfe[i])));
                if (s.xfLfe != 0) {
                    const double ln = bqRun(s.lfeN, s.lfe2n, bqRun(s.lfeN, s.lfe1n, static_cast<double>(lfe[i])));
                    lf += (static_cast<double>(ramp - s.xfLfe + 1) * invRamp) * (ln - lf);
                    if (--s.xfLfe == 0) {
                        std::memcpy(s.lfe, s.lfeN, sizeof s.lfe);
                        s.lfe1 = s.lfe1n;
                        s.lfe2 = s.lfe2n;
                    }
                }
                v += lf * rampNext(s.lfeG);
            } else {
                if (s.xfLfe != 0 && --s.xfLfe == 0) std::memcpy(s.lfe, s.lfeN, sizeof s.lfe);  // no LFE lane: adopt the design
                rampNext(s.lfeG);
            }
            // One bass sum, then each sub's own gain, polarity and EQ. (The LFE lane may be a sub lane: it is read above.)
            const double vn = v * s.norm;
            for (uint32_t q = 0; q < s.nSubs; ++q) {
                BassSub &b = s.sub[q];
                double y = vn * (static_cast<double>(rampNext(b.g)) * static_cast<double>(rampNext(b.pol)));
                for (uint32_t k = 0; k < b.nEq; ++k) {
                    double o = bqRun(b.eq[k], b.z[k], y);
                    if (b.xf[k] != 0) {
                        const double on = bqRun(b.eqN[k], b.zN[k], y);
                        o += (static_cast<double>(ramp - b.xf[k] + 1) * invRamp) * (on - o);
                        if (--b.xf[k] == 0) {
                            std::memcpy(b.eq[k], b.eqN[k], sizeof b.eq[k]);
                            b.z[k] = b.zN[k];
                        }
                    }
                    y = o;
                }
                sub[q][i] = static_cast<float>(y);
            }
            if (clearLfe) lfe[i] = 0.0f;
        }
        done += n;
    }
    if (ph != nullptr) {  // ABI v61: each main lane through its FIR (linear-phase high-pass, or C after the IIR high-pass)
        uint8_t *sh = sharedState(h, r);
        for (uint32_t l = 0; l < r.laneCount; ++l) conv::process(sh + ph->offH, laneState(h, r, l) + ph->laneOff, ptr[l], frames, nullptr);
    }
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        for (uint32_t k = 0; k < s.nHp; ++k) bqFlush(st[l]->hp[k]);
        for (uint32_t k = 0; k < s.nLp; ++k) bqFlush(st[l]->lp[k]);
        if (s.xfX != 0) {
            for (uint32_t k = 0; k < s.nHp; ++k) bqFlush(st[l]->nhp[k]);
            for (uint32_t k = 0; k < s.nLp; ++k) bqFlush(st[l]->nlp[k]);
        }
    }
    bqFlush(s.lfe1); bqFlush(s.lfe2);
    if (s.xfLfe != 0) { bqFlush(s.lfe1n); bqFlush(s.lfe2n); }
    for (uint32_t q = 0; q < s.nSubs; ++q) {
        for (uint32_t k = 0; k < s.sub[q].nEq; ++k) {
            bqFlush(s.sub[q].z[k]);
            if (s.sub[q].xf[k] != 0) bqFlush(s.sub[q].zN[k]);
        }
    }
}

// Float in, float out, double section state: the kernel's N60CrossoverPreciseProcessSample.
inline float xoRun(const double *c, Bq &s, float in) {
    const double x = static_cast<double>(in);
    const double y = c[0] * x + s.z1;
    s.z1 = c[1] * x - c[3] * y + s.z2;
    s.z2 = c[2] * x - c[4] * y;
    return static_cast<float>(y);
}

// Blockwise: each section runs over a whole chunk before the next, so the loops carry one recursion each.
void runStereoCrossover(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    XoShared &x = *reinterpret_cast<XoShared *>(sharedState(h, r));
    XoLane &st = *reinterpret_cast<XoLane *>(laneState(h, r, 0));
    float *a = lanes[r.laneA];
    float *b = lanes[r.laneB];
    constexpr uint32_t kChunk = 256;
    float ml[kChunk], mr[kChunk], sub[kChunk];
    for (uint32_t base = 0; base < frames; base += kChunk) {
        const uint32_t len = std::min(kChunk, frames - base);
        for (uint32_t i = 0; i < len; ++i) {  // non-finite input must never reach the filter state
            float l = a[base + i], rr = b[base + i];
            if (!(std::fabs(l) <= 3.0e38f)) l = 0.0f;
            if (!(std::fabs(rr) <= 3.0e38f)) rr = 0.0f;
            ml[i] = l;
            mr[i] = rr;
            sub[i] = (l + rr) * 0.5f;
        }
        for (uint32_t k = 0; k < x.nHp; ++k) {
            for (uint32_t i = 0; i < len; ++i) ml[i] = xoRun(x.hp[k], st.hp[0][k], ml[i]);
            for (uint32_t i = 0; i < len; ++i) mr[i] = xoRun(x.hp[k], st.hp[1][k], mr[i]);
        }
        for (uint32_t k = 0; k < x.nLp; ++k) {
            for (uint32_t i = 0; i < len; ++i) sub[i] = xoRun(x.lp[k], x.lpState[k], sub[i]);
        }
        if (x.align != 0u) {
            for (uint32_t i = 0; i < len; ++i) sub[i] = xoRun(x.ap, x.apState, sub[i]);
        }
        for (uint32_t i = 0; i < len; ++i) {
            const float sb = sub[i] * x.gain;
            const float s2 = x.invert != 0u ? -sb : sb;
            if (x.mode == 1u) {
                a[base + i] = ml[i];
                b[base + i] = mr[i];
            } else if (x.mode == 2u) {
                a[base + i] = s2;
                b[base + i] = s2;
            } else {
                a[base + i] = ml[i] + s2;
                b[base + i] = mr[i] + s2;
            }
        }
    }
}

void runFracDelay(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    constexpr uint32_t mask = kFdCapacity - 1u;
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        FdLane &d = *reinterpret_cast<FdLane *>(laneState(h, r, l));
        float *buf = lanes[laneOf(r, l)];
        uint32_t wp = d.wp;
        for (uint32_t i = 0; i < frames; ++i) {
            d.ring[wp] = buf[i];
            const float x = d.ring[(wp + kFdCapacity - d.intFrames) & mask];
            float y = x;
            if (d.order != 0) {
                const uint32_t n = d.order;
                y = d.den[n] * x;
                for (uint32_t k = 1; k <= n; ++k) y += d.den[n - k] * d.inH[k - 1] - d.den[k] * d.outH[k - 1];
                for (uint32_t k = n - 1; k > 0; --k) {
                    d.inH[k] = d.inH[k - 1];
                    d.outH[k] = d.outH[k - 1];
                }
                d.inH[0] = x;
                d.outH[0] = y;
            }
            buf[i] = y;
            wp = (wp + 1u) & mask;
        }
        d.wp = wp;
    }
}

// ABI v13. Host callback stage. The live snapshot calls the host once per block and keeps the processor's effect
// (output minus input) for the incoming snapshot of a rebuild, which adds it instead of calling the host again.
// The cached effect is exact for a processor that is linear in its input; during the short rebuild crossfade it is an
// approximation for nonlinear or time-varying racks and settles exactly when the fade ends. The host owns processor
// reset; the callback sees the graph's sample rate.
// The host callback is documented (graph.h) to obey the realtime rules itself; the compiler cannot verify a function pointer.
bool callExternal(n60_external_process_fn fn, void *context, float *const *ptr, uint32_t n, uint32_t frames) N60_RT_NONBLOCKING {
    N60_RT_TRUST_BEGIN
    return fn(context, ptr, ptr, n, frames) != 0;
    N60_RT_TRUST_END
}

void runExternal(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    ExternalSlot *x = h->external;
    if (x == nullptr || paramsOf(h, r)[0] == 0.0f) return;
    const n60_external_process_fn fn = x->fn.load(std::memory_order_acquire);
    const uint32_t n = r.laneCount;
    if (fn == nullptr) return;
    if (n != x->channels || frames > x->deltaStride) {
        x->faults.fetch_add(1, std::memory_order_relaxed);  // misconfigured host: pass through, but never silently
        return;
    }
    if (h->follower != 0) {
        if (x->deltaFrames != frames) return;
        for (uint32_t k = 0; k < n; ++k) {
            float *buf = lanes[laneOf(r, k)];
            const float *d = x->delta + static_cast<size_t>(k) * x->deltaStride;
            for (uint32_t i = 0; i < frames; ++i) buf[i] += d[i];
        }
        return;
    }
    float *ptr[N60_GRAPH_MAX_CHANNELS];
    for (uint32_t k = 0; k < n; ++k) {
        ptr[k] = lanes[laneOf(r, k)];
        std::memcpy(x->delta + static_cast<size_t>(k) * x->deltaStride, ptr[k], sizeof(float) * frames);
    }
    x->calls.fetch_add(1, std::memory_order_relaxed);
    const bool ok = callExternal(fn, x->context, ptr, n, frames);
    for (uint32_t k = 0; k < n; ++k) {
        float *d = x->delta + static_cast<size_t>(k) * x->deltaStride;
        if (!ok) std::memset(ptr[k], 0, sizeof(float) * frames);
        for (uint32_t i = 0; i < frames; ++i) d[i] = ptr[k][i] - d[i];
    }
    if (!ok) x->faults.fetch_add(1, std::memory_order_relaxed);
    x->deltaFrames = frames;
}

void runMute(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float muted = paramsOf(h, r)[0];
    const uint32_t ramp = std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(0.010 * h->sampleRate)));
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        MuteLane &m = *reinterpret_cast<MuteLane *>(laneState(h, r, l));
        if (muted != m.seen) {
            m.seen = muted;
            rampSet(m.g, muted != 0.0f ? 0.0f : 1.0f, ramp);
        }
        float *buf = lanes[laneOf(r, l)];
        if (m.g.remaining == 0 && m.g.cur == 1.0f) continue;
        for (uint32_t i = 0; i < frames; ++i) buf[i] *= rampNext(m.g);
    }
}

// ABI v52 (E17 S4): TPDF dither then rounding to the 2^-(bits-1) grid, clamped to [-1, 1 - q]. Double arithmetic keeps the
// 24-bit grid exact. A block that is all zero on a lane stays zero and draws no random numbers. No allocation, no latency.
void runDither(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const int bits = static_cast<int>(paramsOf(h, r)[0]);
    const double q = std::ldexp(1.0, 1 - bits);
    const double inv = 1.0 / q;
    const double top = 1.0 - q;
    const double u24 = 1.0 / 16777216.0;
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        DitherLane &d = *reinterpret_cast<DitherLane *>(laneState(h, r, l));
        float *buf = lanes[laneOf(r, l)];
        bool any = false;
        for (uint32_t i = 0; i < frames; ++i) any = any || buf[i] != 0.0f;
        if (!any) continue;
        for (uint32_t i = 0; i < frames; ++i) {
            const double u1 = static_cast<double>(ditherNext(d) >> 8) * u24;
            const double u2 = static_cast<double>(ditherNext(d) >> 8) * u24;
            const double x = static_cast<double>(buf[i]);
            double y = std::nearbyint((x + (u1 - u2) * q) * inv) * q;
            y = y > top ? top : (y < -1.0 ? -1.0 : y);
            buf[i] = static_cast<float>(y);
        }
    }
}

// ABI v49 (E8 S13): feed-forward slow RMS limiter. Gain is min(1, level / rms), rms from the lane's own input mean square, so
// below the level the stage multiplies by nothing at all (the sample is left untouched) and above it a sustained signal
// settles at the level. No allocation; state is two doubles (16 bytes) per lane; no latency.
void runThermal(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float *p = paramsOf(h, r);
    const double target = db2lin(static_cast<double>(p[0]));
    const double a = -std::expm1(-1.0 / (static_cast<double>(p[1]) * 0.001 * h->sampleRate));
    const double k = -std::expm1(-1.0 / (0.005 * h->sampleRate));
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        ThermalLane &t = *reinterpret_cast<ThermalLane *>(laneState(h, r, l));
        float *buf = lanes[laneOf(r, l)];
        double ms = t.ms, thr = t.thr;
        double worst = 1.0;  // smallest gain applied in this block
        double last = 1.0;
        for (uint32_t i = 0; i < frames; ++i) {
            const double x = static_cast<double>(buf[i]);
            const double x2 = x * x;
            // A non-finite sample must not poison the window: it counts as the level, so the lane keeps limiting.
            ms += a * ((x2 <= 1.0e30 ? x2 : thr * thr) - ms);
            thr += k * (target - thr);
            const double thr2 = thr * thr;
            last = 1.0;
            if (ms > thr2 && x2 <= 1.0e30) {
                last = std::sqrt(thr2 / ms);
                buf[i] = static_cast<float>(x * last);
                if (last < worst) worst = last;
            }
        }
        {   // G16: the readout. -20 log10(gain), no allocation, relaxed atomics only.
            const float now = last < 1.0 ? static_cast<float>(-20.0 * std::log10(last)) : 0.0f;
            const float mx = worst < 1.0 ? static_cast<float>(-20.0 * std::log10(worst)) : 0.0f;
            t.grNowBits.store(floatToBits(now), std::memory_order_relaxed);
            if (mx > bitsToFloat(t.grMaxBits.load(std::memory_order_relaxed))) t.grMaxBits.store(floatToBits(mx), std::memory_order_relaxed);
        }
        t.ms = ms < 1.0e-24 ? 1.0e-24 : ms;  // keeps the state out of the subnormals
        t.thr = thr;
    }
}

void runInject(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    InjectShared &s = *reinterpret_cast<InjectShared *>(sharedState(h, r));
    const float *p = paramsOf(h, r);
    float *src = lanes[static_cast<uint32_t>(p[0])];
    if (s.authorised != 0) {
        if (p[2] != s.seen) {
            s.seen = p[2];
            rampSet(s.g, static_cast<float>(db2lin(p[2])), h->rampFrames);
        }
        // A rebuild holds injection at zero. The hold ends only when the host posts a different
        // re-arm revision, which it does from the ANC authorisation path; the core never re-arms itself.
        const float rev = r.paramCount > 3 ? p[3] : 0.0f;
        if (rev != s.seenRev) {
            s.seenRev = rev;
            s.held = 0;
        }
        const float want = s.held != 0 ? 0.0f : 1.0f;
        if (want != s.holdWant) {
            s.holdWant = want;
            rampSet(s.hold, want, std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(0.010 * h->sampleRate))));
        }
        float *dst = lanes[r.laneA];
        for (uint32_t i = 0; i < frames; ++i) dst[i] += src[i] * rampNext(s.g) * rampNext(s.hold);
    }
    std::memset(src, 0, sizeof(float) * frames);  // the anti-noise source never reaches an output unrouted
}

void runCapture(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    if (paramsOf(h, r)[0] == 0.0f) return;  // not authorised (ANC) or no analyser demand (taps): nothing is recorded
    CapShared &cs = *reinterpret_cast<CapShared *>(sharedState(h, r));
    const uint64_t w = cs.written.load(std::memory_order_relaxed);
    const uint32_t cap = r.capacity;
    cs.claimed.store(w + frames, std::memory_order_relaxed);
    std::atomic_thread_fence(std::memory_order_release);  // claim is visible before any slot is overwritten
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        std::atomic<uint32_t> *ring = reinterpret_cast<std::atomic<uint32_t> *>(laneState(h, r, l));
        const float *buf = lanes[laneOf(r, l)];
        uint32_t pos = static_cast<uint32_t>(w % cap);
        for (uint32_t i = 0; i < frames; ++i) {
            uint32_t bits;
            std::memcpy(&bits, &buf[i], sizeof bits);
            ring[pos].store(bits, std::memory_order_relaxed);
            if (++pos == cap) pos = 0;
        }
    }
    cs.written.store(w + frames, std::memory_order_release);
}

// ---- protection ---------------------------------------------------------------------------

constexpr uint32_t kHbTaps = 65;
constexpr float kHalfBand[kHbTaps] = {
    0.0f, -8.93785157026247e-06f, 0.0f, 8.8329163000838e-05f,
    0.0f, -0.000276868159748326f, 0.0f, 0.000625180796064176f,
    0.0f, -0.00120674594714632f, 0.0f, 0.00211986552642504f,
    0.0f, -0.00349032377425427f, 0.0f, 0.00547729190001286f,
    0.0f, -0.00828756826069623f, 0.0f, 0.0122089119142877f,
    0.0f, -0.0176878320018053f, 0.0f, 0.0255207897268248f,
    0.0f, -0.037383473403991f, 0.0f, 0.0576394659334684f,
    0.0f, -0.102387515243912f, 0.0f, 0.31705153844599f,
    0.499995782474098f,
    0.317051538445991f, 0.0f, -0.102387515243912f, 0.0f,
    0.0576394659334684f, 0.0f, -0.0373834734039911f, 0.0f,
    0.0255207897268248f, 0.0f, -0.0176878320018053f, 0.0f,
    0.0122089119142877f, 0.0f, -0.00828756826069622f, 0.0f,
    0.00547729190001286f, 0.0f, -0.00349032377425427f, 0.0f,
    0.00211986552642504f, 0.0f, -0.00120674594714632f, 0.0f,
    0.000625180796064177f, 0.0f, -0.000276868159748327f, 0.0f,
    8.83291630008379e-05f, 0.0f, -8.93785157026247e-06f, 0.0f};

// The half-band taps in window order: kHalfBandRev[j] pairs with the sample j - 63 steps from the newest, so the 64-tap
// dot product reads the history window forwards (the 65th tap is zero). E20 S3: four independent SIMD accumulators
// replace the serial float chain, in both the SIMD and scalar builds (simd::dot16), so the two agree bit for bit.
struct HalfBandRev {
    alignas(16) float t[64];
    constexpr HalfBandRev() : t{} { for (uint32_t j = 0; j < 64; ++j) t[j] = kHalfBand[63 - j]; }
};
constexpr HalfBandRev kHalfBandRev;

// E20 S4 (G15 c): the half-band's even taps are zero, so each polyphase branch is half the length.
//  - A decimating filter still takes every input into its history, but only computes the 64-tap dot product when its output
//    is kept (hbWrite then hbDot); a discarded output costs a store. The kept outputs are bit-identical to before.
//  - An interpolating filter (zero-stuffed input) keeps only its real inputs: out[0] is the centre tap on the input 16 back
//    (one multiply, equal to the old sum of one non-zero product and zeros), out[1] is a 32-tap dot over the odd taps.
inline void hbWrite(Hb &f, float in) {
    const uint32_t newest = f.w;
    f.s[newest] = in;
    f.s[newest + kHbTaps] = in;
    f.w = newest + 1 == kHbTaps ? 0u : newest + 1;
}
inline float hbDot(const Hb &f) {
    const uint32_t newest = f.w == 0 ? kHbTaps - 1 : f.w - 1;  // the sample hbWrite stored last
    return simd::dot16(f.s + newest + kHbTaps - 63u, kHalfBandRev.t, 64);
}

constexpr uint32_t kHbUp = 32;  // real inputs an interpolating half-band holds (kHbUp doubled in Hb::s)
// Odd taps in window order: kHalfBandOddRev[j] pairs with the input kHbUp - 1 - j steps old.
struct HalfBandOddRev {
    alignas(16) float t[kHbUp];
    constexpr HalfBandOddRev() : t{} { for (uint32_t j = 0; j < kHbUp; ++j) t[j] = kHalfBand[63 - 2 * j]; }
};
constexpr HalfBandOddRev kHalfBandOddRev;

inline void interp2(Hb &f, float in, float out[2]) {
    const uint32_t newest = f.w;
    f.s[newest] = in;
    f.s[newest + kHbUp] = in;
    f.w = newest + 1 == kHbUp ? 0u : newest + 1;
    const float *win = f.s + newest + 1;  // oldest .. newest (= in)
    out[0] = 2.0f * (kHalfBand[32] * win[kHbUp - 1 - 16]);
    out[1] = 2.0f * simd::dot16(win, kHalfBandOddRev.t, kHbUp);
}

constexpr float kEps = 1.0e-12f;

// The kernel's soft_clip_sample (N60Protection.c), in float, with the trim powers precomputed.
inline float clipCurve(uint32_t curve, float u, bool negative) {
    u = std::fmin(std::fmax(u, 0.0f), 1.0f);
    const float halfPi = static_cast<float>(kPi) * 0.5f;
    switch (curve) {
        case 1: return 1.0f - (1.0f - u) * (1.0f - u) * (1.0f - u);
        case 2: return std::sin(halfPi * u);
        case 3: return negative ? 1.0f - (1.0f - u) * (1.0f - u) * std::sqrt(1.0f - u) : std::sin(halfPi * u);
        default: return 2.0f * u - u * u;
    }
}

inline float softClip(const ProtCfg &c, float input) {
    const float driven = input * c.drive * (input < 0.0f ? c.trimNeg : c.trimPos);
    const float sign = driven < 0.0f ? -1.0f : 1.0f;
    const float magnitude = std::fabs(driven);
    const float linearLimited = std::fmin(magnitude, 1.0f);
    float shaped = linearLimited;
    if (magnitude > c.threshold) {
        const float headroom = std::fmax(1.0f - c.threshold, 1.0e-6f);
        const float u = (magnitude - c.threshold) / headroom;
        shaped = std::fmin(c.threshold + headroom * clipCurve(c.curve, u, sign < 0.0f), 1.0f);
    }
    const float mixed = linearLimited + (shaped - linearLimited) * c.knee;
    return sign * std::fmin(mixed, 1.0f) * c.comp;
}

// ABI v46: the release coefficient for the next high-rate sample. `limiting` is whether the look-ahead window peak is over the
// ceiling; the sustain follower moves toward it first, then the release rate is the sustain-weighted blend of the fast and
// slow rates (1 - rate is the one-pole coefficient: exact enough for time constants of tens of ms, no exp per sample).
inline double protAutoRelease(const ProtCfg &c, double &sustain, bool limiting) {
    sustain += (limiting ? c.susRise : c.susFall) * ((limiting ? 1.0 : 0.0) - sustain);
    return 1.0 - (c.relRateFast + sustain * (c.relRateSlow - c.relRateFast));
}

// The effective release time in ms for the readback; 0 when auto release is off.
inline float protEffectiveReleaseMs(const ProtCfg &c, double sustain, double rate) {
    if (!c.autoRel) return 0.0f;
    const double perSample = c.relRateFast + sustain * (c.relRateSlow - c.relRateFast);
    return static_cast<float>(1000.0 / (perSample * rate * static_cast<double>(c.factor)));
}

// One high-rate limiter sample across all lanes (the kernel's limiter step). `hp[l][off]` is lane l's sample, replaced by the
// limited one. Shared by the serial stage and the lane-parallel one (E20 S10b), so the two cannot drift apart.
inline void protLimitSample(ProtShared &sh, const ProtCfg &c, double attackStep, uint32_t n, float *const *hp, uint32_t off,
                            float *const *ring, float *val, uint64_t *idx, double &minGain) {
    const uint32_t mask = sh.cap - 1u;  // a power of two (protCapFor)
    const uint64_t seq = sh.seq;
    const uint32_t w = static_cast<uint32_t>(seq) & mask;
    float peak = 0.0f;
    for (uint32_t l = 0; l < n; ++l) {
        ring[l][w] = hp[l][off];
        peak = std::fmax(peak, std::fabs(hp[l][off]));
    }
    while (sh.count > 0) {  // deque_push
        const uint32_t tail = (sh.head + sh.count - 1u) & mask;
        if (val[tail] > peak) break;
        sh.count -= 1u;
    }
    const uint32_t ins = (sh.head + sh.count) & mask;
    val[ins] = peak;
    idx[ins] = seq;
    sh.count += 1u;
    const uint64_t outSeq = seq >= c.laHigh ? seq - c.laHigh : 0u;
    while (sh.count > 0 && idx[sh.head] < outSeq) {  // deque_remove_expired
        sh.head = (sh.head + 1u) & mask;
        sh.count -= 1u;
    }
    const float window = sh.count > 0 ? val[sh.head] : 0.0f;
    const double target = window > c.ceilLin ? static_cast<double>(c.ceilLin) / std::fmax(window, kEps) : 1.0;
    const double rel = c.autoRel ? protAutoRelease(c, sh.sustain, window > c.ceilLin) : c.relCoef;
    if (target < sh.gain) {
        sh.gain = std::fmax(target, sh.gain - attackStep);
    } else {
        sh.gain = target + rel * (sh.gain - target);
    }
    minGain = std::fmin(minGain, sh.gain);
    float safety = 0.0f;
    for (uint32_t l = 0; l < n; ++l) {
        const float delayed = seq >= c.laHigh ? ring[l][static_cast<uint32_t>(outSeq) & mask] : 0.0f;
        hp[l][off] = static_cast<float>(delayed * sh.gain);
        safety = std::fmax(safety, std::fabs(hp[l][off]));
    }
    if (safety > c.ceilLin) {
        protCountClamp(sh);
        const float sg = c.ceilLin / std::fmax(safety, kEps);
        for (uint32_t l = 0; l < n; ++l) hp[l][off] *= sg;
    }
    sh.seq = seq + 1u;
}

// E20 R3 critical path: the limiter over `count` consecutive high-rate samples (at most kProtParRow) of every lane, in three
// steps instead of one lane loop per sample. Every sample sees the same operations in the same order as protLimitSample, so
// the output and the shared state are identical; only the loops are turned inside out so each lane's row is read once, in order.
//   protGainPass: (1) the loudest lane per sample, (2) the limiter gain per sample (the window deque and the gain follower,
//     calling `perFrame(s)` before sample s so the caller can run its once-per-frame updates in the same order). Calling thread.
//   protDelayLane: (3) one lane: the look-ahead delay and the gain, in place. Lanes are independent, so these run as jobs.
//   protClampPass: (4) the safety clamp where a sample still exceeds the ceiling (needs every lane; rare).
constexpr uint32_t kProtMax = kProtParRow;
struct NoPerFrame {
    void operator()(uint32_t) const N60_RT_NONBLOCKING {}
};

template <typename PerFrame>
void protGainPass(ProtShared &sh, const ProtCfg &c, double attackStep, uint32_t n, float *const *hp, uint32_t count, float *val,
                  uint64_t *idx, double &minGain, double *gainA, PerFrame &&perFrame) N60_RT_NONBLOCKING {
    float peakA[kProtMax];
    for (uint32_t s = 0; s < count; ++s) peakA[s] = 0.0f;
    for (uint32_t l = 0; l < n; ++l) {
        const float *x = hp[l];
        for (uint32_t s = 0; s < count; ++s) peakA[s] = std::fmax(peakA[s], std::fabs(x[s]));
    }
    const uint32_t cap = sh.cap;
    const uint64_t seq0 = sh.seq;
    // The window state lives in locals for the loop (the stores to val and idx could otherwise alias the fields of `sh`);
    // `perFrame` reads sh.gain, so the gain is written back before each call (the calls are rare and cheap).
    uint32_t head = sh.head, cnt = sh.count;
    double gain = sh.gain;
    double sustain = sh.sustain;
    double minG = minGain;
    const double ceilD = static_cast<double>(c.ceilLin);
    const bool hasPerFrame = !std::is_same<std::remove_reference_t<PerFrame>, NoPerFrame>::value;
    for (uint32_t s = 0; s < count; ++s) {
        if (hasPerFrame) {
            sh.gain = gain;
            perFrame(s);
        }
        const uint64_t seq = seq0 + s;
        const float peak = peakA[s];
        while (cnt > 0) {  // deque_push
            uint32_t tail = head + cnt - 1u;
            if (tail >= cap) tail -= cap;  // head < cap and count <= cap, so one subtraction wraps
            if (val[tail] > peak) break;
            cnt -= 1u;
        }
        uint32_t ins = head + cnt;
        if (ins >= cap) ins -= cap;
        val[ins] = peak;
        idx[ins] = seq;
        cnt += 1u;
        const uint64_t outSeq = seq >= c.laHigh ? seq - c.laHigh : 0u;
        while (cnt > 0 && idx[head] < outSeq) {  // deque_remove_expired
            head = head + 1u == cap ? 0u : head + 1u;
            cnt -= 1u;
        }
        const float window = cnt > 0 ? val[head] : 0.0f;
        const double target = window > c.ceilLin ? ceilD / std::fmax(window, kEps) : 1.0;
        const double rel = c.autoRel ? protAutoRelease(c, sustain, window > c.ceilLin) : c.relCoef;
        if (target < gain) {
            gain = std::fmax(target, gain - attackStep);
        } else {
            gain = target + rel * (gain - target);
        }
        minG = std::fmin(minG, gain);
        gainA[s] = gain;
    }
    sh.head = head;
    sh.count = cnt;
    sh.gain = gain;
    sh.sustain = sustain;
    minGain = minG;
    sh.seq = seq0 + count;
}

// One lane of step (3): `x` (count samples) goes through the look-ahead delay ring and the gain; returns the lane's largest
// output magnitude (a NaN never raises it, as in the per-sample maximum).
inline float protDelayLane(const ProtCfg &c, uint32_t cap, uint64_t seq0, float *x, float *rg, uint32_t count, const double *gainA) N60_RT_NONBLOCKING {
    const uint32_t mask = cap - 1u;  // cap is a power of two (protCapFor)
    uint32_t w = static_cast<uint32_t>(seq0) & mask;
    uint32_t rd = seq0 >= c.laHigh ? static_cast<uint32_t>(seq0 - c.laHigh) & mask : 0u;
    uint64_t seq = seq0;
    float laneMax = 0.0f;
    for (uint32_t s = 0; s < count; ++s, ++seq) {
        rg[w] = x[s];
        w = w + 1u == cap ? 0u : w + 1u;
        float delayed = 0.0f;
        if (seq >= c.laHigh) {
            delayed = rg[rd];
            rd = rd + 1u == cap ? 0u : rd + 1u;
        }
        const float out = static_cast<float>(delayed * gainA[s]);
        x[s] = out;
        laneMax = std::fmax(laneMax, std::fabs(out));
    }
    return laneMax;
}

// Step (4) over rows that already hold the limited samples.
void protClampPass(ProtShared &sh, const ProtCfg &c, uint32_t n, float *const *hp, uint32_t count) N60_RT_NONBLOCKING {
    float safetyA[kProtMax];
    for (uint32_t s = 0; s < count; ++s) safetyA[s] = 0.0f;
    for (uint32_t l = 0; l < n; ++l) {
        const float *x = hp[l];
        for (uint32_t s = 0; s < count; ++s) safetyA[s] = std::fmax(safetyA[s], std::fabs(x[s]));
    }
    for (uint32_t s = 0; s < count; ++s) {
        if (safetyA[s] > c.ceilLin) {
            protCountClamp(sh);
            const float sg = c.ceilLin / std::fmax(safetyA[s], kEps);
            for (uint32_t l = 0; l < n; ++l) hp[l][s] *= sg;
        }
    }
}

// The 1 s follower of the limiter reduction on a stage without the v12 parameters (ABI v68): once per block, from the mean gain
// of its frames, so the audio loop only adds. Readback only: `riderSustained`, which feeds the rider, is not touched.
double protFollowSustained(const ProtShared &sh, double gainSum, uint32_t frames, double rate) N60_RT_NONBLOCKING {
    const double mean = frames == 0 ? 1.0 : gainSum / static_cast<double>(frames);
    const double inst = mean < 1.0 ? -20.0 * std::log10(std::fmax(mean, 1e-12)) : 0.0;
    const double held = inst + std::exp(-static_cast<double>(frames) / std::fmax(1.0, rate)) * (sh.sustainedRead - inst);
    return held < 1e-6 ? 0.0 : held;
}

inline double protGainToDb(double gain) {
    return gain < 1.0 ? std::fmax(0.0, static_cast<double>(-20.0f * std::log10(std::fmax(static_cast<float>(gain), kEps)))) : 0.0;
}

// Readback only (G184): one frame of the limiter as it would run without the gain rider, so the sustained reduction it reports
// is the one the same programme gives with the rider off. `peak` is the largest limiter window peak of the frame with the
// rider's attenuation taken out. The attack is instant, so the followed gain is never above the real limiter's; the release is
// the limiter's own, one factor of oversampling at a time.
// `lastGain` and `lastInst` are the caller's: the log is redone only when the followed gain moved (G190).
inline void protFollowPreRider(ProtShared &sh, const ProtCfg &c, float peak, double &lastGain, double &lastInst) {
    if (sh.preGain != lastGain) {
        lastGain = sh.preGain;
        lastInst = protGainToDb(sh.preGain);
    }
    const double inst = lastInst;  // of the gain as the previous frame left it, like the rider's own follower
    sh.preSustained = inst + c.riderMeasCoef * (sh.preSustained - inst);
    const float window = std::fmax(peak, sh.preWindow);
    sh.preWindow = peak;
    const bool limiting = window > c.ceilLin;
    const double target = limiting ? static_cast<double>(c.ceilLin / window) : 1.0;
    for (uint32_t k = 0; k < c.factor; ++k) {
        const double rel = c.autoRel ? protAutoRelease(c, sh.preSustain, limiting) : c.relCoef;
        sh.preGain = target < sh.preGain ? target : target + rel * (sh.preGain - target);
    }
}

// With the soft clipper on, the limiter's window holds clipped samples, which do not scale with the rider. So the frame's peak
// ahead of the clipper is clipped again without the rider and held for at least one look-ahead (two windows, no memory).
inline float protPreClippedWindow(ProtShared &sh, const ProtCfg &c, float framePeak) {
    const float x = std::fmin(framePeak, 3.0e38f);
    const float clipped = std::fmax(std::fabs(softClip(c, x)), std::fabs(softClip(c, -x)));
    if (sh.preHoldLeft == 0) {
        sh.preHoldLeft = c.laHigh / c.factor + 1u;
        sh.preHold[1] = sh.preHold[0];
        sh.preHold[0] = 0.0f;
    }
    sh.preHoldLeft -= 1u;
    sh.preHold[0] = std::fmax(sh.preHold[0], clipped);
    return std::fmax(sh.preHold[0], sh.preHold[1]);
}

// The gain rider's once-per-frame update (the kernel's update_gain_rider) from `inst`, the limiter reduction the previous frame
// left, and the start or stop of the readback-only pre-rider follower. Shared by the render and the rest step.
inline void protRiderFrame(ProtShared &sh, const ProtCfg &c, double inst, double &sustained, double &atten, double &attenMax) {
    sustained = inst + c.riderMeasCoef * (sustained - inst);
    double desired = 0.0;
    if (c.rider && c.limiter) {
        desired = std::fmin(static_cast<double>(c.riderMax), std::fmax(0.0, atten + (sustained - static_cast<double>(c.riderTarget))));
    }
    // Idle cutoff: letting go, below 1e-6 dB the rider is off (skips the lane multiply), not a denormal flush. Never while it
    // rises: a slow speed's first step at a high rate is smaller than that, so it could never start (G183).
    const bool rising = desired > atten;
    atten = desired + c.riderRespCoef * (atten - desired);
    attenMax = std::fmax(attenMax, atten);
    if (atten < 1e-6 && !rising) atten = 0.0;
    if (atten == 0.0 || !c.limiter) {
        sh.preOn = 0;
    } else if (sh.preOn == 0) {  // the rider starts: follow on from the limiter as it is
        sh.preOn = 1;
        sh.preGain = sh.gain;
        sh.preSustain = sh.sustain;
        sh.preSustained = sustained;
        sh.preWindow = sh.preHold[0] = sh.preHold[1] = 0.0f;
        sh.preHoldLeft = 0;
    }
}

// Rider and sustained-reduction readbacks of one block (ABI v68). `attenMax` is the most the rider took from any frame of it.
// Relaxed stores and bounded read-modify-writes only; nothing here feeds the audio path.
void protStoreRider(ProtShared &sh, ProtLane *const *pl, uint32_t n, const float *inPeak, double atten,
                    double attenMax) N60_RT_NONBLOCKING {
    const double sustained = sh.sustainedRead;
    const float maxDb = static_cast<float>(attenMax);
    const float undo = attenMax > 0.0 ? dbToLin(maxDb) : 1.0f;
    sh.riderNowBits.store(floatToBits(static_cast<float>(atten)), std::memory_order_relaxed);
    sh.sustainedNowBits.store(floatToBits(static_cast<float>(sustained)), std::memory_order_relaxed);
    const double ahead = sh.preOn != 0 && atten != 0.0 ? std::fmax(sustained, sh.preSustained) : sustained;
    sh.sustainedPreBits.store(floatToBits(static_cast<float>(ahead)), std::memory_order_relaxed);
    for (uint32_t l = 0; l < n; ++l) {
        protRaise(sh, *pl[l], kProtPreTp, inPeak[l] * undo);
        protRaise(sh, *pl[l], kProtRiderMax, maxDb);
    }
}

// Readbacks for the control thread at the end of a block (relaxed atomics; peaks reset by the reader).
void protEndBlock(const SnapHeader *h, ProtShared &sh, const ProtCfg &c, ProtLane *const *pl, uint32_t n, uint32_t frames,
                  const float *inPeak, const float *outPeak, double minGain, double gainSum, double sustained, double atten,
                  double attenMax) N60_RT_NONBLOCKING {
    const float grMax = minGain < 1.0 ? static_cast<float>(-20.0 * std::log10(std::fmax(minGain, 1e-12))) : 0.0f;
    const float grNow = sh.gain < 1.0 ? static_cast<float>(-20.0 * std::log10(std::fmax(sh.gain, 1e-12))) : 0.0f;
    sh.guardActive.store(c.limiter && (c.factor > 1 || c.guard) ? 1u : 0u, std::memory_order_relaxed);
    sh.effRelBits.store(floatToBits(protEffectiveReleaseMs(c, sh.sustain, h->sampleRate)), std::memory_order_relaxed);
    for (uint32_t l = 0; l < n; ++l) {
        protRaise(sh, *pl[l], kProtInTp, inPeak[l]);
        protRaise(sh, *pl[l], kProtOutTp, outPeak[l]);
        protRaise(sh, *pl[l], kProtGrMax, grMax);
        pl[l]->grNowBits.store(floatToBits(grNow), std::memory_order_relaxed);
    }
    sh.sustainedRead = c.riderCfg ? sustained : protFollowSustained(sh, gainSum, frames, h->sampleRate);
    protStoreRider(sh, pl, n, inPeak, atten, attenMax);
}

void runProtection(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float *p = paramsOf(h, r);
    ProtShared &sh = *reinterpret_cast<ProtShared *>(sharedState(h, r));
    const float wordNow = protWordValue(p, r.paramCount);
    if (sh.cfgValid == 0 || p[1] != sh.seenCeil || p[2] != sh.seenAtk || p[3] != sh.seenRel || wordNow != sh.seenWord) {
        sh.cfg = protCfg(p, h->sampleRate, r.paramCount);  // only the live parameters 1..3 can differ from the snapshot's
        sh.seenWord = wordNow;
        sh.seenCeil = p[1];
        sh.seenAtk = p[2];
        sh.seenRel = p[3];
        sh.cfgValid = 1;
    }
    const ProtCfg c = sh.cfg;
    if (c.factor == 1 && !c.limiter && !c.clipper && !(c.riderCfg && sh.riderAtten != 0.0)) {
        // Bypass: no processing, no latency. Clear the "now" readbacks so a switched-off limiter
        // never reads as active; the peaks and max reduction stay as the reader left them. What the rider holds when the
        // limiter is switched off it lets go over its own speed first (G189): until then the loop below runs with nothing in it
        // but the rider's gain, still without latency.
        sh.riderSustained = 0.0;
        sh.riderAtten = 0.0;
        sh.sustainedRead = 0.0;
        sh.preOn = 0;
        sh.guardActive.store(0u, std::memory_order_relaxed);
        sh.effRelBits.store(0u, std::memory_order_relaxed);
        sh.riderNowBits.store(0u, std::memory_order_relaxed);
        sh.sustainedNowBits.store(0u, std::memory_order_relaxed);
        sh.sustainedPreBits.store(0u, std::memory_order_relaxed);
        for (uint32_t l = 0; l < r.laneCount; ++l) {
            reinterpret_cast<ProtLane *>(laneState(h, r, l))->grNowBits.store(0u, std::memory_order_relaxed);
        }
        return;
    }
    float *val = protVal(&sh);
    uint64_t *idx = protIdx(&sh);
    const uint32_t n = r.laneCount;
    float *ptr[kMaxLanes];
    ProtLane *pl[kMaxLanes];
    float *ring[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) {
        ptr[l] = lanes[laneOf(r, l)];
        pl[l] = reinterpret_cast<ProtLane *>(laneState(h, r, l));
        ring[l] = protRing(pl[l]);
    }
    const double attackStep = 1.0 / static_cast<double>(std::max(1u, c.atkHigh));
    float hi[kMaxLanes][4];
    float inPeak[kMaxLanes] = {};   // readback peaks for this block (merged into the lane atomics at the end)
    float outPeak[kMaxLanes] = {};
    double minGain = 1.0;

    float *hp[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) hp[l] = hi[l];
    float framePeak = 0.0f, frameWindow = 0.0f;  // of the present frame, for protFollowPreRider only
    auto limitHigh = [&](uint32_t k) {  // one high-rate sample across all lanes
        protLimitSample(sh, c, attackStep, n, hp, k, ring, val, idx, minGain);
        frameWindow = std::fmax(frameWindow, val[sh.head]);  // the look-ahead window's peak: never empty after a push
    };

    // One high-rate sample: input peak (before the clipper, as the kernel measures it), clipper, limiter, output peak.
    auto procHigh = [&](uint32_t k) {
        for (uint32_t l = 0; l < n; ++l) {
            const float x = std::fabs(hi[l][k]);
            inPeak[l] = std::fmax(inPeak[l], x);
            framePeak = std::fmax(framePeak, x);
        }
        if (c.clipper) {
            for (uint32_t l = 0; l < n; ++l) hi[l][k] = softClip(c, hi[l][k]);
        }
        if (c.limiter) limitHigh(k);
        for (uint32_t l = 0; l < n; ++l) outPeak[l] = std::fmax(outPeak[l], std::fabs(hi[l][k]));
    };

    for (uint32_t l = 0; l < n; ++l) {  // non-finite input must never reach the filter or window state
        for (uint32_t i = 0; i < frames; ++i) {
            if (!(std::fabs(ptr[l][i]) <= 3.0e38f)) ptr[l][i] = 0.0f;
        }
    }
    if (!c.riderCfg) {  // a block without the rider: its state is dropped, never kept for a later one
        sh.riderAtten = 0.0;
        sh.riderSustained = 0.0;
        sh.preOn = 0;
    }
    double sustained = sh.riderSustained;
    double atten = sh.riderAtten;
    double attenMax = atten;  // readback only: the attenuation carried in still sits in the oversampler's history
    double gainSum = 0.0;     // readback only (`protFollowSustained`)
    double gainAtten = -1.0;
    float riderGain = 1.0f;
    float riderUndo = 1.0f;
    // The limiter's window holds samples the rider took more from while it lets go: at most this much more (its own exponential).
    const double undoReach = c.riderCfg ? std::exp((static_cast<double>(c.latency) + 2.0) * (1.0 - c.riderRespCoef)) : 1.0;
    double lastGain = -1.0, lastInst = 0.0;
    double preLastGain = -1.0, preLastInst = 0.0;  // the same for protFollowPreRider
    auto followPre = [&] {  // readback only
        if (sh.preOn == 0) return;
        protFollowPreRider(sh, c, c.clipper ? protPreClippedWindow(sh, c, framePeak * riderUndo) : frameWindow * riderUndo, preLastGain, preLastInst);
    };
    for (uint32_t i = 0; i < frames; ++i) {
        framePeak = frameWindow = 0.0f;
        if (c.riderCfg) {
            // The kernel's update_gain_rider, once per frame from the limiter gain as the previous frame left it.
            if (sh.gain != lastGain) {  // the log is a pure function of the gain: reuse it while the gain holds
                lastGain = sh.gain;
                lastInst = c.limiter ? protGainToDb(sh.gain) : 0.0;
            }
            protRiderFrame(sh, c, lastInst, sustained, atten, attenMax);
            if (atten != 0.0) {
                // The rider moves over seconds: redo the pow only after a 1e-4 dB change (a 1e-5 relative gain error).
                if (std::fabs(atten - gainAtten) > 1.0e-4) {
                    gainAtten = atten;
                    riderGain = dbToLin(static_cast<float>(-atten));
                    riderUndo = dbToLin(static_cast<float>(atten * undoReach + 1.0e-4));
                }
                const float g = riderGain;
                for (uint32_t l = 0; l < n; ++l) ptr[l][i] *= g;
            }
        } else {
            gainSum += c.limiter ? sh.gain : 1.0;
        }
        if (c.factor == 1) {
            for (uint32_t l = 0; l < n; ++l) hi[l][0] = ptr[l][i];
            procHigh(0);
            followPre();
            for (uint32_t l = 0; l < n; ++l) ptr[l][i] = hi[l][0];
            continue;
        }
        float l1[kMaxLanes][2];
        for (uint32_t l = 0; l < n; ++l) {
            interp2(pl[l]->up1, ptr[l][i], l1[l]);
            if (c.factor == 2) {
                hi[l][0] = l1[l][0];
                hi[l][1] = l1[l][1];
            } else {
                for (uint32_t k = 0; k < 2; ++k) {
                    float pair[2];
                    interp2(pl[l]->up2, l1[l][k], pair);
                    hi[l][2 * k] = pair[0];
                    hi[l][2 * k + 1] = pair[1];
                }
            }
        }
        if (c.factor == 2) {
            for (uint32_t k = 0; k < 2; ++k) procHigh(k);
            followPre();
            for (uint32_t k = 0; k < 2; ++k) {
                const bool emit = sh.ph1 == 0u;
                sh.ph1 ^= 1u;
                for (uint32_t l = 0; l < n; ++l) {
                    hbWrite(pl[l]->dn1, hi[l][k]);
                    if (emit) ptr[l][i] = hbDot(pl[l]->dn1);
                }
            }
            continue;
        }
        for (uint32_t k = 0; k < 4; ++k) procHigh(k);
        followPre();
        float down[kMaxLanes][2];
        uint32_t emitted = 0;
        for (uint32_t k = 0; k < 4; ++k) {
            const bool emit = sh.ph2 == 0u;
            sh.ph2 ^= 1u;
            for (uint32_t l = 0; l < n; ++l) {
                hbWrite(pl[l]->dn2, hi[l][k]);
                if (emit && emitted < 2u) down[l][emitted] = hbDot(pl[l]->dn2);
            }
            if (emit) emitted += 1u;
        }
        for (uint32_t k = 0; k < 2; ++k) {
            const bool emit = sh.ph1 == 0u;
            sh.ph1 ^= 1u;
            for (uint32_t l = 0; l < n; ++l) {
                hbWrite(pl[l]->dn1, down[l][k]);
                if (emit) ptr[l][i] = hbDot(pl[l]->dn1);
            }
        }
    }

    sh.riderSustained = sustained;
    sh.riderAtten = atten;

    protEndBlock(h, sh, c, pl, n, frames, inPeak, outPeak, minGain, gainSum, sustained, atten, attenMax);
}

// ---- protection at rest (E23 S5f) -------------------------------------------------------------

// Every sample the stage holds (half-band histories, look-ahead rings, window peaks) is zero.
bool protAudioSilent(SnapHeader *h, const StageRec &r, ProtShared &sh, const ProtCfg &c) N60_RT_NONBLOCKING {
    if (c.limiter && (sh.count > 1u || (sh.count == 1u && protVal(&sh)[sh.head] != 0.0f))) return false;
    uint32_t bits = 0;
    const auto scan = [&](const float *x, uint32_t count) {
        for (uint32_t i = 0; i < count; ++i) bits |= std::bit_cast<uint32_t>(x[i]) & 0x7fffffffu;
    };
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        ProtLane &pl = *reinterpret_cast<ProtLane *>(laneState(h, r, l));
        if (c.factor > 1) {
            for (const Hb *f : {&pl.up1, &pl.up2, &pl.dn2, &pl.dn1}) scan(f->s, 2 * kHbTaps);
        }
        if (c.limiter) scan(protRing(&pl), sh.cap);
    }
    return bits == 0;
}

// The control state over `frames` silent frames, without the lanes: the render's scalar recurrences, in its order, so the
// control state is the same as after a render. The filters, the look-ahead window and the lane writes are left out.
bool protRest(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    if (r.laneCount > kMaxLanes || frames == 0) return false;
    const float *p = paramsOf(h, r);
    ProtShared &sh = *reinterpret_cast<ProtShared *>(sharedState(h, r));
    if (sh.cfgValid == 0 || p[1] != sh.seenCeil || p[2] != sh.seenAtk || p[3] != sh.seenRel || protWordValue(p, r.paramCount) != sh.seenWord) return false;
    const ProtCfg c = sh.cfg;
    const uint32_t n = r.laneCount;
    if (c.factor == 1 && !c.limiter && !c.clipper && !(c.riderCfg && sh.riderAtten != 0.0)) return false;  // bypass: cheap as it is
    ProtLane *pl[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) {
        pl[l] = reinterpret_cast<ProtLane *>(laneState(h, r, l));
        const float *x = lanes[laneOf(r, l)];
        if (!idleInputSilent(&x, 1, frames)) return false;
    }
    if (!protAudioSilent(h, r, sh, c)) return false;
    if (!c.riderCfg) {
        sh.riderAtten = 0.0;
        sh.riderSustained = 0.0;
        sh.preOn = 0;
    }
    double sustained = sh.riderSustained;
    double atten = sh.riderAtten;
    double attenMax = atten;
    double gainSum = 0.0;
    double minGain = 1.0;
    double lastGain = -1.0, lastInst = 0.0, preLastGain = -1.0, preLastInst = 0.0;
    for (uint32_t i = 0; i < frames; ++i) {
        if (c.riderCfg) {
            if (sh.gain != lastGain) {
                lastGain = sh.gain;
                lastInst = c.limiter ? protGainToDb(sh.gain) : 0.0;
            }
            protRiderFrame(sh, c, lastInst, sustained, atten, attenMax);
        } else {
            gainSum += c.limiter ? sh.gain : 1.0;
        }
        if (c.limiter) {
            for (uint32_t k = 0; k < c.factor; ++k) {
                const double rel = c.autoRel ? protAutoRelease(c, sh.sustain, false) : c.relCoef;
                sh.gain = 1.0 + rel * (sh.gain - 1.0);  // the window peak is zero: the target is 1
                minGain = std::fmin(minGain, sh.gain);
            }
        }
        if (sh.preOn != 0) protFollowPreRider(sh, c, c.clipper ? protPreClippedWindow(sh, c, 0.0f) : 0.0f, preLastGain, preLastInst);
    }
    if (c.limiter) {  // the window: one zero peak, the newest sample's
        sh.seq += static_cast<uint64_t>(frames) * c.factor;
        protVal(&sh)[sh.head] = 0.0f;
        protIdx(&sh)[sh.head] = sh.seq - 1u;
        sh.count = 1u;
    }
    sh.riderSustained = sustained;
    sh.riderAtten = atten;
    const float silent[kMaxLanes] = {};
    protEndBlock(h, sh, c, pl, n, frames, silent, silent, minGain, gainSum, sustained, atten, attenMax);
    return true;
}

// ---- lane-parallel protection (E20 S10b, G33) ---------------------------------------------------
//
// The serial stage walks frame by frame because the limiter couples the lanes and the gain rider feeds the limiter gain back
// into the next frame's input. With no rider engaged that feedback is absent, so a chunk of at most 256 frames splits into
// three steps that give the same bits as the serial stage:
//   1. per lane (jobs): non-finite guard, half-band up-sampling, input peak, clipper -> oversampled row of the lane
//   2. calling thread: the limiter over the oversampled rows (it needs every lane's peak; the same protLimitSample)
//   3. per lane (jobs): output peak and half-band down-sampling back into the lane
// Every lane's filters see the same inputs in the same order as in the serial stage, and the lane-independent maxima do not
// depend on order, so the output and the readbacks are identical. The oversampled rows live in JobHost::protHi.
//  - allocation: none (rows are allocated with the graph). synchronisation: the two phases of jobs.hpp; step 2 runs between
//    them on the calling thread. latency, reset: as the serial stage (state is shared with it, a stage may switch between
//    the two paths from one chunk to the next). sample rate: any; channels: 2 to 64 lanes, factor 2 or 4 only.
struct ProtPar {
    SnapHeader *h;
    StageRec *r;
    ProtShared *sh;
    ProtCfg c;
    uint32_t n, frames;
    uint32_t ph1, ph2;  // half-band down-sampler phases at the start of the chunk (the same after every frame)
    float *ptr[kMaxLanes];
    ProtLane *pl[kMaxLanes];
    float *row[kMaxLanes];  // oversampled samples of the lane: frame i at [i * factor .. i * factor + factor)
    float inPeak[kMaxLanes];
    float outPeak[kMaxLanes];
    float *ring[kMaxLanes];     // look-ahead delay ring of the lane (step 2 jobs)
    float laneMax[kMaxLanes];   // largest limited sample of the lane in the chunk (step 2 jobs)
    const double *gainA;        // limiter gain per oversampled sample of the chunk
    uint64_t seq0;              // limiter sequence number of the chunk's first oversampled sample
    uint32_t cap;               // ring capacity
};

void protParUp(ProtPar &x, uint32_t l) N60_RT_NONBLOCKING {
    const ProtCfg &c = x.c;
    float *p = x.ptr[l];
    float *row = x.row[l];
    ProtLane *pl = x.pl[l];
    for (uint32_t i = 0; i < x.frames; ++i) {  // non-finite input must never reach the filter or window state
        if (!(std::fabs(p[i]) <= 3.0e38f)) p[i] = 0.0f;
    }
    float peak = 0.0f;
    for (uint32_t i = 0; i < x.frames; ++i) {
        float l1[2];
        interp2(pl->up1, p[i], l1);
        float *hi = row + size_t(i) * c.factor;
        if (c.factor == 2) {
            hi[0] = l1[0];
            hi[1] = l1[1];
        } else {
            for (uint32_t k = 0; k < 2; ++k) {
                float pair[2];
                interp2(pl->up2, l1[k], pair);
                hi[2 * k] = pair[0];
                hi[2 * k + 1] = pair[1];
            }
        }
        for (uint32_t k = 0; k < c.factor; ++k) {
            peak = std::fmax(peak, std::fabs(hi[k]));
            if (c.clipper) hi[k] = softClip(c, hi[k]);
        }
    }
    x.inPeak[l] = peak;
}

void protParDelay(ProtPar &x, uint32_t l) N60_RT_NONBLOCKING {
    x.laneMax[l] = protDelayLane(x.c, x.cap, x.seq0, x.row[l], x.ring[l], x.frames * x.c.factor, x.gainA);
}

void protParDown(ProtPar &x, uint32_t l) N60_RT_NONBLOCKING {
    const ProtCfg &c = x.c;
    float *p = x.ptr[l];
    const float *row = x.row[l];
    ProtLane *pl = x.pl[l];
    uint32_t ph1 = x.ph1, ph2 = x.ph2;
    float peak = 0.0f;
    for (uint32_t i = 0; i < x.frames; ++i) {
        const float *hi = row + size_t(i) * c.factor;
        for (uint32_t k = 0; k < c.factor; ++k) peak = std::fmax(peak, std::fabs(hi[k]));
        if (c.factor == 2) {
            for (uint32_t k = 0; k < 2; ++k) {
                const bool emit = ph1 == 0u;
                ph1 ^= 1u;
                hbWrite(pl->dn1, hi[k]);
                if (emit) p[i] = hbDot(pl->dn1);
            }
            continue;
        }
        float down[2];
        uint32_t emitted = 0;
        for (uint32_t k = 0; k < 4; ++k) {
            const bool emit = ph2 == 0u;
            ph2 ^= 1u;
            hbWrite(pl->dn2, hi[k]);
            if (emit && emitted < 2u) down[emitted] = hbDot(pl->dn2);
            if (emit) emitted += 1u;
        }
        for (uint32_t k = 0; k < 2; ++k) {
            const bool emit = ph1 == 0u;
            ph1 ^= 1u;
            hbWrite(pl->dn1, down[k]);
            if (emit) p[i] = hbDot(pl->dn1);
        }
    }
    x.outPeak[l] = peak;
}

}  // namespace

bool systemProtectionRest(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    return r.kind == N60_STAGE_PROTECTION && protRest(h, r, lanes, frames);
}

void systemProtectionJob(void *ctx, uint32_t mode, uint32_t lane) N60_RT_NONBLOCKING {
    ProtPar &x = *static_cast<ProtPar *>(ctx);
    if (mode == 1) protParUp(x, lane);
    else if (mode == 2) protParDelay(x, lane);
    else protParDown(x, lane);
}

bool systemProtectionEligible(const SnapHeader *h, const StageRec &r) {
    if (r.kind != N60_STAGE_PROTECTION || r.laneCount < 2 || r.laneCount > kMaxLanes) return false;
    const ProtCfg c = protCfg(paramsOf(h, r), h->sampleRate, r.paramCount);
    return (c.factor == 2 || c.factor == 4) && (c.limiter || c.clipper) && !(c.rider && c.limiter);
}

bool systemProtectionParallel(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames, JobHost &jobs) N60_RT_NONBLOCKING {
    if (r.kind != N60_STAGE_PROTECTION || r.laneCount < 2 || r.laneCount > kMaxLanes || jobs.protHi == nullptr) return false;
    const float *p = paramsOf(h, r);
    ProtShared &sh = *reinterpret_cast<ProtShared *>(sharedState(h, r));
    if (sh.cfgValid == 0 || p[1] != sh.seenCeil || p[2] != sh.seenAtk || p[3] != sh.seenRel || protWordValue(p, r.paramCount) != sh.seenWord) return false;  // serial refreshes it
    const ProtCfg c = sh.cfg;
    // The rider multiplies the input by a gain that follows the limiter: engaged, or able to engage, it stays serial.
    if ((c.factor != 2 && c.factor != 4) || (!c.limiter && !c.clipper) || (c.rider && c.limiter) || sh.riderAtten != 0.0) return false;
    if (!c.riderCfg && sh.riderSustained != 0.0) return false;  // serial drops it
    ProtPar x;
    x.h = h;
    x.r = &r;
    x.sh = &sh;
    x.c = c;
    x.n = r.laneCount;
    float *ring[kMaxLanes];
    float *hp[kMaxLanes];
    for (uint32_t l = 0; l < x.n; ++l) {
        x.pl[l] = reinterpret_cast<ProtLane *>(laneState(h, r, l));
        ring[l] = protRing(x.pl[l]);
        x.row[l] = jobs.protHi + size_t(l) * kProtParRow;
        x.inPeak[l] = x.outPeak[l] = 0.0f;
    }
    float *val = protVal(&sh);
    uint64_t *idx = protIdx(&sh);
    const double attackStep = 1.0 / static_cast<double>(std::max(1u, c.atkHigh));
    double minGain = 1.0;
    double sustained = sh.riderSustained;
    double lastGain = -1.0, lastInst = 0.0;
    double gainSum = 0.0;  // readback only, as in the serial stage
    float inPeak[kMaxLanes] = {}, outPeak[kMaxLanes] = {};
    double gainA[kProtParRow];
    x.gainA = gainA;
    x.cap = sh.cap;
    for (uint32_t l = 0; l < x.n; ++l) x.ring[l] = ring[l];
    for (uint32_t done = 0; done < frames;) {
        const uint32_t chunk = std::min(frames - done, kProtParChunk);
        x.frames = chunk;
        x.ph1 = sh.ph1;
        x.ph2 = sh.ph2;
        for (uint32_t l = 0; l < x.n; ++l) x.ptr[l] = lanes[laneOf(r, l)] + done;
        jobHostRunPhase(jobs, 1, &x, x.n);
        for (uint32_t l = 0; l < x.n; ++l) hp[l] = x.row[l];
        if (c.limiter) {
            x.seq0 = sh.seq;
            if (c.riderCfg) {
                protGainPass(sh, c, attackStep, x.n, hp, chunk * c.factor, val, idx, minGain, gainA, [&](uint32_t sIdx) {
                    if (sIdx % c.factor == 0) {  // the serial stage tracks the sustained reduction even while the rider is off
                        if (sh.gain != lastGain) {  // the log is a pure function of the gain: reuse it while the gain holds
                            lastGain = sh.gain;
                            lastInst = sh.gain < 1.0 ? std::fmax(0.0, static_cast<double>(-20.0f * std::log10(std::fmax(static_cast<float>(sh.gain), kEps)))) : 0.0;
                        }
                        sustained = lastInst + c.riderMeasCoef * (sustained - lastInst);
                    }
                });
            } else {
                const double gainBefore = sh.gain;
                protGainPass(sh, c, attackStep, x.n, hp, chunk * c.factor, val, idx, minGain, gainA, NoPerFrame{});
                gainSum += gainBefore;  // the serial stage adds the gain each frame starts with
                for (uint32_t i = 1; i < chunk; ++i) gainSum += gainA[i * c.factor - 1u];
            }
        } else if (c.riderCfg) {
            for (uint32_t i = 0; i < chunk; ++i) sustained = 0.0 + c.riderMeasCoef * (sustained - 0.0);
        } else {
            gainSum += static_cast<double>(chunk);
        }
        if (c.limiter) {
            jobHostRunPhase(jobs, 2, &x, x.n);  // look-ahead delay and gain, per lane
            float worst = 0.0f;
            for (uint32_t l = 0; l < x.n; ++l) worst = std::fmax(worst, x.laneMax[l]);
            if (worst > c.ceilLin) protClampPass(sh, c, x.n, hp, chunk * c.factor);  // rare: a sample still over the ceiling
        }
        jobHostRunPhase(jobs, 3, &x, x.n);
        for (uint32_t l = 0; l < x.n; ++l) {
            inPeak[l] = std::fmax(inPeak[l], x.inPeak[l]);
            outPeak[l] = std::fmax(outPeak[l], x.outPeak[l]);
        }
        done += chunk;
    }
    // sh.ph1 and sh.ph2 are unchanged: the down-samplers toggle an even number of times per frame.
    if (c.riderCfg) {
        sh.riderSustained = sustained;  // the rider attenuation stays at zero
    }
    const float grMax = minGain < 1.0 ? static_cast<float>(-20.0 * std::log10(std::fmax(minGain, 1e-12))) : 0.0f;
    const float grNow = sh.gain < 1.0 ? static_cast<float>(-20.0 * std::log10(std::fmax(sh.gain, 1e-12))) : 0.0f;
    sh.guardActive.store(c.limiter && (c.factor > 1 || c.guard) ? 1u : 0u, std::memory_order_relaxed);
    sh.effRelBits.store(floatToBits(protEffectiveReleaseMs(c, sh.sustain, h->sampleRate)), std::memory_order_relaxed);
    for (uint32_t l = 0; l < x.n; ++l) {
        protRaise(sh, *x.pl[l], kProtInTp, inPeak[l]);
        protRaise(sh, *x.pl[l], kProtOutTp, outPeak[l]);
        protRaise(sh, *x.pl[l], kProtGrMax, grMax);
        x.pl[l]->grNowBits.store(floatToBits(grNow), std::memory_order_relaxed);
    }
    sh.sustainedRead = c.riderCfg ? sustained : protFollowSustained(sh, gainSum, frames, h->sampleRate);
    sh.preOn = 0;  // nothing is ridden here
    protStoreRider(sh, x.pl, x.n, inPeak, 0.0, 0.0);
    return true;
}

namespace {

// ---- howl guard -----------------------------------------------------------------------------

void guardTrip(GuardState &g, uint32_t reason) {
    if (g.trip.load(std::memory_order_relaxed) != 0) return;
    g.rampStart = g.gain;
    g.gainTarget = 0.0f;
    g.rampRemaining = g.gain == 0.0f ? 0u : g.rampFrames;
    if (g.gain == 0.0f) g.muted.store(1, std::memory_order_release);
    g.tripFrame.store(g.framesSinceArm, std::memory_order_relaxed);
    g.tripCount.fetch_add(1, std::memory_order_relaxed);
    g.trip.store(reason, std::memory_order_release);
}

float guardGain(GuardState &g, float x) {
    if (g.rampRemaining > 0) {
        --g.rampRemaining;
        const float left = static_cast<float>(g.rampRemaining) / static_cast<float>(g.rampFrames);
        g.gain = g.gainTarget + (g.rampStart - g.gainTarget) * left;
        if (g.rampRemaining == 0 && g.gain == 0.0f) g.muted.store(1, std::memory_order_release);
    }
    return x * g.gain;
}

void guardEndBlock(GuardState &g) {
    const double out = g.outSum / g.blockFrames;
    const double ref = g.refSum / g.blockFrames;
    const bool active = out > g.floorLin;
    if (g.blocksSeen >= 2) {
        const double outGrowth = out / std::max(g.outHist[1], g.floorLin);
        const double refGrowth = std::clamp(ref / std::max(g.refHist[1], g.floorLin), 1.0, g.refAllow);
        g.growthRun = (active && outGrowth > g.growthRatio * refGrowth) ? g.growthRun + 1 : 0;
        if (g.growthRun >= g.growthBlocks) guardTrip(g, 1);
    }
    if (g.hasBaseline != 0 && g.bandCount > 0) {
        bool risen = false;
        for (uint32_t k = 0; k < N60_ANC_GUARD_BANDS; ++k) {
            risen |= g.bandSum[k] / g.bandCount > g.baseline[k] * g.errRatio;
        }
        g.errRun = (active && risen) ? g.errRun + 1 : 0;
        if (g.errRun >= g.errBlocks) guardTrip(g, 2);
    }
    g.outHist[1] = g.outHist[0];
    g.outHist[0] = out;
    g.refHist[1] = g.refHist[0];
    g.refHist[0] = ref;
    g.blocksSeen = std::min<uint32_t>(g.blocksSeen + 1, 2);
    g.outSum = g.refSum = 0.0;
    for (double &b : g.bandSum) b = 0.0;
    g.bandCount = 0;
    g.blockPos = 0;
}

void runGuard(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    GuardState &g = *reinterpret_cast<GuardState *>(sharedState(h, r));
    const float rev = paramsOf(h, r)[11];
    if (rev != g.seenRev) {
        g.seenRev = rev;
        guardArm(g);
    }
    float *anti = lanes[r.laneA];
    const float *ref = g.refLane >= 0 ? lanes[static_cast<uint32_t>(g.refLane)] : nullptr;
    const float *err = g.errLane >= 0 ? lanes[static_cast<uint32_t>(g.errLane)] : nullptr;
    const bool useError = g.hasBaseline != 0 && err != nullptr;
    for (uint32_t i = 0; i < frames; ++i) {
        float x = anti[i];
        if (!std::isfinite(x)) {
            guardTrip(g, 3);
            x = 0.0f;
        } else if (std::fabs(x) > g.ceiling) {
            guardTrip(g, 4);
            x = std::copysign(g.ceiling, x);
        }
        g.outSum += static_cast<double>(x) * x;
        if (ref != nullptr) {
            const float rf = ref[i];
            if (std::isfinite(rf)) {
                g.refSum += static_cast<double>(rf) * rf;
            } else {
                guardTrip(g, 3);
            }
        }
        if (useError) {
            float e = err[i];
            if (!std::isfinite(e)) {
                guardTrip(g, 3);
                e = 0.0f;
            }
            g.decSum += e;
            if (++g.decPos == g.decimation) {
                const double sample = g.decSum / g.decimation;
                for (uint32_t k = 0; k < N60_ANC_GUARD_BANDS; ++k) {
                    GuardBand &b = g.bands[k];
                    const double y = b.b0 * sample + b.z1;
                    b.z1 = -b.a1 * y + b.z2;
                    b.z2 = b.b2 * sample - b.a2 * y;
                    if (b.z1 > -1e-200 && b.z1 < 1e-200) b.z1 = 0;
                    if (b.z2 > -1e-200 && b.z2 < 1e-200) b.z2 = 0;
                    g.bandSum[k] += y * y;
                }
                ++g.bandCount;
                g.decPos = 0;
                g.decSum = 0.0;
            }
        }
        anti[i] = guardGain(g, x);
        ++g.framesSinceArm;
        if (++g.blockPos == g.blockFrames) guardEndBlock(g);
    }
    g.processed.fetch_add(frames, std::memory_order_relaxed);
}

}  // namespace

bool systemLaneParallel(const StageRec &r) N60_RT_NONBLOCKING { return r.kind == N60_STAGE_AMBIENT; }
void systemLanePrepare(SnapHeader *h, StageRec &r) N60_RT_NONBLOCKING { if (r.kind == N60_STAGE_AMBIENT) ambientPrepare(h, r); }
void systemLaneRun(SnapHeader *h, const StageRec &r, uint32_t laneIndex, float *buf, uint32_t frames) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_AMBIENT) ambientLane(h, r, laneIndex, buf, frames);
}
void systemLaneFinish(SnapHeader *h, StageRec &r, uint32_t frames) N60_RT_NONBLOCKING { if (r.kind == N60_STAGE_AMBIENT) ambientFinish(h, r, frames); }

void runSystem(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    switch (r.kind) {
        case N60_STAGE_AMBIENT: runAmbient(h, r, lanes, frames); break;
        case N60_STAGE_CROSSFEED: runCrossfeed(h, r, lanes, frames); break;
        case N60_STAGE_CROSSTALK: xtc::run(h, r, lanes[r.laneA], lanes[r.laneB], frames); break;
        case N60_STAGE_UPMIX: upmixstage::run(h, r, lanes, frames); break;
        case N60_STAGE_HEADPHONE: runHeadphone(h, r, lanes, frames); break;
        case N60_STAGE_PAUSE_GATE: runGate(h, r, lanes, frames); break;
        case N60_STAGE_BASS_MGMT: runBass(h, r, lanes, frames); break;
        case N60_STAGE_MUTE: runMute(h, r, lanes, frames); break;
        case N60_STAGE_THERMAL_LIMIT: runThermal(h, r, lanes, frames); break;
        case N60_STAGE_DITHER: runDither(h, r, lanes, frames); break;
        case N60_STAGE_EXTERNAL: runExternal(h, r, lanes, frames); break;
        case N60_STAGE_FRAC_DELAY: runFracDelay(h, r, lanes, frames); break;
        case N60_STAGE_STEREO_CROSSOVER: runStereoCrossover(h, r, lanes, frames); break;
        case N60_STAGE_ANC_INJECT: runInject(h, r, lanes, frames); break;
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_ANC_CAPTURE: runCapture(h, r, lanes, frames); break;
        case N60_STAGE_PROTECTION: runProtection(h, r, lanes, frames); break;
        case N60_STAGE_ANC_GUARD: runGuard(h, r, lanes, frames); break;
        default: break;
    }
}

// ---- rebuild support ---------------------------------------------------------------------------

uint64_t systemRiderCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING {
    uint64_t bytes = 0;
    if (from == nullptr || to == nullptr) return bytes;
    const StageRec *src = stages(from);
    StageRec *dst = stages(to);
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        if (dst[i].kind == N60_STAGE_AMBIENT) {  // E4 S30d (G12): biquad state, crossfades and gain ramp continue
            if (from->sampleRate != to->sampleRate) continue;
            for (uint32_t j = 0; j < from->stageCount; ++j) {
                if (src[j].kind != N60_STAGE_AMBIENT || src[j].id != dst[i].id || src[j].laneCount != dst[i].laneCount) continue;
                const AmbShared &a = *reinterpret_cast<const AmbShared *>(sharedState(from, src[j]));
                AmbShared &b = *reinterpret_cast<AmbShared *>(sharedState(to, dst[i]));
                // Sections are indexed by band, so index k is the same filter in both; the section count is topology and
                // sections beyond the shorter list start fresh. A changed parameter is picked up by runAmbient (seen).
                const uint32_t n = std::min(a.n, b.n);
                for (uint32_t k = 0; k < n; ++k) {
                    std::memcpy(b.coef[k], a.coef[k], sizeof b.coef[k]);
                    std::memcpy(b.coefN[k], a.coefN[k], sizeof b.coefN[k]);
                    std::memcpy(b.seen[k], a.seen[k], sizeof b.seen[k]);
                    b.xf[k] = a.xf[k];
                }
                for (uint32_t l = 0; l < dst[i].laneCount; ++l) {
                    const AmbLane &la = *reinterpret_cast<const AmbLane *>(laneState(from, src[j], l));
                    AmbLane &lb = *reinterpret_cast<AmbLane *>(laneState(to, dst[i], l));
                    lb.g = la.g;
                    lb.seen = la.seen;
                    for (uint32_t k = 0; k < n; ++k) {
                        lb.z[k] = la.z[k];
                        lb.zN[k] = la.zN[k];
                    }
                    bytes += sizeof(Ramp) + sizeof(float) + 2 * n * sizeof(Bq);
                }
                bytes += n * (2 * sizeof(double[5]) + sizeof(float[3]) + sizeof(uint32_t));
                break;
            }
            continue;
        }
        if (dst[i].kind == N60_STAGE_THERMAL_LIMIT) {  // ABI v50 (E8 S16 G16): the thermal window survives an unrelated rebuild
            if (from->sampleRate != to->sampleRate) continue;  // the one-pole constants are per rate
            for (uint32_t j = 0; j < from->stageCount; ++j) {
                if (src[j].kind != N60_STAGE_THERMAL_LIMIT || src[j].id != dst[i].id || src[j].laneCount != dst[i].laneCount) continue;
                for (uint32_t l = 0; l < dst[i].laneCount; ++l) {
                    const ThermalLane &ta = *reinterpret_cast<const ThermalLane *>(laneState(from, src[j], l));
                    ThermalLane &tb = *reinterpret_cast<ThermalLane *>(laneState(to, dst[i], l));
                    tb.ms = ta.ms;  // thr too: it then moves to the new level through its own 5 ms smoother
                    tb.thr = ta.thr;
                    bytes += 2 * sizeof(double);
                }
                break;
            }
            continue;
        }
        if (dst[i].kind != N60_STAGE_PROTECTION) continue;
        for (uint32_t j = 0; j < from->stageCount; ++j) {
            if (src[j].kind != N60_STAGE_PROTECTION || src[j].id != dst[i].id) continue;
            const ProtShared &a = *reinterpret_cast<const ProtShared *>(sharedState(from, src[j]));
            ProtShared &b = *reinterpret_cast<ProtShared *>(sharedState(to, dst[i]));
            b.riderSustained = a.riderSustained;
            b.riderAtten = a.riderAtten;
            // Readback only: a stage without the v12 parameters does not follow `riderSustained`, so when they come back the shown
            // sustained value restarts from there and settles within a second.
            b.sustainedRead = a.sustainedRead;
            b.preOn = a.preOn;  // readback only (G184)
            b.preGain = a.preGain;
            b.preSustain = a.preSustain;
            b.preSustained = a.preSustained;
            b.preWindow = a.preWindow;
            b.preHold[0] = a.preHold[0];
            b.preHold[1] = a.preHold[1];
            b.sustain = a.sustain;  // G67: the auto-release sustain survives an unrelated rebuild
            bytes += 9 * sizeof(double);
            break;
        }
    }
    return bytes;
}

namespace {

ProtLane *protLaneAt(SnapHeader *h, const StageRec *r, uint32_t lane) N60_RT_NONBLOCKING {
    for (uint32_t k = 0; r != nullptr && k < r->laneCount; ++k) {
        if (laneOf(*r, k) == lane) return reinterpret_cast<ProtLane *>(laneState(h, *r, k));
    }
    return nullptr;
}

void commitProtLane(ProtLane &to, ProtLane *other, bool otherHeard) N60_RT_NONBLOCKING {
    for (uint32_t w = 0; w < kProtReadings; ++w) {
        float v = to.held[w];
        if (other != nullptr && otherHeard) v = std::fmax(v, other->held[w]);
        to.held[w] = 0.0f;
        if (other != nullptr) other->held[w] = 0.0f;
        atomicMaxFloat(protReading(to, w), v);
    }
}

}  // namespace

bool coversProtectionLane(const StageRec &r, uint32_t lane) {
    for (uint32_t k = 0; k < r.laneCount; ++k) {
        if (laneOf(r, k) == lane) return true;
    }
    return false;
}

void holdProtectionReadings(SnapHeader *h, const StageRec &r, bool hold) N60_RT_NONBLOCKING {
    ProtShared &s = *reinterpret_cast<ProtShared *>(sharedState(h, r));
    s.hold = hold ? 1u : 0u;
    if (hold) s.events.begin();
    else s.events.clear();
    for (uint32_t k = 0; k < r.laneCount; ++k) {
        ProtLane &p = *reinterpret_cast<ProtLane *>(laneState(h, r, k));
        for (float &v : p.held) v = 0.0f;
    }
}

int64_t beginProtectionReadings(SnapHeader *live, const StageRec &a, const uint32_t *was, SnapHeader *next, const StageRec &r,
                                const uint32_t *now) N60_RT_NONBLOCKING {
    // One count for all lanes: the lane whose latency changes most stands for them.
    int64_t ahead = 0;
    for (uint32_t k = 0; k < r.laneCount; ++k) {
        const uint32_t lane = laneOf(r, k);
        if (!coversProtectionLane(a, lane)) continue;
        const int64_t d = static_cast<int64_t>(was[lane]) - static_cast<int64_t>(now[lane]);
        if (std::abs(d) > std::abs(ahead)) ahead = d;
    }
    reinterpret_cast<ProtShared *>(sharedState(next, r))->events.begin(reinterpret_cast<ProtShared *>(sharedState(live, a))->events, ahead);
    return std::abs(ahead);
}

void commitProtectionReadings(SnapHeader *h, const StageRec &r, SnapHeader *other, const StageRec *same, bool otherHeard,
                              uint64_t played, uint32_t frames) N60_RT_NONBLOCKING {
    ProtShared &s = *reinterpret_cast<ProtShared *>(sharedState(h, r));
    ProtShared *o = same != nullptr ? reinterpret_cast<ProtShared *>(sharedState(other, *same)) : nullptr;
    if (o != nullptr) o->events.miss(s.events, played, frames);
    const uint32_t fresh = static_cast<uint32_t>(s.events.take(o != nullptr && otherHeard ? &o->events : nullptr));
    if (fresh != 0) s.clamps.fetch_add(fresh, std::memory_order_relaxed);
    for (uint32_t k = 0; k < r.laneCount; ++k) {
        commitProtLane(*reinterpret_cast<ProtLane *>(laneState(h, r, k)), protLaneAt(other, same, laneOf(r, k)), otherHeard);
    }
}

void commitNewProtectionLanes(SnapHeader *next, const StageRec &r, const StageRec &was) N60_RT_NONBLOCKING {
    for (uint32_t k = 0; k < r.laneCount; ++k) {
        if (!coversProtectionLane(was, laneOf(r, k))) commitProtLane(*reinterpret_cast<ProtLane *>(laneState(next, r, k)), nullptr, false);
    }
}

void hearProtectionReadings(SnapHeader *live, const StageRec &was, SnapHeader *next, const StageRec &r) N60_RT_NONBLOCKING {
    reinterpret_cast<ProtShared *>(sharedState(next, r))->events.hear(reinterpret_cast<ProtShared *>(sharedState(live, was))->events);
}

uint64_t foldProtectionReadings(SnapHeader *from, const StageRec &src, SnapHeader *to, const StageRec &dst) N60_RT_NONBLOCKING {
    ProtShared &a = *reinterpret_cast<ProtShared *>(sharedState(from, src));
    ProtShared &b = *reinterpret_cast<ProtShared *>(sharedState(to, dst));
    const uint32_t events = a.clamps.exchange(0u, std::memory_order_relaxed);
    if (events != 0) b.clamps.fetch_add(events, std::memory_order_relaxed);
    b.events.follow(a.events);
    uint64_t moved = sizeof(uint32_t) + sizeof(uint64_t);
    for (uint32_t k = 0; k < dst.laneCount; ++k) {
        ProtLane *la = protLaneAt(from, &src, laneOf(dst, k));
        if (la == nullptr) continue;
        ProtLane &lb = *reinterpret_cast<ProtLane *>(laneState(to, dst, k));
        for (uint32_t w = 0; w < kProtReadings; ++w) {
            atomicMaxFloat(protReading(lb, w), bitsToFloat(protReading(*la, w).exchange(0, std::memory_order_relaxed)));
        }
        moved += kProtReadings * sizeof(uint32_t);
    }
    return moved;
}

uint32_t systemRebuildMute(SnapHeader *h, bool silentNow) N60_RT_NONBLOCKING {
    uint32_t n = 0;
    StageRec *table = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (table[i].kind != N60_STAGE_ANC_INJECT) continue;
        InjectShared &s = *reinterpret_cast<InjectShared *>(sharedState(h, table[i]));
        const float *p = paramsOf(h, table[i]);
        s.held = 1;
        // A revision already in the snapshot (or posted during the rebuild) is not a re-arm.
        s.seenRev = table[i].paramCount > 3 ? p[3] : 0.0f;
        if (silentNow) {  // the incoming instance has never been audible: start it at zero
            rampInit(s.hold, 0.0f);
            s.holdWant = 0.0f;
        }
        ++n;
    }
    return n;
}

bool protectionIdleBlocked(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    if (r.kind != N60_STAGE_PROTECTION || r.paramCount < kProtParamsV12 || paramsOf(h, r)[14] != 0.0f) return false;
    return reinterpret_cast<const ProtShared *>(bytes(h) + r.sharedOff)->riderAtten != 0.0;
}

// ---- control-thread reads ---------------------------------------------------------------------

bool readGate(SnapHeader *h, uint32_t stageId, n60_gate_readback *out) {
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        const StageRec &r = stages(h)[i];
        if (r.id != stageId || r.kind != N60_STAGE_PAUSE_GATE) continue;
        const GateShared &s = *reinterpret_cast<const GateShared *>(sharedState(h, r));
        out->gain = bitsToFloat(s.gainBits.load(std::memory_order_relaxed));
        out->open = s.openNow.load(std::memory_order_relaxed);
        out->reserved = 0;
        return true;
    }
    return false;
}

bool readProtectionDynamics(SnapHeader *h, const StageRec &r, uint32_t lane, n60_dynamics_readback *out) {
    if (r.kind != N60_STAGE_PROTECTION) return false;
    uint32_t k = 0;
    for (; k < r.laneCount; ++k) {
        if (laneOf(r, k) == lane) break;
    }
    if (k == r.laneCount) return false;
    ProtShared &sh = *reinterpret_cast<ProtShared *>(sharedState(h, r));
    ProtLane &pl = *reinterpret_cast<ProtLane *>(laneState(h, r, k));
    out->kind = r.kind;
    out->grMaxDb = bitsToFloat(pl.grMaxBits.exchange(0, std::memory_order_relaxed));
    out->grNowDb = bitsToFloat(pl.grNowBits.load(std::memory_order_relaxed));
    out->inTruePeak = bitsToFloat(pl.inTpBits.exchange(0, std::memory_order_relaxed));
    out->outTruePeak = bitsToFloat(pl.outTpBits.exchange(0, std::memory_order_relaxed));
    out->guardActive = sh.guardActive.load(std::memory_order_relaxed);
    out->reserved = sh.clamps.exchange(0u, std::memory_order_relaxed);
    out->effectiveReleaseMs = bitsToFloat(sh.effRelBits.load(std::memory_order_relaxed));
    out->riderNowDb = bitsToFloat(sh.riderNowBits.load(std::memory_order_relaxed));
    out->riderMaxDb = bitsToFloat(pl.riderMaxBits.exchange(0, std::memory_order_relaxed));
    out->sustainedNowDb = bitsToFloat(sh.sustainedNowBits.load(std::memory_order_relaxed));
    out->sustainedPreRiderDb = bitsToFloat(sh.sustainedPreBits.load(std::memory_order_relaxed));
    out->inTruePeakPreRider = bitsToFloat(pl.preTpBits.exchange(0, std::memory_order_relaxed));
    return true;
}

bool readThermalDynamics(SnapHeader *h, const StageRec &r, uint32_t lane, n60_dynamics_readback *out) {
    uint32_t k = 0;
    for (; k < r.laneCount; ++k) {
        if (laneOf(r, k) == lane) break;
    }
    if (k == r.laneCount) return false;
    ThermalLane &t = *reinterpret_cast<ThermalLane *>(laneState(h, r, k));
    out->kind = r.kind;
    out->grMaxDb = bitsToFloat(t.grMaxBits.exchange(0, std::memory_order_relaxed));
    out->grNowDb = bitsToFloat(t.grNowBits.load(std::memory_order_relaxed));
    out->inTruePeak = out->outTruePeak = 0.0f;
    out->guardActive = 0;
    out->reserved = 0;
    out->effectiveReleaseMs = 0.0f;
    return true;
}

bool readGuardStatus(const SnapHeader *h, uint32_t stageId, n60_guard_status *out) {
    const StageRec *r = findStage(h, stageId);
    if (r == nullptr || r->kind != N60_STAGE_ANC_GUARD) return false;
    const GuardState &g = *reinterpret_cast<const GuardState *>(bytes(h) + r->sharedOff);
    out->trip = g.trip.load(std::memory_order_acquire);
    out->muted = g.muted.load(std::memory_order_acquire);
    out->tripFrame = g.tripFrame.load(std::memory_order_relaxed);
    out->processedFrames = g.processed.load(std::memory_order_relaxed);
    out->tripCount = g.tripCount.load(std::memory_order_relaxed);
    return true;
}

n60_status readCapture(const SnapHeader *h, uint32_t stageId, uint32_t lane, uint64_t startSample, float *dst,
                       uint32_t frames, uint64_t *written) {
    const StageRec *r = findStage(h, stageId);
    if (r == nullptr || (r->kind != N60_STAGE_ANC_CAPTURE && !isAnalyserTap(r->kind)) || lane >= h->outputChannels) return N60_STATUS_BAD_ARGUMENT;
    uint32_t k = 0;
    for (; k < r->laneCount; ++k) {
        if (laneOf(*r, k) == lane) break;
    }
    if (k == r->laneCount) return N60_STATUS_BAD_ARGUMENT;
    const CapShared &cs = *reinterpret_cast<const CapShared *>(bytes(h) + r->sharedOff);
    const uint64_t w = cs.written.load(std::memory_order_acquire);
    if (written != nullptr) *written = w;
    if (frames == 0) return N60_STATUS_OK;
    const uint32_t cap = r->capacity;
    if (startSample + frames > w || w - startSample > cap) return N60_STATUS_UNSUPPORTED;
    const std::atomic<uint32_t> *ring =
        reinterpret_cast<const std::atomic<uint32_t> *>(bytes(h) + r->stateOff + size_t(k) * r->stateStride);
    for (uint32_t i = 0; i < frames; ++i) {
        const uint32_t bits = ring[(startSample + i) % cap].load(std::memory_order_relaxed);
        std::memcpy(&dst[i], &bits, sizeof bits);
    }
    std::atomic_thread_fence(std::memory_order_acquire);
    const uint64_t w2 = cs.claimed.load(std::memory_order_relaxed);
    if (w2 - startSample > cap) return N60_STATUS_UNSUPPORTED;  // overwritten while copying
    return N60_STATUS_OK;
}

}  // namespace n60
