// libn60core ABI v64 dynamics restore, HPR engine (E38 S18; docs/epics/E38.md design note I7b): N60_STAGE_DYN_RESTORE_HPR at rank
// 112. The S17 separator (separator.hpp) splits every lane into harmonic h, percussive p and residual r; the output is
//     y = x_d + (g_C - 1) h_d + ISTFT_B(M_P (g_P(k) - 1) R)
// with x_d the input delayed by the separator's latency, so Attacks 0 and Contrast 0 is a pure delay (bit for bit). Music only:
// the Attacks gain depends on the settings (never on the signal), and Contrast on loudness measured on h.
//
// Derivations (public specifications; docs/PROVENANCE.md):
//  - Separation: Fitzgerald, "Harmonic/percussive separation using median filtering", DAFx 2010; Driedger, Mueller and Disch,
//    "Extending harmonic-percussive separation of audio signals", ISMIR 2014 (the cascade, soft masks, residual).
//  - Attacks: g_P(k) dB = Attacks x w(k) x Range, w(k) = sum of the three band amounts times raised-cosine log-frequency
//    memberships (one octave wide at the corners). The per-bin dB table moves toward its target at kSlewDbPerS (a settings
//    edit never clicks) and is exactly 0 at Attacks 0.
//  - Contrast: ITU-R BS.1770-4 K-weighting (the shelf and high-pass of stages_loudness.cpp, RBJ cookbook biquads) of h summed over
//    the mains lanes; momentary loudness is the mean square over 400 ms every 100 ms (L = -0.691 + 10 log10 ms); the reference
//    is the gated integrated loudness over the last W seconds (absolute gate -70 LUFS, relative gate 10 LU below the
//    mean of the blocks above the absolute gate, BS.1770-4 section 2.8 with the window W). The gain law is the smooth S of
//    contrast_law.hpp; it is smoothed in dB (200 ms rise, 400 ms fall) at the hop rate and ramped linearly inside a hop.
//  - Safety ceiling: the shared look-ahead queue of restore_ceiling.hpp (the gain engine's, unchanged): d = y - x_d, c in [0, 1]
//    for the whole group, T = max(-1 dBFS, |r|), Lc = 5 ms of look-ahead, 50 ms release.
//  - LFE (Q35): the excluded lane is delayed by the latency and multiplied by the mains' g_C at the same sample, with no Attacks
//    gain; at Contrast 0 it is a pure delay. It takes part in the linked ceiling.
//
// Realtime documentation (docs/REALTIME_RULES.md), for hprRun:
//  - allocation: none. One shared arena record holds the separator (its own arena), the segment scratch, the Lc-frame r and d
//    rings, the ceiling queue, the per-bin Attacks tables and the K-weighting states, sized at build.
//  - synchronisation: none. The audio thread owns the state; parameters are live plain floats written by the mailbox at block
//    start; the readback is relaxed atomics.
//  - work: the separator spreads its stage-A job list over the hops; the stage processes in segments that never straddle a
//    stage-B hop, so the output is bit-identical for every block size. The control step (Attacks slew, Contrast smoothing)
//    runs at each hop start; the loudness step runs every 100 ms (a 300-entry scan, libm log10, exp, tanh).
//  - latency: separator latency + Lc, Lc = round(5 ms x rate) (119.7 ms at 48 kHz).
//  - sample rate: 8 kHz to 768 kHz (tested 44.1 to 384 kHz); lanes x rate <= N60_RESTORE_HPR_MAX_LANE_RATE.
//  - channels: 1..64 lanes of the mask; one excluded lane (the LFE) is delayed and gain-matched, not separated.
//  - stack: about 17 KB in hprRun (pointer tables for 64 lanes, one hop of double scratch, 512 entries at most), plus the
//    separator's frames; no recursion.
//  - reset: a new snapshot starts from silence with the gains settled at their targets. A rebuild does not carry the running
//    state (see hprCarry): the incoming snapshot warms up for the full latency before it is heard. Live parameter edits take
//    effect at the start of the next callback, so their timing depends on the block boundaries.
//  - corner edits redesign the membership (about 1025 bins of log2 and cos) on the audio thread, once per edit.
#include <algorithm>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstring>
#include <new>

#include "../band_split.hpp"
#include "../platform/rt_libc.hpp"
#include "../restore_ceiling.hpp"
#include "../stages_restore.hpp"
#include "contrast_law.hpp"
#include "separator.hpp"

namespace n60 {
namespace {

using restore_hpr::Separator;
namespace rc = restore_ceiling;

enum HpParam : uint32_t {
    kAttacks = 0,
    kContrast = 1,
    kRange = 2,
    kWindow = 3,
    kLink = 4,
    kBandAmount = 5,  // 5..7
    kCorner0 = 8,
    kCorner1 = 9,
    kExcluded = 10,
    kParams = N60_RESTORE_HPR_PARAM_COUNT
};

constexpr uint32_t kMaxLanes = 64;
constexpr uint32_t kSegMax = 512;              // the largest stage-B hop (N1 / 64 at N1 = 32768)
constexpr float kCeiling = 0.891250938f;       // -1 dBFS
constexpr double kQuant = static_cast<double>(rc::kOne);
constexpr double kInvQuant = 1.0 / kQuant;
constexpr double kCeilLookMs = 5.0;
constexpr double kCeilReleaseMs = 50.0;
constexpr double kRiseS = 0.2;                 // Contrast gain smoothing in dB: rise and fall time constants
constexpr double kFallS = 0.4;
constexpr double kSlewDbPerS = 40.0;           // Attacks table slew
constexpr double kShareS = 3.0;                // telemetry averaging
constexpr double kBlockS = 0.1;                // loudness step
constexpr uint32_t kGateCap = 300;             // 30 s of 100 ms blocks
constexpr double kAbsGateLufs = -70.0;
constexpr double kLufsOffset = -0.691;
constexpr double kMinCornerRatio = 1.4142135623730951;
constexpr double kMaxCornerHz = 7000.0;
constexpr double kDbToLog2 = 0.16609640474436813;  // log2(10) / 20
constexpr double kPi = 3.14159265358979323846;
// BS.1770-4 K-weighting (the constants of stages_loudness.cpp): a high shelf and a high-pass.
constexpr double kKHighPassHz = 38.13547087602444, kKHighPassQ = 0.5003270373238773;
constexpr double kKShelfHz = 1681.974450955533, kKShelfQ = 0.7071752369554196, kKShelfDb = 3.999843853973347;

size_t up(size_t v) { return (v + 15u) & ~size_t(15u); }

struct KState {
    bsplit::BqState hp, sh;
};

// Plain running state (not carried at a rebuild, see hprCarry).
struct HpRun {
    rc::State ceil;
    uint32_t ringPos, blockCount, subIdx, subFilled, gateHead, gateCount, refValid, pad;
    double c, blockSum, sub[4], gate[kGateCap];
    double gDb, g0, g1, targetDb, lHLufs, lRefLufs;
    double py, pr, ph, pp, prs;
    float seen[kParams];
};

struct HpShared {
    uint32_t W, L, Lc, hop2, binsB, ex, blockLen, ok;  // ex: excluded lane position + 1 (0 none)
    double rate, aRise, aFall, ceilRel, shareDecay;
    float slewStep;
    size_t sepOff, sepFloats, scratchOff, rRingOff, dRingOff, boxOff, dqValOff, dqIdxOff, tgtOff, curOff, memOff, kwOff;
    bsplit::Bq kHp, kSh;
    Separator sep;
    HpRun run;
    std::atomic<uint32_t> liftNow[3], liftMax[3], ceilNow, ceilMax, avgLift, gcNow, shareH, shareP, shareR;
};

struct Layout {
    size_t sep, sepFloats, scratch, rRing, dRing, box, dqV, dqI, tgt, cur, mem, kw, total;
    uint32_t Lc, hop2, binsB;
};

uint32_t lookAhead(double rate) { return std::max<uint32_t>(1u, static_cast<uint32_t>(kCeilLookMs * 1e-3 * rate + 0.5)); }

Layout layoutFor(uint32_t W, uint32_t excl, double rate) {
    Layout o{};
    o.Lc = lookAhead(rate);
    const uint32_t n1 = Separator::frameLengthA(rate);
    o.hop2 = n1 / restore_hpr::kSlotsPerHop / 4;
    if (o.hop2 > kSegMax) return o;  // sepFloats stays 0: validation refuses a layout the segment scratch cannot hold
    o.binsB = n1 / restore_hpr::kSlotsPerHop / 2 + 1;
    restore_hpr::Config cfg;
    cfg.sampleRate = rate;
    cfg.lanes = W;
    cfg.excludedLane = excl;
    o.sepFloats = Separator::arenaFloats(cfg);
    size_t at = up(sizeof(HpShared));
    o.sep = at;
    at += up(sizeof(float) * o.sepFloats);
    o.scratch = at;
    at += up(sizeof(float) * 3 * W * o.hop2);
    o.rRing = at;
    at += up(sizeof(float) * W * o.Lc);
    o.dRing = at;
    at += up(sizeof(float) * W * o.Lc);
    o.box = at;
    at += up(sizeof(uint32_t) * (o.Lc + 1));
    o.dqV = at;
    at += up(sizeof(uint32_t) * (o.Lc + 1));
    o.dqI = at;
    at += up(sizeof(uint32_t) * (o.Lc + 1));
    o.tgt = at;
    at += up(sizeof(float) * o.binsB);
    o.cur = at;
    at += up(sizeof(float) * o.binsB);
    o.mem = at;
    at += up(sizeof(float) * 3 * o.binsB);
    o.kw = at;
    at += up(sizeof(KState) * W);
    o.total = at;
    return o;
}

uint32_t excludedPosition(uint64_t mask, float param) {
    if (param == 0.0f) return 0;
    const uint32_t e = static_cast<uint32_t>(param) - 1;
    return static_cast<uint32_t>(std::popcount(mask & ((uint64_t(1) << e) - 1u))) + 1u;
}

uint8_t *base(HpShared &S) { return reinterpret_cast<uint8_t *>(&S); }
float *scratchOf(HpShared &S) { return reinterpret_cast<float *>(base(S) + S.scratchOff); }
float *rRing(HpShared &S) { return reinterpret_cast<float *>(base(S) + S.rRingOff); }
float *dRing(HpShared &S) { return reinterpret_cast<float *>(base(S) + S.dRingOff); }
uint32_t *boxOf(HpShared &S) { return reinterpret_cast<uint32_t *>(base(S) + S.boxOff); }
uint32_t *dqVal(HpShared &S) { return reinterpret_cast<uint32_t *>(base(S) + S.dqValOff); }
uint32_t *dqIdx(HpShared &S) { return reinterpret_cast<uint32_t *>(base(S) + S.dqIdxOff); }
float *tgtOf(HpShared &S) { return reinterpret_cast<float *>(base(S) + S.tgtOff); }
float *curOf(HpShared &S) { return reinterpret_cast<float *>(base(S) + S.curOff); }
float *memOf(HpShared &S) { return reinterpret_cast<float *>(base(S) + S.memOff); }
KState *kwOf(HpShared &S) { return reinterpret_cast<KState *>(base(S) + S.kwOff); }

bool inR(double v, double lo, double hi) { return v >= lo && v <= hi; }

// Raised-cosine membership: 1 below one octave-wide transition centred on `corner`, 0 above (log frequency).
double lowMembership(double f, double corner) {
    if (!(f > 0.0)) return 1.0;
    const double u = std::log2(f / corner);
    if (u <= -0.5) return 1.0;
    if (u >= 0.5) return 0.0;
    return 0.5 * (1.0 + std::cos(kPi * (u + 0.5)));
}

// The three band memberships per stage-B bin (they sum to 1; where the transitions of close corners overlap, low and high are
// normalised and mid is 0).
void designMembership(HpShared &S, double c0, double c1) {
    float *m = memOf(S);
    const uint32_t n = S.binsB;
    const double binHz = S.rate / (2.0 * (n - 1));
    for (uint32_t k = 0; k < n; ++k) {
        const double f = k * binHz;
        double lo = lowMembership(f, c0);
        double hi = 1.0 - lowMembership(f, c1);
        double mid = 1.0 - lo - hi;
        if (mid < 0.0) {
            const double s = lo + hi;
            lo /= s;
            hi /= s;
            mid = 0.0;
        }
        m[k] = static_cast<float>(lo);
        m[n + k] = static_cast<float>(mid);
        m[2 * n + k] = static_cast<float>(hi);
    }
}

float gm1For(float db) { return db == 0.0f ? 0.0f : static_cast<float>(std::exp2(static_cast<double>(db) * kDbToLog2) - 1.0); }

// Target dB per bin from the settings; `snap` also settles the current table and the separator's gain on it.
void retarget(HpShared &S, const float *p, bool snap) {
    const double scale = static_cast<double>(p[kAttacks]) * static_cast<double>(p[kRange]);
    const double a0 = p[kBandAmount] * 0.01, a1 = p[kBandAmount + 1] * 0.01, a2 = p[kBandAmount + 2] * 0.01;
    const float *m = memOf(S);
    float *t = tgtOf(S), *cur = curOf(S);
    float *gm1 = S.sep.remixGain();
    const uint32_t n = S.binsB;
    for (uint32_t k = 0; k < n; ++k) {
        const double w = a0 * m[k] + a1 * m[n + k] + a2 * m[2 * n + k];
        const float v = static_cast<float>(scale * w);
        t[k] = v == 0.0f ? 0.0f : v;  // no negative zero
        if (snap) {
            cur[k] = t[k];
            gm1[k] = gm1For(t[k]);
        }
    }
}

void restCeilingState(HpShared &S) {
    rc::rest(*reinterpret_cast<rc::State *>(&S.run.ceil), boxOf(S), S.Lc);
}

double lufs(double ms) { return kLufsOffset + 10.0 * std::log10(ms); }

// A 100 ms block of K-weighted mean square is complete: update the momentary loudness (400 ms), the reference and the target.
void finishBlock(HpShared &S, const float *p) {
    HpRun &u = S.run;
    const double ms = u.blockSum / static_cast<double>(S.blockLen);
    u.blockSum = 0.0;
    u.blockCount = 0;
    u.sub[u.subIdx] = ms;
    u.subIdx = (u.subIdx + 1) & 3u;
    if (u.subFilled < 4) ++u.subFilled;
    if (u.subFilled < 4) {
        u.targetDb = 0.0;
        return;
    }
    const double mom = (u.sub[0] + u.sub[1] + u.sub[2] + u.sub[3]) * 0.25;
    u.gate[u.gateHead] = mom;
    u.gateHead = u.gateHead + 1 == kGateCap ? 0u : u.gateHead + 1;
    if (u.gateCount < kGateCap) ++u.gateCount;
    const double absGate = std::pow(10.0, (kAbsGateLufs - kLufsOffset) * 0.1);
    const uint32_t nW = std::min<uint32_t>(u.gateCount, static_cast<uint32_t>(std::lround(double(p[kWindow]) / kBlockS)));
    double sum1 = 0.0;
    uint32_t cnt1 = 0;
    for (uint32_t i = 0; i < nW; ++i) {
        const double v = u.gate[(u.gateHead + kGateCap - 1 - i) % kGateCap];
        if (v > absGate) {
            sum1 += v;
            ++cnt1;
        }
    }
    u.refValid = 0;
    u.lHLufs = mom > 0.0 ? lufs(mom) : -200.0;
    if (cnt1 != 0) {
        const double relGate = 0.1 * (sum1 / cnt1);
        double sum2 = 0.0;
        uint32_t cnt2 = 0;
        for (uint32_t i = 0; i < nW; ++i) {
            const double v = u.gate[(u.gateHead + kGateCap - 1 - i) % kGateCap];
            if (v > absGate && v > relGate) {
                sum2 += v;
                ++cnt2;
            }
        }
        if (cnt2 != 0) {
            u.lRefLufs = lufs(sum2 / cnt2);
            u.refValid = 1;
        }
    }
    if (u.refValid == 0 || !(u.lHLufs > kAbsGateLufs) || !(u.lRefLufs > kAbsGateLufs)) {
        u.targetDb = 0.0;  // eases to 0 below the gate
    } else {
        u.targetDb = restore_hpr::contrastGainDb(u.lHLufs - u.lRefLufs, double(p[kContrast]), double(p[kRange]));
    }
}

// Edits of the live parameters, at block start.
void applyEdits(HpShared &S, const float *p) {
    HpRun &u = S.run;
    bool corners = p[kCorner0] != u.seen[kCorner0] || p[kCorner1] != u.seen[kCorner1];
    bool table = corners;
    for (uint32_t i : {uint32_t(kAttacks), uint32_t(kRange), uint32_t(kBandAmount), uint32_t(kBandAmount + 1), uint32_t(kBandAmount + 2)})
        table = table || p[i] != u.seen[i];
    if (corners) designMembership(S, p[kCorner0], p[kCorner1]);
    if (table) retarget(S, p, false);
    if (p[kLink] != u.seen[kLink]) S.sep.setLink(p[kLink] * 0.01f);
    for (uint32_t i = 0; i < kParams; ++i) u.seen[i] = p[i];
}

// At a hop start: the Attacks table moves toward its target, the Contrast gain one hop toward its own.
void controlHop(HpShared &S) {
    HpRun &u = S.run;
    float *cur = curOf(S);
    const float *t = tgtOf(S);
    float *gm1 = S.sep.remixGain();
    const float step = S.slewStep;
    for (uint32_t k = 0; k < S.binsB; ++k) {
        const float c = cur[k], g = t[k];
        if (c == g) continue;
        const float d = g - c;
        const float nc = (d <= step && d >= -step) ? g : (d > 0.0f ? c + step : c - step);
        cur[k] = nc;
        gm1[k] = gm1For(nc);
    }
    const double tgt = u.targetDb;
    const double a = tgt > u.gDb ? S.aRise : S.aFall;
    u.gDb = tgt + a * (u.gDb - tgt);
    if (tgt == 0.0 && std::fabs(u.gDb) < 1.0e-9) u.gDb = 0.0;
    u.g0 = u.g1;
    u.g1 = u.gDb == 0.0 ? 1.0 : std::exp2(u.gDb * kDbToLog2);
}

uint32_t ceilingPush(HpShared &S, uint32_t q) N60_RT_NONBLOCKING {
    return rc::push(S.run.ceil, dqVal(S), dqIdx(S), boxOf(S), S.Lc, q);
}


}  // namespace

bool hprParamOk(uint32_t idx, float v, double rate) {
    switch (idx) {
        case kAttacks: return inR(v, -1.0, 1.0);
        case kContrast: return inR(v, 0.0, 1.0);
        case kRange: return inR(v, 3.0, 12.0);
        case kWindow: return inR(v, 5.0, 30.0);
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

n60_status hprValidateStage(const n60_stage_desc &s, double rate, uint32_t outCh) {
    if (!(rate >= 8000.0 && rate <= 768000.0) || s.kind != N60_STAGE_DYN_RESTORE_HPR || s.capacityFrames != 0) return N60_STATUS_BAD_ARGUMENT;
    if (s.laneMask == 0 || s.laneA != 0 || s.laneB != 0) return N60_STATUS_BAD_ARGUMENT;
    if (outCh < 64 && (s.laneMask >> outCh) != 0) return N60_STATUS_BAD_ARGUMENT;
    if (s.params == nullptr || s.paramCount != kParams) return N60_STATUS_BAD_ARGUMENT;
    for (uint32_t i = 0; i < s.paramCount; ++i) {
        if (!hprParamOk(i, s.params[i], rate)) return N60_STATUS_BAD_ARGUMENT;
    }
    if (!(double(s.params[kCorner1]) >= double(s.params[kCorner0]) * kMinCornerRatio * (1.0 - 1.0e-6))) return N60_STATUS_BAD_ARGUMENT;
    const uint32_t lanes = static_cast<uint32_t>(std::popcount(s.laneMask));
    if (static_cast<double>(lanes) * rate > N60_RESTORE_HPR_MAX_LANE_RATE * (1.0 + 1.0e-9)) return N60_STATUS_BAD_ARGUMENT;
    if (s.params[kExcluded] != 0.0f) {
        const uint32_t ex = static_cast<uint32_t>(s.params[kExcluded]) - 1;
        if (ex >= 64 || ((s.laneMask >> ex) & 1u) == 0 || lanes < 2) return N60_STATUS_BAD_ARGUMENT;
    }
    const uint32_t excl = excludedPosition(s.laneMask, s.params[kExcluded]);
    if (layoutFor(lanes, excl, rate).sepFloats == 0) return N60_STATUS_BAD_ARGUMENT;
    return N60_STATUS_OK;
}

size_t hprSharedBytes(const n60_stage_desc &s, double rate) {
    return layoutFor(static_cast<uint32_t>(std::popcount(s.laneMask)), excludedPosition(s.laneMask, s.params[kExcluded]), rate).total;
}

uint32_t hprLatency(const SnapHeader *h, const StageRec &) N60_RT_NONBLOCKING {
    return Separator::latencyFor(h->sampleRate) + lookAhead(h->sampleRate);
}

void hprInit(SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    HpShared &S = *new (sharedState(h, r)) HpShared{};
    S.W = r.laneCount;
    S.ex = excludedPosition(r.laneMask, p[kExcluded]);
    const Layout o = layoutFor(S.W, S.ex, rate);
    S.Lc = o.Lc;
    S.hop2 = o.hop2;
    S.binsB = o.binsB;
    S.L = Separator::latencyFor(rate) + o.Lc;
    S.rate = rate;
    S.sepOff = o.sep;
    S.sepFloats = o.sepFloats;
    S.scratchOff = o.scratch;
    S.rRingOff = o.rRing;
    S.dRingOff = o.dRing;
    S.boxOff = o.box;
    S.dqValOff = o.dqV;
    S.dqIdxOff = o.dqI;
    S.tgtOff = o.tgt;
    S.curOff = o.cur;
    S.memOff = o.mem;
    S.kwOff = o.kw;
    S.blockLen = std::max<uint32_t>(1u, static_cast<uint32_t>(std::lround(kBlockS * rate)));
    S.aRise = std::exp(-static_cast<double>(S.hop2) / (kRiseS * rate));
    S.aFall = std::exp(-static_cast<double>(S.hop2) / (kFallS * rate));
    S.ceilRel = std::exp(-1.0 / (kCeilReleaseMs * 1e-3 * rate));
    S.shareDecay = std::exp(-1.0 / (kShareS * rate));
    S.slewStep = static_cast<float>(kSlewDbPerS * S.hop2 / rate);
    if (!bsplit::designBq(true, rate, kKHighPassHz, kKHighPassQ, S.kHp)) S.kHp = bsplit::identityBq();
    {
        // RBJ high shelf (BS.1770-4 stage 1).
        const double omega = 2.0 * kPi * kKShelfHz / rate, cosO = std::cos(omega), alpha = std::sin(omega) / (2.0 * kKShelfQ);
        const double A = std::pow(10.0, kKShelfDb / 40.0), beta = 2.0 * std::sqrt(A) * alpha;
        const double b0 = A * ((A + 1.0) + (A - 1.0) * cosO + beta), b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosO),
                     b2 = A * ((A + 1.0) + (A - 1.0) * cosO - beta), a0 = (A + 1.0) - (A - 1.0) * cosO + beta,
                     a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosO), a2 = (A + 1.0) - (A - 1.0) * cosO - beta;
        S.kSh = bsplit::Bq{b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
    }
    restore_hpr::Config cfg;
    cfg.sampleRate = rate;
    cfg.lanes = S.W;
    cfg.excludedLane = S.ex;
    S.ok = S.sep.init(cfg, reinterpret_cast<float *>(base(S) + S.sepOff), S.sepFloats) ? 1u : 0u;
    S.run.c = 1.0;
    S.run.g0 = S.run.g1 = 1.0;
    restCeilingState(S);
    std::memset(scratchOf(S), 0, sizeof(float) * 3 * S.W * S.hop2);
    std::memset(rRing(S), 0, sizeof(float) * S.W * S.Lc);
    std::memset(dRing(S), 0, sizeof(float) * S.W * S.Lc);
    if (S.ok == 0) return;
    S.sep.setLink(p[kLink] * 0.01f);
    designMembership(S, p[kCorner0], p[kCorner1]);
    retarget(S, p, true);
    for (uint32_t i = 0; i < kParams; ++i) S.run.seen[i] = p[i];
}

// The carry runs inside adopt() on the realtime thread, where the bulk-copy allowance is 256 KB a callback, and the running
// state is megabytes (separator arena and rings) that both instances mutate while a rebuild warms up, so it cannot be spread
// over callbacks. The stage therefore does not carry: the incoming snapshot warms up for its whole latency (snapshotLatency
// includes this stage) before it is heard, which refills the separator pipeline, and only the slow state (the Contrast
// reference window, the Attacks and Contrast easing) restarts. E38 G76 records this for S19 and S20.
uint64_t hprCarry(SnapHeader *, SnapHeader *) N60_RT_NONBLOCKING { return 0; }

void hprRun(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    const float *p = paramsOf(h, r);
    HpShared &S = *reinterpret_cast<HpShared *>(sharedState(h, r));
    if (S.ok == 0) return;
    applyEdits(S, p);
    const uint32_t W = S.W, Lc = S.Lc, hop2 = S.hop2;
    uint32_t laneIdx[kMaxLanes];
    for (uint32_t k = 0; k < W; ++k) laneIdx[k] = laneOf(r, k);
    const float *inP[kMaxLanes];
    float *xdP[kMaxLanes], *hP[kMaxLanes], *eP[kMaxLanes];
    float *scratch = scratchOf(S);
    for (uint32_t k = 0; k < W; ++k) {
        xdP[k] = scratch + size_t(k) * hop2;
        hP[k] = scratch + size_t(W + k) * hop2;
        eP[k] = scratch + size_t(2 * W + k) * hop2;
    }
    HpRun &u = S.run;
    KState *kw = kwOf(S);
    float *rr = rRing(S), *dr = dRing(S);
    const double C = double(kCeiling);
    double cMin = 1.0;
    uint32_t done = 0;
    while (done < frames) {
        const uint32_t n = std::min(frames - done, S.sep.slotRemaining());
        const uint32_t pos0 = S.sep.slotPosition();
        if (pos0 == 0) controlHop(S);
        for (uint32_t k = 0; k < W; ++k) inP[k] = lanes[laneIdx[k]] + done;
        S.sep.process(inP, xdP, hP, nullptr, nullptr, n, eP);
        // Loudness of h over the mains lanes (K-weighted), block by block.
        double sq[kSegMax];
        for (uint32_t j = 0; j < n; ++j) sq[j] = 0.0;
        for (uint32_t k = 0; k < W; ++k) {
            if (k + 1 == S.ex) continue;
            KState &ks = kw[k];
            const float *hk = hP[k];
            for (uint32_t j = 0; j < n; ++j) {
                const double v = bsplit::runBqD(S.kHp, ks.hp, bsplit::runBqD(S.kSh, ks.sh, static_cast<double>(hk[j])));
                sq[j] += v * v;
            }
        }
        for (uint32_t j = 0; j < n; ++j) {
            u.blockSum += sq[j];
            if (++u.blockCount == S.blockLen) finishBlock(S, p);
        }
        // Per-frame gain and the change d, and the largest c every lane allows.
        double gj[kSegMax];
        for (uint32_t j = 0; j < n; ++j) {
            const uint32_t pp = pos0 + j + 1;
            gj[j] = pp == hop2 ? u.g1 : u.g0 + (u.g1 - u.g0) * (static_cast<double>(pp) / static_cast<double>(hop2));
        }
        uint32_t qa[kSegMax];
        for (uint32_t j = 0; j < n; ++j) qa[j] = rc::kOne;
        for (uint32_t k = 0; k < W; ++k) {
            const float *xd = xdP[k];
            const float *hk = k + 1 == S.ex ? xd : hP[k];
            float *e = eP[k];  // overwritten with d
            for (uint32_t j = 0; j < n; ++j) {
                const double d = (gj[j] - 1.0) * static_cast<double>(hk[j]) + static_cast<double>(e[j]);
                const float df = static_cast<float>(d);
                e[j] = df;
                if (df != 0.0f) {
                    const float rf = xd[j];
                    const double T = std::max(C, std::fabs(double(rf)));
                    const double cl = std::min(1.0, (T - (df > 0.0f ? double(rf) : -double(rf))) / std::fabs(double(df)));
                    const uint32_t ql = cl >= 1.0 ? rc::kOne : static_cast<uint32_t>(std::max(0.0, cl) * kQuant);
                    qa[j] = std::min(qa[j], ql);
                }
            }
        }
        // Ceiling: A <= the c every lane allowed Lc frames ago; c falls to A at once and rises toward it over 50 ms.
        double ca[kSegMax];
        for (uint32_t j = 0; j < n; ++j) {
            const uint32_t A = ceilingPush(S, qa[j]);
            const double Ad = double(A) * kInvQuant;
            if (Ad < u.c) u.c = Ad;
            else u.c = A == rc::kOne && u.c > 1.0 - 1.0e-9 ? 1.0 : Ad + S.ceilRel * (u.c - Ad);
            ca[j] = u.c;
            cMin = std::min(cMin, u.c);
        }
        // The output: r and d delayed by Lc.
        double sy = 0.0, sr = 0.0;
        const uint32_t ring0 = u.ringPos;
        for (uint32_t k = 0; k < W; ++k) {
            float *rk = rr + size_t(k) * Lc, *dk = dr + size_t(k) * Lc;
            const float *xd = xdP[k];
            const float *dn = eP[k];
            float *out = lanes[laneIdx[k]] + done;
            uint32_t pos = ring0;
            for (uint32_t j = 0; j < n; ++j) {
                const double rD = rk[pos], dD = dk[pos];
                rk[pos] = xd[j];
                dk[pos] = dn[j];
                pos = pos + 1 == Lc ? 0u : pos + 1;
                const double T = std::max(C, std::fabs(rD));
                const double yo = dD == 0.0 ? rD : std::min(T, std::max(-T, rD + ca[j] * dD));
                out[j] = static_cast<float>(yo);
                sy += yo * yo;
                sr += rD * rD;
            }
        }
        u.ringPos = static_cast<uint32_t>((uint64_t(ring0) + n) % Lc);
        const double decay = std::pow(S.shareDecay, static_cast<double>(n));  // telemetry only
        u.py = sy + decay * u.py;
        u.pr = sr + decay * u.pr;
        double en[3];
        S.sep.takeEnergy(en);
        u.ph = en[0] + decay * u.ph;
        u.pp = en[1] + decay * u.pp;
        u.prs = en[2] + decay * u.prs;
        done += n;
    }
    // Telemetry (relaxed): the Attacks gain per band (percussive-power weighted) plus the Contrast gain, the ceiling's cut.
    const float *pk = S.sep.percussivePower();
    const float *gm1 = S.sep.remixGain();
    const float *cur = curOf(S);
    const float *mem = memOf(S);
    const uint32_t nb = S.binsB;
    float maxLift = 0.0f;
    for (uint32_t b = 0; b < 3; ++b) {
        double num = 0.0, den = 0.0, wsum = 0.0, dbAvg = 0.0;
        for (uint32_t k = 0; k < nb; ++k) {
            const double w = mem[size_t(b) * nb + k];
            const double g = 1.0 + gm1[k];
            den += pk[k] * w;
            num += pk[k] * w * g * g;
            wsum += w;
            dbAvg += w * cur[k];
        }
        double lift = den > 1.0e-24 ? 10.0 * std::log10(num / den) : (wsum > 0.0 ? dbAvg / wsum : 0.0);
        lift += u.gDb;
        const float lf = static_cast<float>(lift);
        maxLift = std::max(maxLift, lf);
        S.liftNow[b].store(floatToBits(lf), std::memory_order_relaxed);
        atomicMaxFloat(S.liftMax[b], std::max(0.0f, lf));
    }
    const float cut = static_cast<float>((1.0 - cMin) * double(maxLift));
    S.ceilNow.store(floatToBits(cut), std::memory_order_relaxed);
    atomicMaxFloat(S.ceilMax, cut);
    S.avgLift.store(floatToBits(u.pr > 1.0e-12 && u.py > 0.0 ? static_cast<float>(10.0 * std::log10(u.py / u.pr)) : 0.0f), std::memory_order_relaxed);
    S.gcNow.store(floatToBits(static_cast<float>(u.gDb)), std::memory_order_relaxed);
    const double tot = u.ph + u.pp + u.prs;
    auto share = [&](double v) { return tot > 1.0e-18 && v > 0.0 ? static_cast<float>(10.0 * std::log10(v / tot)) : (tot > 1.0e-18 ? -120.0f : 0.0f); };
    S.shareH.store(floatToBits(share(u.ph)), std::memory_order_relaxed);
    S.shareP.store(floatToBits(share(u.pp)), std::memory_order_relaxed);
    S.shareR.store(floatToBits(share(u.prs)), std::memory_order_relaxed);
}

n60_status hprValidateParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING {
    if (idx >= r.paramCount || !hprParamOk(idx, value, h->sampleRate)) return N60_STATUS_BAD_ARGUMENT;
    if (idx == kCorner0 || idx == kCorner1) {
        const float *p = paramsOf(h, r);
        const double c0 = idx == kCorner0 ? double(value) : double(p[kCorner0]);
        const double c1 = idx == kCorner1 ? double(value) : double(p[kCorner1]);
        if (!(c1 >= c0 * kMinCornerRatio * (1.0 - 1.0e-6))) return N60_STATUS_BAD_ARGUMENT;
    }
    return idx == kExcluded ? N60_STATUS_UNSUPPORTED : N60_STATUS_OK;
}

uint32_t hprIdleFrames(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    const uint32_t n1 = Separator::frameLengthA(h->sampleRate);
    return hprLatency(h, r) + 2 * n1 + 1024;
}

bool hprRead(const SnapHeader *h, const StageRec &r, n60_restore_readback *out) {
    (void)h;
    HpShared &S = *reinterpret_cast<HpShared *>(sharedState(const_cast<SnapHeader *>(h), r));
    for (uint32_t b = 0; b < 3; ++b) {
        out->liftNowDb[b] = bitsToFloat(S.liftNow[b].load(std::memory_order_relaxed));
        out->liftMaxDb[b] = bitsToFloat(S.liftMax[b].exchange(0, std::memory_order_relaxed));
    }
    out->ceilingNowDb = bitsToFloat(S.ceilNow.load(std::memory_order_relaxed));
    out->ceilingMaxDb = bitsToFloat(S.ceilMax.exchange(0, std::memory_order_relaxed));
    out->averageLiftDb = bitsToFloat(S.avgLift.load(std::memory_order_relaxed));
    out->latencyFrames = S.L;
    out->engineKind = 1;
    out->contrastGainDb = bitsToFloat(S.gcNow.load(std::memory_order_relaxed));
    out->shareHarmonicDb = bitsToFloat(S.shareH.load(std::memory_order_relaxed));
    out->sharePercussiveDb = bitsToFloat(S.shareP.load(std::memory_order_relaxed));
    out->shareResidualDb = bitsToFloat(S.shareR.load(std::memory_order_relaxed));
    return true;
}

}  // namespace n60

extern "C" {

void n60_restore_hpr_default_settings(n60_restore_hpr_settings *out) {
    if (out == nullptr) return;
    *out = n60_restore_hpr_settings{};
    out->structSize = sizeof(n60_restore_hpr_settings);
    out->attacks = 0.25f;
    out->contrast = 0.25f;
    out->rangeDb = 6.0f;
    out->referenceWindowS = 10.0f;
    out->linkPercent = 100.0f;
    for (float &b : out->bandAmountPercent) b = 100.0f;
    out->cornerHz[0] = 120.0f;
    out->cornerHz[1] = 3500.0f;
    out->excludedLanePlusOne = 0;
}

n60_status n60_restore_hpr_build_params(const n60_restore_hpr_settings *s, double rate, float *params, uint32_t capacity, uint32_t *outCount) {
    if (s == nullptr || params == nullptr) return N60_STATUS_BAD_ARGUMENT;
    if (s->structSize < sizeof(n60_restore_hpr_settings)) return N60_STATUS_ABI_MISMATCH;
    if (!(rate >= 8000.0 && rate <= 768000.0) || capacity < N60_RESTORE_HPR_PARAM_COUNT) return N60_STATUS_BAD_ARGUMENT;
    if (s->excludedLanePlusOne > 64) return N60_STATUS_BAD_ARGUMENT;
    const float v[N60_RESTORE_HPR_PARAM_COUNT] = {s->attacks, s->contrast, s->rangeDb, s->referenceWindowS, s->linkPercent,
                                                  s->bandAmountPercent[0], s->bandAmountPercent[1], s->bandAmountPercent[2],
                                                  s->cornerHz[0], s->cornerHz[1], float(s->excludedLanePlusOne)};
    for (uint32_t i = 0; i < N60_RESTORE_HPR_PARAM_COUNT; ++i) {
        if (!n60::hprParamOk(i, v[i], rate)) return N60_STATUS_BAD_ARGUMENT;
    }
    if (!(double(v[9]) >= double(v[8]) * 1.4142135623730951 * (1.0 - 1.0e-6))) return N60_STATUS_BAD_ARGUMENT;
    std::memcpy(params, v, sizeof v);
    if (outCount != nullptr) *outCount = N60_RESTORE_HPR_PARAM_COUNT;
    return N60_STATUS_OK;
}

uint32_t n60_restore_hpr_latency_frames(double rate) {
    if (!(rate >= 8000.0 && rate <= 768000.0)) return 0;
    return n60::restore_hpr::Separator::latencyFor(rate) + n60::lookAhead(rate);
}

double n60_restore_hpr_effective_low_corner_hz(double rate, double cornerHz) {
    if (!(rate >= 8000.0 && rate <= 768000.0) || !(cornerHz > 0.0)) return cornerHz;
    // Stage B resolves frequency in bins of rate / N2 (188 Hz at 48 kHz); the low band's amount acts over the first bin pair, about 4/3 of a
    // bin (250 Hz at 48 kHz, Q30 and G66), so a corner below that is not resolved.
    const double binHz = rate / static_cast<double>(n60::restore_hpr::Separator::frameLengthB(rate));
    return std::max(cornerHz, binHz * (4.0 / 3.0));
}

uint32_t n60_restore_hpr_low_corner_raised(double rate, double cornerHz) {
    if (!(cornerHz > 0.0)) return 0;
    return n60_restore_hpr_effective_low_corner_hz(rate, cornerHz) > cornerHz + 0.5 ? 1u : 0u;
}

uint32_t n60_restore_hpr_crossover_budget_frames(double budgetSeconds, double rate, uint32_t sharedFrames) {
    if (!(budgetSeconds > 0.0) || !(rate > 0.0) || !std::isfinite(budgetSeconds) || !std::isfinite(rate)) return 0;
    const double whole = std::floor(budgetSeconds * rate);
    if (!(whole < 4294967295.0)) return 0;
    const uint32_t w = static_cast<uint32_t>(whole);
    return w > sharedFrames ? w - sharedFrames : 0u;
}

uint32_t n60_restore_hpr_lanes_fit(uint32_t lanes, double rate) {
    if (lanes == 0 || lanes > 64 || !(rate >= 8000.0 && rate <= 768000.0)) return 0;
    return static_cast<double>(lanes) * rate <= N60_RESTORE_HPR_MAX_LANE_RATE * (1.0 + 1.0e-9) ? 1u : 0u;
}

}  // extern "C"
