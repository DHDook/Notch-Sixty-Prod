// libn60core ABI v63 dynamics restore stage (E38 S13; docs/epics/E38.md design note I7). N60_STAGE_DYN_RESTORE at rank 112
// (after the compressor and expander, before ANALYSER_TAP_DYN and METER_OUT): one linked stage on a lane mask that lifts the
// onsets (punch) and the slower contrast that limiting and fast compression removed, three bands, with a look-ahead safety
// ceiling that removes only its own lift. A fourth, fixed band above 10 kHz is never lifted (E38 G37).
//
// Derivations (public specifications; docs/PROVENANCE.md):
//  - Bands: the multiband compressor's LR4 band-pass tree (band_split.hpp; Linkwitz and Riley, JAES 1976; Lipshitz and
//    Vanderkooy, JAES 1986) with a fixed third corner at kTopHz = 10 kHz: band 0 = LP0(LP1(LP2 x)), band 1 = HP0(LP1(LP2 x)),
//    band 2 = AP0(HP1(LP2 x)), top = AP0(AP1(HP2 x)). The dry reference r = sum of the bands is the product of the corner
//    all-passes, flat in magnitude. y = sum g_b x_b + top with g_b = 10^(G_b / 20): the top band is never lifted, so at
//    Range 6 dB the content at 20 kHz rises at most 20 log10(1 + (2 - 1) / (1 + 2^4)) = 0.49 dB (LR4 low-pass branch
//    magnitude 1 / (1 + (f / fc)^4)). Below 22.2 kHz rate the third corner is left out (three bands, nothing above it).
//  - Detector per band and lane: the largest |x_b| over each control step (and the mean square), held over two buckets of
//    at least one period of the band's lowest frequency (25 ms for the low band, max(5 ms, 1 / corner) for the others) so a steady
//    tone gives a steady level; the low band's detector has an optional 2nd-order Butterworth high-pass (RBJ cookbook). Link
//    as the compressor's: p' = (1 - l) p + l max over the group; a detector-excluded lane takes the group's values.
//  - Gain law (design note point 1; Giannoulis, Massberg and Reiss, JAES 60(6), 2012, for the branching one-pole detectors
//    and the soft knee; Zolzer (ed.), DAFX 2nd ed., ch. 4, for envelope followers and expanders):
//      punch    dT = 20 log10(E_fast / E_slow), two peak envelopes with release [4] and attacks 0.25 ms and [3]; the slow
//               envelope follows the fast one (a cascade), so dT returns to 0 during a decay;
//      contrast dB = max(0, 10 log10(L_s / L_ref)), L_s a 50 ms and L_ref a [5] mean square;
//      both less a noise dead zone (owner, E38 G36): 1 dB, the low band 3 dB on dT and 2 dB on dB;
//      knee(x) = 0 (x <= 0), x^2 / (2 W) (x < W), x - W / 2, W = 3 dB; tP = min(range, knee(2 a_b dT)), tC = min(range, knee(2 a_b dB));
//      lift G = min(range, max(0, A) tP + C tC) >= 0 and soften S = -max(0, -A) tP <= 0, with Attacks A in -1..1 (Punch
//      above 0, Soften below 0: the same onsets turned down, owner 8 Dec 2026) and Contrast C in 0..1; each control scales
//      its own term so every lift, the punch rise and the peak-to-loudness ratio grow in proportion (owner, E38 G37);
//      the applied gain is G + S, each part smoothed in dB on its own (lift: 0.15 ms rise, 20 ms fall; soften: 0.15 ms
//      attack down, 20 ms recovery) because Soften can coexist with a Contrast lift;
//      G and S ease to 0 below -70 dBFS band level (smoothstep over -70..-60 dB of the linked L_s), then is smoothed in dB with
//      0.15 ms rise and 20 ms fall (the constants tuned in S13 within the plan's +/-50%; E38 Log); the linear gain,
//      interpolated from the control rate, then passes a 0.03 ms audio-rate one-pole, which keeps the images of the
//      interpolation at multiples of the control rate out of the content above 20 kHz (E38 G37).
//  - Look-ahead (design note point 3): the latency L = round(1 ms x rate) is split as M = floor(L / 8) frames by which the
//    lift leads the audio (the detectors read the bands now, the gains apply to the bands M frames ago, so an onset's
//    first peak already gets its lift; E38 G37) and Lc = L - M frames of look-ahead for the ceiling.
//  - Safety ceiling (design note point 3): d = y - r; r and d are delayed by Lc. Per frame the largest c
//    in [0, 1] with |r + c d| <= T = max(C, |r|) on every lane, C = -1 dBFS, is quantised down to q = floor(c 2^24). The
//    applied c(t) <= A(t) = floor(mean over the last Lc + 1 frames of m), m = min of q over the last Lc + 1 frames. Every
//    window of A that reaches the output sample of frame s (applied at s + Lc) covers frame s, so A(s + Lc) <= q(s): the
//    ceiling holds exactly (a final clamp to +/-T absorbs float rounding of r + c d). c falls at once to A and rises toward
//    it over 5 ms. c >= 0, so the ceiling scales the stage's whole change (lift, and any Soften beside it): the output's 1 ms RMS stays within 0.1 dB of r's or above
//    (per sample the lifted bands can sum below |r|).
//
// Realtime documentation (docs/REALTIME_RULES.md), for runRestore:
//  - allocation: none. One shared arena record holds the per-lane state, the M-frame band ring and the two Lc-frame
//    rings per lane, the ceiling's (Lc + 1)-frame min queue and boxcar, and the band scratch, sized at build.
//  - synchronisation: none. The realtime thread owns the state; parameters are live plain floats written by the mailbox at
//    block start. The readback is relaxed atomics.
//  - latency: L = round(1 ms x rate) frames on every lane of the mask.
//  - sample rate: 8 kHz to 768 kHz (tested 44.1 to 384 kHz). The detectors and gain computer run at the control rate
//    rate / D, D = max(1, round(rate / 48 kHz)); the band gains are interpolated linearly to the audio rate. Coefficients
//    and envelope states are double, designed at build and redesigned at a live edit at block start (bounded libm).
//  - channels: the 1..64 lanes of the mask, linked; split two at a time (an odd last lane pairs with a silent dummy).
//  - stack: splitPair plus splitChunk use about 12.5 KB of audio-thread stack during a corner crossfade (the double
//    input, the dummy lane and the old four bands), about 8 KB otherwise; no recursion.
//  - reset: a new snapshot starts at rest (envelopes at the floor, no lift, c = 1). Once every lane's band level is below
//    -90 dBFS at a control step (once some band has reached -90 dBFS since the last wake, or 100 ms after it) the
//    detectors return to that rest state and wait, without accumulating, for the first detector sample above -84 dBFS,
//    which starts the control grid; once the lift has been exactly 0 for Lc + 1 frames the ceiling rests too. So the
//    output does not depend on the block size, and a stage that idled resumes like one that ran silence (test_idle twin).
//    Edits of attacks, contrast, range and band amounts slew over 30 ms; a corner edit crossfades old and new bands over
//    5 ms.
#include "stages_restore.hpp"

#include "band_split.hpp"
#include "restore_ceiling.hpp"
#include "simd/simd.hpp"

#include <algorithm>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstring>
#include <new>

#include "platform/rt_libc.hpp"

namespace n60 {
namespace {

using bsplit::Bq;
using bsplit::BqState;
using bsplit::LaneState;
using bsplit::XCoef;

constexpr size_t kAlign = 16;
constexpr uint32_t kBands = 3;   // lifted bands
constexpr uint32_t kSplit = 4;   // split bands: the three lifted ones and the fixed unity band above kTopHz
constexpr uint32_t kChunk = bsplit::kChunk;
constexpr uint32_t kMaxLanes = 64;

enum RsParam : uint32_t {
    kAttacks = 0,   // -1 (soften onsets) .. +1 (punch)
    kContrast = 1,  // 0..1
    kRange = 2,
    kAttack = 3,
    kRelease = 4,
    kWindow = 5,
    kHighPass = 6,
    kLink = 7,
    kBandAmount = 8,  // 8..10
    kCorner0 = 11,
    kCorner1 = 12,
    kExcluded = 13,
    kParams = N60_RESTORE_PARAM_COUNT
};

// Fixed constants of the gain law (design note point 1; S13 may tune them within +/-50%, final values in the E38 Log).
constexpr double kFastAttackMs = 0.25;
constexpr double kShortMs = 70.0;  // E38 G48: 70 ms (was 50) for the contrast step margin
constexpr double kRiseMs = 0.15;
constexpr double kFallMs = 20.0;
constexpr double kKneeDb = 3.0;
constexpr double kPunchWeight = 2.0;     // dT and dB enter the knee weighted (E38 G48: contrast weight raised from 2 to 2.8 for the contrast-step margin; the punch weight stays 2)
constexpr double kContrastWeight = 2.8;
// Noise dead zone on dT and dB ahead of the knee (E38 G36, owner 8 Dec 2026): 1 dB on the mid and high bands; the low
// band's detector band is narrow (by default a 100 Hz high-pass under a 120 Hz corner), so its own level fluctuates more
// and its dead zone is 3 dB on dT and 2 dB on dB.
constexpr double kDeadDb = 1.0;
constexpr double kDeadLowPunchDb = 3.0;
constexpr double kDeadLowContrastDb = 2.0;
constexpr double kTopHz = 10000.0;  // fixed corner of the unity top band (E38 G37, owner 8 Dec 2026)
constexpr double kFloorDb = -70.0;
constexpr double kEaseDb = 10.0;
constexpr double kLowHoldMs = 25.0;
constexpr double kMinHoldMs = 5.0;  // shortest hold bucket (mid and high bands), so noise peaks do not read as onsets
constexpr double kSlewMs = 30.0;
constexpr double kGainSmoothMs = 0.03;    // audio-rate one-pole on the applied gain (removes control-rate images; G37)
constexpr double kGainSnap = 1.0e-9;      // the smoothed gain within this of gCur is gCur (so a rest is exactly unity)
constexpr double kXfadeMs = 5.0;
constexpr double kCeilReleaseMs = 5.0;
constexpr double kAverageS = 3.0;
constexpr double kLatencyMs = 1.0;
constexpr double kControlRate = 48000.0;
constexpr float kCeiling = 0.891250938f;  // -1 dBFS
constexpr double kPeakFloor = 1.0e-6;
constexpr double kMsFloor = 1.0e-12;
constexpr double kRestMs = 1.0e-9;         // -90 dBFS: below it on every lane and band the detectors return to rest
constexpr double kWakeSq = 4.0e-9;         // a resting stage wakes on the first detector sample above -84 dBFS
constexpr double kArmS = 0.1;              // after a wake the rest test waits for a band level above -90 dBFS, or 100 ms
constexpr double kSnapDb = 1.0e-6;         // a falling lift below this with a zero target is exactly 0
constexpr uint32_t kOne = 1u << 24;        // c = 1 in the ceiling's fixed point
constexpr double kQuant = 16777216.0;      // 2^24
constexpr double kInvQuant = 1.0 / 16777216.0;
constexpr double kMinCornerRatio = 1.4142135623730951;  // half an octave
constexpr double kMaxCornerHz = 7000.0;  // half an octave below kTopHz
constexpr double kDbToLog2 = 3.3219280948873623 / 20.0;   // log2(10) / 20
constexpr double kLog2ToDb = 6.020599913279623903511259237;  // 20 log10(2)
constexpr uint32_t kNone = 0xffffffffu;

size_t up(size_t v) { return (v + (kAlign - 1)) & ~(kAlign - 1); }
bool inR(double v, double lo, double hi) { return std::isfinite(v) && v >= lo && v <= hi; }

// One lane: both crossover states (the old one runs only during a corner crossfade), the detector high-pass, envelopes,
// holds, accumulators and the band gains.
struct RsLane {
    LaneState cur, old;
    BqState dhp;
    double fast[kBands], slow[kBands], msS[kBands], msR[kBands];
    double held[kBands], heldPrev[kBands];
    double pAcc[kBands], mAcc[kBands];
    double pLink[kBands], mLink[kBands];
    double gDb[kBands];        // the lift (>= 0), dB
    double sDb[kBands];        // the soften (<= 0), dB (negative Attacks turns onsets down)
    double gCur[kBands], gTgt[kBands], gInc[kBands];
    double gS[kBands];         // the applied gain: gCur through the audio-rate smoother
};

// Design: rebuilt from the parameters at build and at a live edit. Never carried.
struct RsDesign {
    XCoef coef;
    uint32_t sec[bsplit::kMaxCorners], apN[bsplit::kMaxCorners];
    Bq hp;
    uint32_t hpOn;
    uint32_t nSplit;  // 4 with the unity top band, 3 when kTopHz is not below 0.45 fs
    double aFast, aSlow, rel, cShort, cRef, rise, fall;
    uint32_t holdLen[kBands];
    double deadP[kBands], deadC[kBands];  // the dead zones as linear ratios: peak (20 log10) and mean-square (10 log10)
    float seen[kParams];
};

// Running state: carried across a same-rate rebuild (with the lanes, rings and ceiling arrays).
struct RsRun {
    XCoef oCoef;               // the previous crossover during a corner crossfade
    double xw;
    uint32_t xActive;
    uint32_t count;            // samples accumulated toward the next control step
    uint32_t rampPos;          // samples into the gain interpolation (D = done)
    uint32_t holdCount[kBands];
    double attacks, contrast, range, band[kBands];  // slewed
    double c;                  // ceiling gain
    uint32_t dqHead, dqCount, boxPos, frame;
    uint64_t boxSum;
    uint32_t ringPos;
    uint32_t zeroRun;          // frames with d exactly 0 on every lane
    uint32_t xPos;             // band ring position (the lift's lead)
    uint32_t resting;          // detectors at rest: no accumulation and no control steps until a sample wakes them
    uint32_t restArm;          // a band level has reached -90 dBFS since the wake (the rest test is armed)
    uint32_t awakeSteps;       // control steps since the wake (saturating at armSteps)
    double py, pr;             // 3 s output and reference power, for the average lift
    float seenCorner[2];       // the corners the running filters were designed for
};

struct RsShared {
    uint32_t W, L, D, excl;
    uint32_t M, Lc;            // L = M + Lc: the lift leads the bands by M frames, the ceiling looks Lc frames ahead
    uint32_t lanesOff, xRingOff, rRingOff, dRingOff, boxOff, dqValOff, dqIdxOff, scratchOff, tmpOff, segOff;
    double rate, fc, xStep, slewStep, ceilRel, avgCoef, gSmooth;
    uint32_t armSteps;         // kArmS in control steps
    RsDesign k;
    RsRun run;
    LaneState dummyCur, dummyOld;  // the silent partner of an odd last lane
    std::atomic<uint32_t> liftNow[kBands], liftMax[kBands], ceilNow, ceilMax, avgLift;
};
static_assert(std::atomic<uint32_t>::is_always_lock_free, "telemetry atomics must be lock free");

uint8_t *base(RsShared &S) { return reinterpret_cast<uint8_t *>(&S); }
RsLane *lanesOf(RsShared &S) { return reinterpret_cast<RsLane *>(base(S) + S.lanesOff); }
float *xRing(RsShared &S) { return reinterpret_cast<float *>(base(S) + S.xRingOff); }
float *rRing(RsShared &S) { return reinterpret_cast<float *>(base(S) + S.rRingOff); }
float *dRing(RsShared &S) { return reinterpret_cast<float *>(base(S) + S.dRingOff); }
uint32_t *boxOf(RsShared &S) { return reinterpret_cast<uint32_t *>(base(S) + S.boxOff); }
uint32_t *dqVal(RsShared &S) { return reinterpret_cast<uint32_t *>(base(S) + S.dqValOff); }
uint32_t *dqIdx(RsShared &S) { return reinterpret_cast<uint32_t *>(base(S) + S.dqIdxOff); }
float *scratchOf(RsShared &S) { return reinterpret_cast<float *>(base(S) + S.scratchOff); }
double *tmpOf(RsShared &S) { return reinterpret_cast<double *>(base(S) + S.tmpOff); }
float *segOf(RsShared &S) { return reinterpret_cast<float *>(base(S) + S.segOff); }

uint32_t latencyFor(double rate) { return std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(kLatencyMs * 1e-3 * rate))); }
uint32_t decimationFor(double rate) { return std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(rate / kControlRate))); }
// The lift's lead: L / 8 (0.125 ms) puts an onset's first peak inside its lift (the peak-to-loudness ratio rises with
// Attacks; E38 G37) while a Contrast-only lift, slower, still leaves the onset ratio within 0.5 dB.
uint32_t leadFor(uint32_t L) { return L / 8; }

// Byte layout of the shared block for W lanes at `rate`: fixed record, lanes, rings, ceiling arrays, scratch, per-lane temps.
struct Layout {
    size_t lanes, xRing, rRing, dRing, box, dqV, dqI, scratch, tmp, seg, total;
};
Layout layoutFor(uint32_t W, double rate) {
    const size_t L = latencyFor(rate), M = leadFor(uint32_t(L)), Lc = L - M;
    Layout o{};
    size_t at = up(sizeof(RsShared));
    o.lanes = at; at += up(sizeof(RsLane) * W);
    o.xRing = at; at += up(sizeof(float) * W * kSplit * M);
    o.rRing = at; at += up(sizeof(float) * W * Lc);
    o.dRing = at; at += up(sizeof(float) * W * Lc);
    o.box = at; at += up(sizeof(uint32_t) * (Lc + 1));
    o.dqV = at; at += up(sizeof(uint32_t) * (Lc + 1));
    o.dqI = at; at += up(sizeof(uint32_t) * (Lc + 1));
    o.scratch = at; at += up(sizeof(float) * W * kSplit * kChunk);
    o.tmp = at; at += up(sizeof(double) * W * 2);
    o.seg = at; at += up(sizeof(float) * W * 2 * kChunk);
    o.total = at;
    return o;
}

double poleAt(double fc, double ms) { return std::exp(-1.0 / (std::max(ms, 1.0e-3) * 1e-3 * fc)); }
double dbToLinear(double db) { return db == 0.0 ? 1.0 : std::exp2(db * kDbToLog2); }
double ratioDb(double num, double den) { return kLog2ToDb * std::log2(num / den); }  // 20 log10(num / den)

uint32_t holdSteps(double fc, double seconds) { return std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(seconds * fc))); }

void designHolds(RsShared &S, float c0, float c1) {
    S.k.holdLen[0] = holdSteps(S.fc, kLowHoldMs * 1e-3);
    S.k.holdLen[1] = holdSteps(S.fc, std::max(kMinHoldMs * 1e-3, 1.0 / std::max(double(c0), 1.0)));
    S.k.holdLen[2] = holdSteps(S.fc, std::max(kMinHoldMs * 1e-3, 1.0 / std::max(double(c1), 1.0)));
}

void designHighPass(RsShared &S, float hz) {
    S.k.hpOn = 0;
    S.k.hp = bsplit::identityBq();
    if (hz > 0.0f && bsplit::designBq(true, S.rate, double(hz), bsplit::kQ, S.k.hp)) S.k.hpOn = 1;
}

// Every design field from the parameters (build, and the first block after a carry is not needed: coefficients are the
// new snapshot's own).
void designAll(RsShared &S, const float *p) {
    for (uint32_t c = 0; c < 2; ++c) bsplit::designCorner(S.k.coef, S.k.sec[c], S.k.apN[c], false, S.rate, c, p[kCorner0 + c]);
    S.k.nSplit = kTopHz < 0.45 * S.rate ? kSplit : kBands;
    if (S.k.nSplit == kSplit) bsplit::designCorner(S.k.coef, S.k.sec[2], S.k.apN[2], false, S.rate, 2, float(kTopHz));
    designHolds(S, p[kCorner0], p[kCorner1]);
    designHighPass(S, p[kHighPass]);
    S.k.aFast = poleAt(S.fc, kFastAttackMs);
    S.k.aSlow = poleAt(S.fc, p[kAttack]);
    S.k.rel = poleAt(S.fc, p[kRelease]);
    S.k.cShort = poleAt(S.fc, kShortMs);
    S.k.cRef = poleAt(S.fc, double(p[kWindow]) * 1000.0);
    for (uint32_t b = 0; b < kBands; ++b) {
        S.k.deadP[b] = std::pow(10.0, (b == 0 ? kDeadLowPunchDb : kDeadDb) / 20.0);
        S.k.deadC[b] = std::pow(10.0, (b == 0 ? kDeadLowContrastDb : kDeadDb) / 10.0);
    }
    S.k.rise = poleAt(S.fc, kRiseMs);
    S.k.fall = poleAt(S.fc, kFallMs);
    std::memcpy(S.k.seen, p, sizeof S.k.seen);
}

// The detectors' rest state (also a fresh stage's): envelopes at the floor, holds empty, no lift, unit gains.
void restDetectors(RsShared &S) {
    RsLane *ln = lanesOf(S);
    for (uint32_t k = 0; k < S.W; ++k) {
        RsLane &l = ln[k];
        for (uint32_t b = 0; b < kBands; ++b) {
            l.fast[b] = l.slow[b] = kPeakFloor;
            l.msS[b] = l.msR[b] = kMsFloor;
            l.held[b] = l.heldPrev[b] = 0.0;
            l.pAcc[b] = l.mAcc[b] = 0.0;
            l.gDb[b] = 0.0;
            l.sDb[b] = 0.0;
            l.gCur[b] = l.gTgt[b] = l.gS[b] = 1.0;
            l.gInc[b] = 0.0;
        }
    }
    S.run.count = 0;
    S.run.resting = 1;
    S.run.restArm = 0;
    S.run.awakeSteps = 0;
    S.run.rampPos = S.D;
    for (uint32_t b = 0; b < kBands; ++b) S.run.holdCount[b] = 0;
    S.run.py = S.run.pr = 0.0;
}

// The ceiling's rest state: c = 1, an empty min queue (absent entries count as 2^24, the largest value) and a full boxcar.
void restCeiling(RsShared &S) {
    uint32_t *box = boxOf(S);
    for (uint32_t i = 0; i <= S.Lc; ++i) box[i] = kOne;
    S.run.boxSum = uint64_t(S.Lc + 1) * kOne;
    S.run.boxPos = 0;
    S.run.dqHead = S.run.dqCount = 0;
    S.run.c = 1.0;
}

void snapSlews(RsShared &S, const float *p) {
    S.run.attacks = p[kAttacks];
    S.run.contrast = p[kContrast];
    S.run.range = p[kRange];
    for (uint32_t b = 0; b < kBands; ++b) S.run.band[b] = double(p[kBandAmount + b]) * 0.01;
}

double slewTo(double cur, double target, double step) {
    if (cur < target) return std::min(target, cur + step);
    if (cur > target) return std::max(target, cur - step);
    return cur;
}

double knee(double x) {
    if (x <= 0.0) return 0.0;
    if (x < kKneeDb) return x * x / (2.0 * kKneeDb);
    return x - 0.5 * kKneeDb;
}

// The -70 to -60 dBFS ease of the gain law, in the linear domain: the mean-square level is outside the window (so the ease is
// 0 or 1) in nearly every control step, and log10 runs only inside it (E38 G40).
double ease(double msLinked) {
    constexpr double kLo = 1.0e-7;  // -70 dBFS mean square (kFloorDb)
    constexpr double kHi = 1.0e-6;  // kFloorDb + kEaseDb
    static_assert(kFloorDb == -70.0 && kEaseDb == 10.0, "ease() window bounds follow kFloorDb and kEaseDb");
    if (msLinked <= kLo) return 0.0;
    if (msLinked >= kHi) return 1.0;
    const double t = std::min(1.0, std::max(0.0, (10.0 * std::log10(msLinked) - kFloorDb) / kEaseDb));
    return t * t * (3.0 - 2.0 * t);
}

// One control step: holds, link, envelopes, gain law and the gain interpolation targets for the next D samples.
void controlStep(RsShared &S, double link) N60_RT_NONBLOCKING {
    RsLane *ln = lanesOf(S);
    const uint32_t W = S.W;
    const double invD = 1.0 / double(S.D);
    RsRun &u = S.run;
    const double slew = S.slewStep;
    // Parameter slews (spans: attacks 2, contrast 1, range 9 dB, band amounts 1.5).
    const float *p = S.k.seen;
    u.attacks = slewTo(u.attacks, p[kAttacks], 2.0 * slew);
    u.contrast = slewTo(u.contrast, p[kContrast], slew);
    u.range = slewTo(u.range, p[kRange], 9.0 * slew);
    for (uint32_t b = 0; b < kBands; ++b) u.band[b] = slewTo(u.band[b], double(p[kBandAmount + b]) * 0.01, 1.5 * slew);
    double maxP[kBands] = {0.0, 0.0, 0.0}, maxM[kBands] = {0.0, 0.0, 0.0};
    for (uint32_t k = 0; k < W; ++k) {
        RsLane &l = ln[k];
        for (uint32_t b = 0; b < kBands; ++b) {
            l.held[b] = std::max(l.held[b], l.pAcc[b]);
            l.pLink[b] = std::max(l.held[b], l.heldPrev[b]);
            l.mLink[b] = l.mAcc[b] * invD;
            l.pAcc[b] = l.mAcc[b] = 0.0;
            if (k != S.excl) {
                maxP[b] = std::max(maxP[b], l.pLink[b]);
                maxM[b] = std::max(maxM[b], l.mLink[b]);
            }
        }
    }
    const double lin = 1.0 - link;
    const double aS = S.k.aSlow, aF = S.k.aFast, rel = S.k.rel, cS = S.k.cShort, cR = S.k.cRef;
    for (uint32_t k = 0; k < W; ++k) {
        RsLane &l = ln[k];
        for (uint32_t b = 0; b < kBands; ++b) {
            const double pk = k == S.excl ? maxP[b] : lin * l.pLink[b] + link * maxP[b];
            const double ms = k == S.excl ? maxM[b] : lin * l.mLink[b] + link * maxM[b];
            l.fast[b] = std::max(kPeakFloor, pk + (pk > l.fast[b] ? aF : rel) * (l.fast[b] - pk));
            // The slow envelope follows the fast one (cascaded), so in a decay both converge and dT returns to 0.
            const double fk = l.fast[b];
            l.slow[b] = std::max(kPeakFloor, fk + (fk > l.slow[b] ? aS : rel) * (l.slow[b] - fk));
            l.msS[b] = std::max(kMsFloor, ms + cS * (l.msS[b] - ms));
            l.msR[b] = std::max(kMsFloor, ms + cR * (l.msR[b] - ms));
            // The dead zone keeps a steady signal's own level fluctuations below the knee; Attacks and Contrast scale the output, so
            // every lift (and the punch rise) grows in proportion to it.
            // Attacks > 0 lifts onsets (punch), Attacks < 0 turns them down (soften, owner 8 Dec 2026: the same dT, a negative
            // gain); Contrast lifts the level above the running level. Each term scales its own output, so every one grows
            // in proportion to its control. The lift is capped at Range together; the soften has its own smoothing state
            // (fast attack down, slow recovery) because it can coexist with a Contrast lift.
            // The dead zones compare in the linear domain, so the logs run only for a band outside them; with the ease at 0
            // (below -70 dBFS) the lift and soften are exactly 0 whatever the ratios.
            const double e = ease(l.msS[b]);
            double tP = 0.0, tC = 0.0;
            if (e != 0.0) {
                const double dT = l.fast[b] > l.slow[b] * S.k.deadP[b] ? std::max(0.0, ratioDb(l.fast[b], l.slow[b]) - (b == 0 ? kDeadLowPunchDb : kDeadDb)) : 0.0;
                const double dB = l.msS[b] > l.msR[b] * S.k.deadC[b] ? std::max(0.0, 0.5 * ratioDb(l.msS[b], l.msR[b]) - (b == 0 ? kDeadLowContrastDb : kDeadDb)) : 0.0;
                tP = std::min(u.range, knee(kPunchWeight * u.band[b] * dT));
                tC = std::min(u.range, knee(kContrastWeight * u.band[b] * dB));
            }
            const double g = e * std::min(u.range, std::max(0.0, u.attacks) * tP + u.contrast * tC);
            const double sg = -e * std::max(0.0, -u.attacks) * tP;
            double G = l.gDb[b];
            G = g + (g > G ? S.k.rise : S.k.fall) * (G - g);
            if (g == 0.0 && G < kSnapDb) G = 0.0;
            l.gDb[b] = G;
            double Sg = l.sDb[b];
            Sg = sg + (sg < Sg ? S.k.rise : S.k.fall) * (Sg - sg);
            if (sg == 0.0 && Sg > -kSnapDb) Sg = 0.0;
            l.sDb[b] = Sg;
            l.gTgt[b] = dbToLinear(G + Sg);
            l.gInc[b] = (l.gTgt[b] - l.gCur[b]) * invD;
        }
    }
    u.rampPos = 0;
    for (uint32_t b = 0; b < kBands; ++b) {
        if (++u.holdCount[b] >= S.k.holdLen[b]) {
            u.holdCount[b] = 0;
            for (uint32_t k = 0; k < W; ++k) {
                ln[k].heldPrev[b] = ln[k].held[b];
                ln[k].held[b] = 0.0;
            }
        }
    }
}

// Block-start edits: redesign what changed (bounded libm). A corner edit keeps the running filters for a 5 ms crossfade.
void applyEdits(RsShared &S, const float *p) N60_RT_NONBLOCKING {
    float *seen = S.k.seen;
    if (p[kAttack] != seen[kAttack]) S.k.aSlow = poleAt(S.fc, p[kAttack]);
    if (p[kRelease] != seen[kRelease]) S.k.rel = poleAt(S.fc, p[kRelease]);
    if (p[kWindow] != seen[kWindow]) S.k.cRef = poleAt(S.fc, double(p[kWindow]) * 1000.0);
    if (p[kHighPass] != seen[kHighPass]) {
        const float a = seen[kHighPass], b = p[kHighPass];
        designHighPass(S, b);
        // Switched on or off, or moved by more than an octave: the old filter state would ring through the new one.
        if (a == 0.0f || b == 0.0f || b > 2.0f * a || a > 2.0f * b) {
            RsLane *ln = lanesOf(S);
            for (uint32_t k = 0; k < S.W; ++k) ln[k].dhp = BqState{0, 0};
        }
    }
    // A corner edit that arrives during a running crossfade waits until it ends, then gets its own 5 ms crossfade.
    if (S.run.xActive == 0 && (p[kCorner0] != S.run.seenCorner[0] || p[kCorner1] != S.run.seenCorner[1])) {
        std::memcpy(&S.run.oCoef, &S.k.coef, sizeof S.run.oCoef);
        RsLane *ln = lanesOf(S);
        for (uint32_t k = 0; k < S.W; ++k) std::memcpy(&ln[k].old, &ln[k].cur, sizeof(LaneState));
        S.run.xw = 0.0;
        S.run.xActive = 1;
        for (uint32_t c = 0; c < 2; ++c) {
            if (p[kCorner0 + c] != S.run.seenCorner[c]) bsplit::designCorner(S.k.coef, S.k.sec[c], S.k.apN[c], false, S.rate, c, p[kCorner0 + c]);
            S.run.seenCorner[c] = p[kCorner0 + c];
        }
        designHolds(S, p[kCorner0], p[kCorner1]);
    }
    std::memcpy(seen, p, sizeof S.k.seen);
}

float *bandPtr(RsShared &S, uint32_t k, uint32_t b) { return scratchOf(S) + (size_t(k) * kSplit + b) * kChunk; }

// The band split of lanes (k, k + 1) of one chunk into the scratch, with the corner crossfade when one is running.
void splitPair(RsShared &S, float *const *lanes, const uint32_t *laneIdx, uint32_t k, uint32_t off, uint32_t cn) N60_RT_NONBLOCKING {
    RsLane *ln = lanesOf(S);
    const bool pair = k + 1 < S.W;
    const float *x0 = lanes[laneIdx[k]] + off;
    const float *x1 = pair ? lanes[laneIdx[k + 1]] + off : nullptr;
    simd::f64x2 xin[kChunk];
    for (uint32_t i = 0; i < cn; ++i) xin[i] = simd::toDouble(x0[i], pair ? x1[i] : 0.0f);
    const uint32_t n = S.k.nSplit;
    float dummy[kSplit][kChunk];
    float *bl[kSplit], *br[kSplit];
    for (uint32_t b = 0; b < n; ++b) {
        bl[b] = bandPtr(S, k, b);
        br[b] = pair ? bandPtr(S, k + 1, b) : dummy[b];
    }
    LaneState &curB = pair ? ln[k + 1].cur : S.dummyCur;
    bsplit::splitChunk(S.k.coef, ln[k].cur, curB, S.k.sec, S.k.apN, n, true, xin, cn, bl, br);
    if (S.run.xActive == 0) return;
    float oL[kSplit][kChunk], oR[kSplit][kChunk];
    float *ol[kSplit], *orr[kSplit];
    for (uint32_t b = 0; b < n; ++b) { ol[b] = oL[b]; orr[b] = oR[b]; }
    LaneState &oldB = pair ? ln[k + 1].old : S.dummyOld;
    bsplit::splitChunk(S.run.oCoef, ln[k].old, oldB, S.k.sec, S.k.apN, n, true, xin, cn, ol, orr);
    double w = S.run.xw;
    for (uint32_t i = 0; i < cn; ++i) {
        w = std::min(1.0, w + S.xStep);
        const float wf = static_cast<float>(w);
        for (uint32_t b = 0; b < n; ++b) {
            bl[b][i] = oL[b][i] + wf * (bl[b][i] - oL[b][i]);
            if (pair) br[b][i] = oR[b][i] + wf * (br[b][i] - oR[b][i]);
        }
    }
}

// Pushes q (frame `frame`) into the sliding minimum over Lc + 1 frames and the boxcar; returns A in 2^-24 units.
// The queue itself is shared with the HPR engine (restore_ceiling.hpp); the state fields stay in RsRun.
uint32_t ceilingPush(RsShared &S, uint32_t q) N60_RT_NONBLOCKING {
    RsRun &u = S.run;
    restore_ceiling::State st{u.dqHead, u.dqCount, u.boxPos, u.frame, u.boxSum};
    const uint32_t a = restore_ceiling::push(st, dqVal(S), dqIdx(S), boxOf(S), S.Lc, q);
    u.dqHead = st.dqHead;
    u.dqCount = st.dqCount;
    u.boxPos = st.boxPos;
    u.frame = st.frame;
    u.boxSum = st.boxSum;
    return a;
}

bool atRest(RsShared &S) {
    const RsLane *ln = lanesOf(S);
    for (uint32_t k = 0; k < S.W; ++k) {
        for (uint32_t b = 0; b < kBands; ++b) {
            if (!(ln[k].msS[b] < kRestMs)) return false;
        }
    }
    return true;
}

uint32_t excludedIndex(uint64_t mask, float plusOne) {
    if (plusOne == 0.0f) return kNone;
    const uint32_t ex = static_cast<uint32_t>(plusOne) - 1;
    return static_cast<uint32_t>(std::popcount(mask & ((uint64_t(1) << ex) - 1)));
}

const StageRec *findRestore(const SnapHeader *h, uint32_t id) {
    const StageRec *r = findStage(h, id);
    return r != nullptr && (r->kind == N60_STAGE_DYN_RESTORE || r->kind == N60_STAGE_DYN_RESTORE_HPR) ? r : nullptr;
}

}  // namespace

bool isRestoreKind(uint32_t kind) N60_RT_NONBLOCKING { return kind == N60_STAGE_DYN_RESTORE || kind == N60_STAGE_DYN_RESTORE_HPR; }

bool restoreParamOk(uint32_t idx, float v, double rate) {
    switch (idx) {
        case kAttacks: return inR(v, -1.0, 1.0);
        case kContrast: return inR(v, 0.0, 1.0);
        case kRange: return inR(v, 3.0, 12.0);
        case kAttack: return inR(v, 5.0, 50.0);
        case kRelease: return inR(v, 20.0, 200.0);
        case kWindow: return inR(v, 0.5, 5.0);
        case kHighPass: return v == 0.0f || (inR(v, 20.0, 300.0) && double(v) < rate * 0.45);
        case kLink: return inR(v, 0.0, 100.0);
        case kBandAmount:
        case kBandAmount + 1:
        case kBandAmount + 2: return inR(v, 0.0, 150.0);
        case kCorner0:
        case kCorner1: return inR(v, 40.0, kMaxCornerHz) && double(v) < rate * 0.45;
        case kExcluded: return inR(v, 0.0, double(kMaxLanes)) && v == std::floor(v);
        default: return false;
    }
}

n60_status validateRestoreStage(const n60_stage_desc &s, double rate, uint32_t outCh) {
    if (s.kind == N60_STAGE_DYN_RESTORE_HPR) return hprValidateStage(s, rate, outCh);
    if (!(rate >= 8000.0 && rate <= 768000.0) || !isRestoreKind(s.kind) || s.capacityFrames != 0) return N60_STATUS_BAD_ARGUMENT;
    if (s.laneMask == 0 || s.laneA != 0 || s.laneB != 0) return N60_STATUS_BAD_ARGUMENT;
    if (outCh < 64 && (s.laneMask >> outCh) != 0) return N60_STATUS_BAD_ARGUMENT;
    if (s.params == nullptr || s.paramCount != kParams) return N60_STATUS_BAD_ARGUMENT;
    for (uint32_t i = 0; i < s.paramCount; ++i) {
        if (!restoreParamOk(i, s.params[i], rate)) return N60_STATUS_BAD_ARGUMENT;
    }
    if (!(double(s.params[kCorner1]) >= double(s.params[kCorner0]) * kMinCornerRatio * (1.0 - 1.0e-6))) return N60_STATUS_BAD_ARGUMENT;
    if (s.params[kExcluded] != 0.0f) {
        const uint32_t ex = static_cast<uint32_t>(s.params[kExcluded]) - 1;
        if (ex >= 64 || ((s.laneMask >> ex) & 1u) == 0 || std::popcount(s.laneMask) < 2) return N60_STATUS_BAD_ARGUMENT;
    }
    return N60_STATUS_OK;
}

void restoreSizes(const n60_stage_desc &s, double rate, size_t &perLane, size_t &shared) {
    perLane = 0;
    if (s.kind == N60_STAGE_DYN_RESTORE_HPR) {
        shared = hprSharedBytes(s, rate);
        return;
    }
    shared = layoutFor(static_cast<uint32_t>(std::popcount(s.laneMask)), rate).total;
}

uint32_t restoreLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_DYN_RESTORE_HPR) return hprLatency(h, r);
    return std::max<uint32_t>(1u, static_cast<uint32_t>(kLatencyMs * 1e-3 * h->sampleRate + 0.5));
}

void restoreInit(SnapHeader *h, const StageRec &r) {
    if (r.kind == N60_STAGE_DYN_RESTORE_HPR) {
        hprInit(h, r);
        return;
    }
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    RsShared &S = *new (sharedState(h, r)) RsShared{};
    S.W = r.laneCount;
    S.L = latencyFor(rate);
    S.M = leadFor(S.L);
    S.Lc = S.L - S.M;
    S.D = decimationFor(rate);
    S.excl = excludedIndex(r.laneMask, p[kExcluded]);
    const Layout o = layoutFor(S.W, rate);
    S.lanesOff = static_cast<uint32_t>(o.lanes);
    S.xRingOff = static_cast<uint32_t>(o.xRing);
    S.rRingOff = static_cast<uint32_t>(o.rRing);
    S.dRingOff = static_cast<uint32_t>(o.dRing);
    S.boxOff = static_cast<uint32_t>(o.box);
    S.dqValOff = static_cast<uint32_t>(o.dqV);
    S.dqIdxOff = static_cast<uint32_t>(o.dqI);
    S.scratchOff = static_cast<uint32_t>(o.scratch);
    S.tmpOff = static_cast<uint32_t>(o.tmp);
    S.segOff = static_cast<uint32_t>(o.seg);
    S.rate = rate;
    S.fc = rate / double(S.D);
    S.xStep = 1.0 / (kXfadeMs * 1e-3 * rate);
    S.slewStep = 1.0 / (kSlewMs * 1e-3 * S.fc);
    S.ceilRel = std::exp(-1.0 / (kCeilReleaseMs * 1e-3 * rate));
    S.avgCoef = std::exp(-1.0 / (kAverageS * rate));
    S.gSmooth = std::exp(-1.0 / (kGainSmoothMs * 1e-3 * rate));
    S.armSteps = std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(kArmS * S.fc)));
    RsLane *ln = lanesOf(S);
    for (uint32_t k = 0; k < S.W; ++k) new (&ln[k]) RsLane{};
    std::memset(xRing(S), 0, sizeof(float) * S.W * kSplit * S.M);
    std::memset(rRing(S), 0, sizeof(float) * S.W * S.Lc);
    std::memset(dRing(S), 0, sizeof(float) * S.W * S.Lc);
    designAll(S, p);
    S.run.seenCorner[0] = p[kCorner0];
    S.run.seenCorner[1] = p[kCorner1];
    S.run.xw = 1.0;
    snapSlews(S, p);
    restDetectors(S);
    restCeiling(S);
}

uint64_t restoreCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING {
    uint64_t bytes = 0;
    if (from == nullptr || to == nullptr || from->sampleRate != to->sampleRate) return bytes;
    bytes += hprCarry(from, to);
    const StageRec *src = stages(from);
    StageRec *dst = stages(to);
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        if (dst[i].kind != N60_STAGE_DYN_RESTORE) continue;
        for (uint32_t j = 0; j < from->stageCount; ++j) {
            if (src[j].kind != N60_STAGE_DYN_RESTORE || src[j].id != dst[i].id) continue;
            RsShared &a = *reinterpret_cast<RsShared *>(sharedState(from, src[j]));
            RsShared &b = *reinterpret_cast<RsShared *>(sharedState(to, dst[i]));
            if (src[j].laneMask != dst[i].laneMask || a.excl != b.excl || a.W != b.W || a.L != b.L || a.D != b.D) break;
            if (a.run.seenCorner[0] != b.run.seenCorner[0] || a.run.seenCorner[1] != b.run.seenCorner[1]) break;
            // The running state continues; the coefficients stay the new snapshot's own (the same corners, so the same
            // crossover), and the slewed controls move on toward the new targets.
            b.run = a.run;
            std::memcpy(lanesOf(b), lanesOf(a), sizeof(RsLane) * b.W);
            std::memcpy(xRing(b), xRing(a), sizeof(float) * b.W * kSplit * b.M);
            std::memcpy(rRing(b), rRing(a), sizeof(float) * b.W * b.Lc);
            std::memcpy(dRing(b), dRing(a), sizeof(float) * b.W * b.Lc);
            std::memcpy(boxOf(b), boxOf(a), sizeof(uint32_t) * (b.Lc + 1));
            std::memcpy(dqVal(b), dqVal(a), sizeof(uint32_t) * (b.Lc + 1));
            std::memcpy(dqIdx(b), dqIdx(a), sizeof(uint32_t) * (b.Lc + 1));
            bytes += sizeof(RsRun) + sizeof(RsLane) * b.W + sizeof(float) * b.W * (kSplit * b.M + 2 * b.Lc) +
                     3 * sizeof(uint32_t) * (b.Lc + 1);
            for (uint32_t k = 0; k < kBands; ++k) b.liftNow[k].store(a.liftNow[k].load(std::memory_order_relaxed), std::memory_order_relaxed);
            b.avgLift.store(a.avgLift.load(std::memory_order_relaxed), std::memory_order_relaxed);
            b.ceilNow.store(a.ceilNow.load(std::memory_order_relaxed), std::memory_order_relaxed);
            break;
        }
    }
    return bytes;
}

// A run of n frames (n <= D - count, so the next control step can only fall on its last frame) of a stage that is not at
// rest, processed lane by lane (E38 G40): a lane's detectors, gains and band sums touch only its own state, so each lane
// runs the whole run before the next. Frame-level work (the control step, the ceiling's min queue and boxcar, the
// average) is a light pass over the run's per-frame results. The arithmetic and its order per lane, per frame and in
// the lane sums are those of the one-frame path below, so the output is the same.
void runSegment(RsShared &S, float *const *lanes, const uint32_t *laneIdx, const float *p, double link, uint32_t off, uint32_t i0,
                uint32_t n, double &cMin) N60_RT_NONBLOCKING {
    const uint32_t W = S.W, Lc = S.Lc, M = S.M, D = S.D;
    RsLane *ln = lanesOf(S);
    float *rr = rRing(S), *dr = dRing(S), *xr = xRing(S), *seg = segOf(S);
    RsRun &u = S.run;
    const double C = double(kCeiling);
    const double gSm = S.gSmooth;
    const bool top3 = S.k.nSplit == kSplit;
    const uint32_t rp0 = u.rampPos;
    const uint32_t nRamp = rp0 < D ? std::min(n, D - rp0) : 0u;
    const bool endsRamp = nRamp != 0 && rp0 + nRamp == D;
    const uint32_t xp0 = u.xPos;
    uint32_t qa[kChunk];
    bool za[kChunk];
    for (uint32_t j = 0; j < n; ++j) {
        qa[j] = kOne;
        za[j] = true;
    }
    for (uint32_t k = 0; k < W; ++k) {
        RsLane &l = ln[k];
        float *rS = seg + size_t(k) * 2 * kChunk, *dS = rS + kChunk;
        const float *bnd[kSplit];
        for (uint32_t b = 0; b < kSplit; ++b) bnd[b] = bandPtr(S, k, b) + i0;
        uint32_t xp = xp0;
        for (uint32_t j = 0; j < n; ++j) {
            const bool ramping = j < nRamp;
            const bool last = ramping && endsRamp && j + 1 == nRamp;
            // The bands now (for the detectors) and M frames ago (lifted): the lift leads the audio by M frames.
            float xn[kSplit];
            for (uint32_t b = 0; b < kBands; ++b) xn[b] = bnd[b][j];
            xn[3] = top3 ? bnd[3][j] : 0.0f;  // the unity band above kTopHz
            float xd[kSplit];
            if (M != 0) {
                float *slot = xr + (size_t(k) * M + xp) * kSplit;
                for (uint32_t b = 0; b < kSplit; ++b) {
                    xd[b] = slot[b];
                    slot[b] = xn[b];
                }
                xp = xp + 1 == M ? 0u : xp + 1;
            } else {
                for (uint32_t b = 0; b < kSplit; ++b) xd[b] = xn[b];
            }
            double x[kBands];
            for (uint32_t b = 0; b < kBands; ++b) {
                x[b] = static_cast<double>(xd[b]);
                if (ramping) l.gCur[b] = last ? l.gTgt[b] : l.gCur[b] + l.gInc[b];
                const double gs = l.gCur[b] + gSm * (l.gS[b] - l.gCur[b]);
                l.gS[b] = std::fabs(gs - l.gCur[b]) < kGainSnap ? l.gCur[b] : gs;
            }
            const double top = static_cast<double>(xd[3]);
            const double ref = x[0] + x[1] + x[2] + top;
            const double y = l.gS[0] * x[0] + l.gS[1] * x[1] + l.gS[2] * x[2] + top;
            const float rf = static_cast<float>(ref);
            const float df = static_cast<float>(y - ref);
            rS[j] = rf;
            dS[j] = df;
            if (df != 0.0f) {
                za[j] = false;
                const double T = std::max(C, std::fabs(double(rf)));
                const double ad = std::fabs(double(df));
                const double cl = std::min(1.0, (T - (df > 0.0f ? double(rf) : -double(rf))) / ad);
                const uint32_t ql = cl >= 1.0 ? kOne : static_cast<uint32_t>(std::max(0.0, cl) * kQuant);
                qa[j] = std::min(qa[j], ql);
            }
            // Detectors, on the bands now.
            double v0 = static_cast<double>(xn[0]);
            if (S.k.hpOn != 0) v0 = bsplit::runBqD(S.k.hp, l.dhp, v0);
            const double v[kBands] = {v0, static_cast<double>(xn[1]), static_cast<double>(xn[2])};
            for (uint32_t b = 0; b < kBands; ++b) {
                const double v2 = v[b] * v[b];
                l.pAcc[b] = std::max(l.pAcc[b], std::fabs(v[b]));
                l.mAcc[b] += v2;
            }
        }
    }
    if (M != 0) u.xPos = (xp0 + n) % M;
    u.rampPos = rp0 + nRamp;
    u.count += n;
    if (u.count == D) {
        u.count = 0;
        controlStep(S, link);
        // Hysteresis: the short (70 ms) level starts from the floor at a wake, so the rest test waits until some band has
        // reached -90 dBFS (or 100 ms have passed: material that never does gets no lift either way).
        if (u.awakeSteps < S.armSteps) ++u.awakeSteps;
        if (!atRest(S)) {
            u.restArm = 1;
        } else if (u.restArm != 0 || u.awakeSteps >= S.armSteps) {
            restDetectors(S);
            snapSlews(S, p);
        }
    }
    // Ceiling and the frame-level state, one frame at a time: A <= the c every lane allowed Lc frames ago; c falls to A
    // at once and rises toward it over 5 ms.
    double ca[kChunk];
    for (uint32_t j = 0; j < n; ++j) {
        const uint32_t A = ceilingPush(S, qa[j]);
        const double Ad = double(A) * kInvQuant;
        if (Ad < u.c) u.c = Ad;
        else u.c = A == kOne && u.c > 1.0 - 1.0e-9 ? 1.0 : Ad + S.ceilRel * (u.c - Ad);
        ca[j] = u.c;
        cMin = std::min(cMin, u.c);
        // The frame the lift has been exactly 0 for Lc + 1 frames the ceiling rests (once; zeroRun saturates there).
        const bool toRest = za[j] && u.zeroRun == Lc;
        u.zeroRun = za[j] ? (u.zeroRun > Lc ? u.zeroRun : u.zeroRun + 1) : 0u;
        if (toRest) restCeiling(S);
    }
    // The output, lane by lane: the r and d rings, delayed by Lc, with the lane sums for the average.
    double sy[kChunk], sr[kChunk];
    for (uint32_t j = 0; j < n; ++j) sy[j] = sr[j] = 0.0;
    const uint32_t pos0 = u.ringPos;
    for (uint32_t k = 0; k < W; ++k) {
        float *rk = rr + size_t(k) * Lc, *dk = dr + size_t(k) * Lc;
        const float *rS = seg + size_t(k) * 2 * kChunk, *dS = rS + kChunk;
        float *out = lanes[laneIdx[k]] + off + i0;
        uint32_t pos = pos0;
        for (uint32_t j = 0; j < n; ++j) {
            const double rD = rk[pos], dD = dk[pos];
            rk[pos] = rS[j];
            dk[pos] = dS[j];
            pos = pos + 1 == Lc ? 0u : pos + 1;
            const double T = std::max(C, std::fabs(rD));
            const double yo = dD == 0.0 ? rD : std::min(T, std::max(-T, rD + ca[j] * dD));
            out[j] = static_cast<float>(yo);
            sy[j] += yo * yo;
            sr[j] += rD * rD;
        }
    }
    u.ringPos = static_cast<uint32_t>((uint64_t(pos0) + n) % Lc);
    for (uint32_t j = 0; j < n; ++j) {
        u.py = sy[j] + S.avgCoef * (u.py - sy[j]);
        u.pr = sr[j] + S.avgCoef * (u.pr - sr[j]);
    }
}

void runRestore(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_DYN_RESTORE_HPR) {
        hprRun(h, r, lanes, frames);
        return;
    }
    const float *p = paramsOf(h, r);
    RsShared &S = *reinterpret_cast<RsShared *>(sharedState(h, r));
    applyEdits(S, p);
    const uint32_t W = S.W, Lc = S.Lc, M = S.M, D = S.D;
    uint32_t laneIdx[kMaxLanes];
    for (uint32_t k = 0; k < W; ++k) laneIdx[k] = laneOf(r, k);
    RsLane *ln = lanesOf(S);
    float *rr = rRing(S), *dr = dRing(S), *xr = xRing(S);
    double *rNow = tmpOf(S), *dNow = rNow + W;
    const double link = double(p[kLink]) * 0.01;
    const double C = double(kCeiling);
    const double gSm = S.gSmooth;
    const bool top3 = S.k.nSplit == kSplit;
    double cMin = 1.0;
    RsRun &u = S.run;
    for (uint32_t off = 0; off < frames; off += kChunk) {
        const uint32_t cn = std::min(kChunk, frames - off);
        for (uint32_t k = 0; k < W; k += 2) splitPair(S, lanes, laneIdx, k, off, cn);
        if (u.xActive != 0) {
            u.xw = std::min(1.0, u.xw + double(cn) * S.xStep);
            if (u.xw >= 1.0) u.xActive = 0;
        }
        for (uint32_t i = 0; i < cn; ++i) {
            if (u.resting == 0) {
                // Awake: lane by lane up to the next control step (or the chunk's end).
                const uint32_t n = std::min(cn - i, D - u.count);
                runSegment(S, lanes, laneIdx, p, link, off, i, n, cMin);
                i += n - 1;
                continue;
            }
            // Gains for this sample: the interpolation toward the last control step's targets (exact at its end).
            const bool ramping = u.rampPos < D;
            if (ramping) ++u.rampPos;
            const bool last = u.rampPos == D;
            uint32_t q = kOne;
            bool zero = true, wake = false;
            const uint32_t xp = u.xPos;
            for (uint32_t k = 0; k < W; ++k) {
                RsLane &l = ln[k];
                // The bands now (for the detectors) and M frames ago (lifted): the lift leads the audio by M frames.
                float xn[kSplit];
                for (uint32_t b = 0; b < kBands; ++b) xn[b] = bandPtr(S, k, b)[i];
                xn[3] = top3 ? bandPtr(S, k, 3)[i] : 0.0f;  // the unity band above kTopHz
                float xd[kSplit];
                if (M != 0) {
                    float *slot = xr + (size_t(k) * M + xp) * kSplit;
                    for (uint32_t b = 0; b < kSplit; ++b) {
                        xd[b] = slot[b];
                        slot[b] = xn[b];
                    }
                } else {
                    for (uint32_t b = 0; b < kSplit; ++b) xd[b] = xn[b];
                }
                double x[kBands];
                for (uint32_t b = 0; b < kBands; ++b) {
                    x[b] = static_cast<double>(xd[b]);
                    if (ramping) l.gCur[b] = last ? l.gTgt[b] : l.gCur[b] + l.gInc[b];
                    const double gs = l.gCur[b] + gSm * (l.gS[b] - l.gCur[b]);
                    l.gS[b] = std::fabs(gs - l.gCur[b]) < kGainSnap ? l.gCur[b] : gs;
                }
                const double top = static_cast<double>(xd[3]);
                const double ref = x[0] + x[1] + x[2] + top;
                const double y = l.gS[0] * x[0] + l.gS[1] * x[1] + l.gS[2] * x[2] + top;
                const float rf = static_cast<float>(ref);
                const float df = static_cast<float>(y - ref);
                rNow[k] = rf;
                dNow[k] = df;
                if (df != 0.0f) {
                    zero = false;
                    const double T = std::max(C, std::fabs(double(rf)));
                    const double ad = std::fabs(double(df));
                    const double cl = std::min(1.0, (T - (df > 0.0f ? double(rf) : -double(rf))) / ad);
                    const uint32_t ql = cl >= 1.0 ? kOne : static_cast<uint32_t>(std::max(0.0, cl) * kQuant);
                    q = std::min(q, ql);
                }
                // Detectors, on the bands now.
                double v0 = static_cast<double>(xn[0]);
                if (S.k.hpOn != 0) v0 = bsplit::runBqD(S.k.hp, l.dhp, v0);
                const double v[kBands] = {v0, static_cast<double>(xn[1]), static_cast<double>(xn[2])};
                for (uint32_t b = 0; b < kBands; ++b) {
                    const double v2 = v[b] * v[b];
                    wake = wake || v2 > kWakeSq;
                    l.pAcc[b] = std::max(l.pAcc[b], std::fabs(v[b]));
                    l.mAcc[b] += v2;
                }
            }
            if (M != 0) u.xPos = xp + 1 == M ? 0u : xp + 1;
            // At rest the control grid waits for the first sample above -84 dBFS, so where it starts depends only on the
            // signal (not on the block size, nor on how long the graph's idle skip held the stage).
            if (u.resting != 0 && !wake) {
                for (uint32_t k = 0; k < W; ++k) {
                    for (uint32_t b = 0; b < kBands; ++b) ln[k].pAcc[b] = ln[k].mAcc[b] = 0.0;
                }
            } else {
                if (u.resting != 0) {
                    u.resting = 0;
                    snapSlews(S, p);  // an edit made at rest applies at once
                }
                if (++u.count == D) {
                    u.count = 0;
                    controlStep(S, link);
                    // Hysteresis: the short (70 ms) level starts from the floor at a wake, so the rest test waits until some band
                    // has reached -90 dBFS (or 100 ms have passed: material that never does gets no lift either way).
                    if (u.awakeSteps < S.armSteps) ++u.awakeSteps;
                    if (!atRest(S)) {
                        u.restArm = 1;
                    } else if (u.restArm != 0 || u.awakeSteps >= S.armSteps) {
                        restDetectors(S);
                        snapSlews(S, p);
                    }
                }
            }
            // Ceiling: A <= the c every lane allowed Lc frames ago; c falls to A at once and rises toward it over 5 ms.
            const uint32_t A = ceilingPush(S, q);
            const double Ad = double(A) * kInvQuant;
            if (Ad < u.c) u.c = Ad;
            else u.c = A == kOne && u.c > 1.0 - 1.0e-9 ? 1.0 : Ad + S.ceilRel * (u.c - Ad);
            const double c = u.c;
            cMin = std::min(cMin, c);
            double sy = 0.0, sr = 0.0;
            const uint32_t pos = u.ringPos;
            for (uint32_t k = 0; k < W; ++k) {
                float *rk = rr + size_t(k) * Lc, *dk = dr + size_t(k) * Lc;
                const double rD = rk[pos], dD = dk[pos];
                rk[pos] = static_cast<float>(rNow[k]);
                dk[pos] = static_cast<float>(dNow[k]);
                const double T = std::max(C, std::fabs(rD));
                const double yo = dD == 0.0 ? rD : std::min(T, std::max(-T, rD + c * dD));
                lanes[laneIdx[k]][off + i] = static_cast<float>(yo);
                sy += yo * yo;
                sr += rD * rD;
            }
            u.ringPos = pos + 1 == Lc ? 0u : pos + 1;
            // The frame the lift has been exactly 0 for Lc + 1 frames the ceiling rests (once; zeroRun saturates there).
            const bool toRest = zero && u.zeroRun == Lc;
            u.zeroRun = zero ? (u.zeroRun > Lc ? u.zeroRun : u.zeroRun + 1) : 0u;
            if (toRest) restCeiling(S);
            u.py = sy + S.avgCoef * (u.py - sy);
            u.pr = sr + S.avgCoef * (u.pr - sr);
        }
    }
    // Telemetry (relaxed): the largest lift per band over the lanes, the ceiling's cut of it, and the average lift.
    float maxLift = 0.0f;
    for (uint32_t b = 0; b < kBands; ++b) {
        // liftNow: the lane's total (lift + soften) of the largest magnitude; liftMax: the largest lift alone (G59), so a
        // lane that is softening never lowers or raises it.
        double g = 0.0, lift = 0.0;
        for (uint32_t k = 0; k < W; ++k) {
            const double t = ln[k].gDb[b] + ln[k].sDb[b];
            if (std::fabs(t) > std::fabs(g)) g = t;
            lift = std::max(lift, ln[k].gDb[b]);
        }
        const float gf = static_cast<float>(g);
        maxLift = std::max(maxLift, std::max(0.0f, gf));
        S.liftNow[b].store(floatToBits(gf), std::memory_order_relaxed);
        atomicMaxFloat(S.liftMax[b], static_cast<float>(lift));
    }
    const float cut = static_cast<float>((1.0 - cMin) * double(maxLift));
    S.ceilNow.store(floatToBits(cut), std::memory_order_relaxed);
    atomicMaxFloat(S.ceilMax, cut);
    const float avg = u.pr > 1.0e-12 && u.py > 0.0 ? static_cast<float>(10.0 * std::log10(u.py / u.pr)) : 0.0f;
    S.avgLift.store(floatToBits(avg), std::memory_order_relaxed);
}

n60_status validateRestoreParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_DYN_RESTORE_HPR) return hprValidateParam(h, r, idx, value);
    if (idx >= r.paramCount || !restoreParamOk(idx, value, h->sampleRate)) return N60_STATUS_BAD_ARGUMENT;
    if (idx == kCorner0 || idx == kCorner1) {
        // The corners stay ascending by half an octave, as at build.
        const float *p = paramsOf(h, r);
        const double c0 = idx == kCorner0 ? double(value) : double(p[kCorner0]);
        const double c1 = idx == kCorner1 ? double(value) : double(p[kCorner1]);
        if (!(c1 >= c0 * kMinCornerRatio * (1.0 - 1.0e-6))) return N60_STATUS_BAD_ARGUMENT;
    }
    return idx == kExcluded ? N60_STATUS_UNSUPPORTED : N60_STATUS_OK;
}

RestoreIdle restoreIdle(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    const float *p = paramsOf(h, r);
    return RestoreIdle{restoreLatency(h, r), std::min(p[kCorner0], p[kCorner1]), p[kHighPass]};
}

bool readRestore(const SnapHeader *h, uint32_t stageId, n60_restore_readback *out) {
    const StageRec *r = findRestore(h, stageId);
    if (r == nullptr) return false;
    if (r->kind == N60_STAGE_DYN_RESTORE_HPR) return hprRead(h, *r, out);
    out->engineKind = 0;
    out->contrastGainDb = out->shareHarmonicDb = out->sharePercussiveDb = out->shareResidualDb = 0.0f;
    RsShared &S = *reinterpret_cast<RsShared *>(sharedState(const_cast<SnapHeader *>(h), *r));
    for (uint32_t b = 0; b < kBands; ++b) {
        out->liftNowDb[b] = bitsToFloat(S.liftNow[b].load(std::memory_order_relaxed));
        out->liftMaxDb[b] = bitsToFloat(S.liftMax[b].exchange(0, std::memory_order_relaxed));
    }
    out->ceilingNowDb = bitsToFloat(S.ceilNow.load(std::memory_order_relaxed));
    out->ceilingMaxDb = bitsToFloat(S.ceilMax.exchange(0, std::memory_order_relaxed));
    out->averageLiftDb = bitsToFloat(S.avgLift.load(std::memory_order_relaxed));
    out->latencyFrames = S.L;
    return true;
}

}  // namespace n60

extern "C" {

void n60_restore_default_settings(n60_restore_settings *out) {
    if (out == nullptr) return;
    *out = n60_restore_settings{};
    out->structSize = sizeof(n60_restore_settings);
    out->attacks = 0.25f;
    out->contrast = 0.25f;
    out->rangeDb = 6.0f;
    out->punchAttackMs = 25.0f;
    out->punchReleaseMs = 60.0f;
    out->contrastWindowS = 1.5f;
    out->detectorHighPassHz = 100.0f;
    out->linkPercent = 100.0f;
    for (float &b : out->bandAmountPercent) b = 100.0f;
    out->cornerHz[0] = 120.0f;
    out->cornerHz[1] = 3500.0f;
    out->excludedLanePlusOne = 0;
}

n60_status n60_restore_build_params(const n60_restore_settings *s, double rate, float *params, uint32_t capacity, uint32_t *outCount) {
    if (s == nullptr || params == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (s->structSize < sizeof(n60_restore_settings)) return N60_STATUS_ABI_MISMATCH;
    if (!(rate >= 8000.0 && rate <= 768000.0) || capacity < N60_RESTORE_PARAM_COUNT) return N60_STATUS_BAD_ARGUMENT;
    if (s->excludedLanePlusOne > 64) return N60_STATUS_BAD_ARGUMENT;
    const float v[N60_RESTORE_PARAM_COUNT] = {s->attacks, s->contrast, s->rangeDb, s->punchAttackMs, s->punchReleaseMs, s->contrastWindowS,
                                              s->detectorHighPassHz, s->linkPercent, s->bandAmountPercent[0], s->bandAmountPercent[1],
                                              s->bandAmountPercent[2], s->cornerHz[0], s->cornerHz[1], float(s->excludedLanePlusOne)};
    for (uint32_t i = 0; i < N60_RESTORE_PARAM_COUNT; ++i) {
        if (!n60::restoreParamOk(i, v[i], rate)) return N60_STATUS_BAD_ARGUMENT;
    }
    if (!(double(v[12]) >= double(v[11]) * 1.4142135623730951 * (1.0 - 1.0e-6))) return N60_STATUS_BAD_ARGUMENT;
    std::memcpy(params, v, sizeof v);
    if (outCount != nullptr) *outCount = N60_RESTORE_PARAM_COUNT;
    return N60_STATUS_OK;
}

}  // extern "C"
