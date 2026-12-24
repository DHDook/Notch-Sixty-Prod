// libn60core ABI v3 stages (E6 S4): compressor, expander, dynamic EQ, spectral denoiser
// and program FIR. Portable C++20, standard library plus the FFT abstraction in fft.hpp;
// no Apple framework, no exceptions, no RTTI. These are ports of the stereo kernel's
// tuning (N60Dynamics.c, N60DynamicEQ.c, N60SpectralDenoiser.c, core/include/n60/program_fir.h)
// to any lane count, written from the public descriptions of the algorithms.
//
// Realtime documentation (docs/REALTIME_RULES.md), for runDsp:
//  - allocation: none. All state, FFT plans, windows and work buffers live in the
//    snapshot arena, built on the control thread by dspInit.
//  - synchronisation: none. The realtime thread owns the state once the snapshot is
//    published; parameters are read as plain floats the mailbox wrote at block start.
//  - latency: compressor (0 unless its lookahead is on: params[14] frames) and expander (0 unless params[13] frames, ABI v41) add
//    their lookahead; dynamic EQ adds 0 frames; the denoiser adds its
//    FFT size (1024, 2048 or 4096); the FIR adds 256 frames plus its declared latency.
//    The host reports the per-lane sum through n60_graph_latency_frames.
//  - sample rate: any rate in [8 kHz, 768 kHz]. Time constants are in milliseconds and
//    converted per block; the FIR partition size (256 frames) and the denoiser FFT sizes
//    are frame counts, independent of rate.
//  - channels: 1..64 lanes per stage. Linked groups (compressor, expander, dynamic EQ
//    with linked = 1, denoiser always) share one detector and one gain across the
//    selected lanes; everything else is per lane.
//  - reset: a new snapshot starts all state at zero (gains at unity, filters empty,
//    denoiser with no noise profile, FIR history silent). There is no in-place reset.
// Blocks may be any length from 1 to maxBlockFrames; results do not depend on block
// size (the spectral stages buffer internally).
#include "stages_dsp.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstring>

#include "conv/nufir.hpp"
#include "dyn_law.hpp"
#include "fft.hpp"
#include "halfband.hpp"
#include "shed.hpp"
#include "simd/simd.hpp"
#include "stages_system.hpp"
#include "xtc/stage.hpp"
#include "upmix/stage.hpp"

namespace n60 {
namespace {

using fft::Complex;

constexpr float kDbToLin = 0.16609640474436813f;  // log2(10) / 20
constexpr float kLinToDb = 6.020599913279624f;    // 20 / log2(10)
constexpr size_t kAlign = 16;
constexpr uint32_t kMaxLanes = N60_GRAPH_MAX_CHANNELS;

size_t up(size_t v) { return (v + (kAlign - 1)) & ~(kAlign - 1); }
float db2lin(float db) { return std::exp2(db * kDbToLin); }
float lin2db(float x, float eps) { return kLinToDb * std::log2(std::max(x, eps)); }

// One-pole smoothing coefficient for a time constant in milliseconds (as the kernel:
// exp(-1 / samples), time clamped to 0.05 .. 5000 ms).
// Double pole for the RMS windows: at 384 kHz with a 200 ms window the float pole is 1 - 1.3e-7, within a few ulp of 1.
double poleD(double rate, float ms) {
    const double t = std::clamp<double>(ms, 0.05, 5000.0);
    return std::exp(-1.0 / (rate * t / 1000.0));
}

float pole(double rate, float ms) {
    const double t = std::clamp<double>(ms, 0.05, 5000.0);
    return static_cast<float>(std::exp(-1.0 / (rate * t / 1000.0)));
}

// Transposed direct form II, double state, float in and out. A non-finite result resets
// the section rather than latching NaN into the state.
float biquad(const double c[5], double z[2], float in) {
    const double x = in;
    const double y = c[0] * x + z[0];
    const double n1 = c[1] * x - c[3] * y + z[1];
    const double n2 = c[2] * x - c[4] * y;
    if (!std::isfinite(y) || !std::isfinite(n1) || !std::isfinite(n2)) {
        z[0] = z[1] = 0.0;
        return 0.0f;
    }
    z[0] = n1;
    z[1] = n2;
    return static_cast<float>(y);
}

// E20 S10 part 4 (G14): the detector side-chain high-pass of every lane over frames [base, base + cn), lane pairs at a time
// through simd::biquadPair (one f64x2 per state variable), written to out[lane][0..cn). It replaces the per-sample biquad()
// call and is valid when the filter input does not depend on this chunk's gain (no feedback detector). biquad() resets a
// section whose result is not finite and outputs 0 for that sample; the pair form has no such branch, so a lane whose chunk
// produced a non-finite value is restored from the saved state and re-run sample by sample with biquad() (rare path, bounded
// by the chunk). Allocation: none (1 KB of stack). Latency 0. Rate and channel independent.
constexpr uint32_t kSideChunk = 64;
// G39: the hosts start render workers with a 512 KB stack (AudioWorkgroupWorkerPool); each stage's chunk scratch stays far below
// it. The side-chain high-pass output of every lane is the largest new piece here (16 KB at 64 lanes).
static_assert(kSideChunk * N60_GRAPH_MAX_CHANNELS * sizeof(float) <= 16 * 1024, "side-chain chunk scratch stays small on the stack");
template <uint32_t M>
void sidechainHp(const double c[5], double *const *z, const float *const *in, uint32_t n, uint32_t base, uint32_t cn,
                 float (*out)[M]) {
    static_assert(M <= kSideChunk, "the pair scratch holds one side-chain chunk");
    simd::f64x2 x[kSideChunk];
    for (uint32_t l = 0; l < n; l += 2) {
        const bool two = l + 1 < n;
        const double sa0 = z[l][0], sa1 = z[l][1], sb0 = two ? z[l + 1][0] : 0.0, sb1 = two ? z[l + 1][1] : 0.0;
        for (uint32_t i = 0; i < cn; ++i) x[i] = simd::toDouble(in[l][base + i], two ? in[l + 1][base + i] : in[l][base + i]);
        simd::biquadPair(c, z[l][0], z[l][1], two ? &z[l + 1][0] : nullptr, two ? &z[l + 1][1] : nullptr, x, cn);
        bool bad[2] = {!std::isfinite(z[l][0]) || !std::isfinite(z[l][1]), two && (!std::isfinite(z[l + 1][0]) || !std::isfinite(z[l + 1][1]))};
        for (uint32_t i = 0; i < cn; ++i) {
            const double ya = simd::lane(x[i], 0), yb = simd::lane(x[i], 1);
            bad[0] = bad[0] || !std::isfinite(ya);
            bad[1] = bad[1] || (two && !std::isfinite(yb));
            out[l][i] = static_cast<float>(ya);
            if (two) out[l + 1][i] = static_cast<float>(yb);
        }
        if (bad[0]) {
            z[l][0] = sa0;
            z[l][1] = sa1;
            for (uint32_t i = 0; i < cn; ++i) out[l][i] = biquad(c, z[l], in[l][base + i]);
        }
        if (bad[1]) {
            z[l + 1][0] = sb0;
            z[l + 1][1] = sb1;
            for (uint32_t i = 0; i < cn; ++i) out[l + 1][i] = biquad(c, z[l + 1], in[l + 1][base + i]);
        }
    }
}

// E20 R3 critical path: out[c] = largest |row[k][base + c]| over the rows, starting from 0 and taking each value only when
// the running maximum is smaller (the std::max(det, std::fabs(x)) chain of the per-frame loops, so a NaN never wins).
void absMaxRows(float *out, const float *const *rows, uint32_t count, uint32_t base, uint32_t cn) {
    for (uint32_t c = 0; c < cn; ++c) out[c] = 0.0f;
    for (uint32_t k = 0; k < count; ++k) {
        const float *x = rows[k] + base;
        for (uint32_t c = 0; c < cn; ++c) {
            const float a = std::fabs(x[c]);
            out[c] = out[c] < a ? a : out[c];
        }
    }
}

// E20 S2: quiet tails no longer need hand-written flushes; n60_graph_process runs under a flush-to-zero guard
// (platform/fpenv.hpp), so decaying state falls to exact zero in hardware. Recursive state still self-heals
// from a non-finite burst once per block (flush-to-zero does not touch NaN or Inf).
void heal(float &v) N60_RT_NONBLOCKING {
    if (!std::isfinite(v)) v = 0.0f;
}

void heal(double &v) N60_RT_NONBLOCKING {
    if (!std::isfinite(v)) v = 0.0;
}

void heal(double z[2]) N60_RT_NONBLOCKING {
    if (!std::isfinite(z[0])) z[0] = 0.0;
    if (!std::isfinite(z[1])) z[1] = 0.0;
}

// ---- parameter tables --------------------------------------------------------------

struct Range {
    float lo, hi;
    bool integer;
};

// ABI v34 (E28 S7a): [10] mix %, [11] link %, [12] detector (0 peak, 1 RMS), [13] RMS window ms, [14] lookahead frames.
// ABI v35 (E28 S7b): [15] listen (0 off, 1 sidechain, 2 delta); expander [6] hold ms, [7] knee dB, [8] detector, [9] RMS
// window ms, [10] sidechain high-pass Hz, [11] link %, [12] listen.
constexpr uint32_t kMaxCompLookahead = 8192;  // 10 ms at 768 kHz is 7,680 frames
constexpr Range kComp[20] = {{-96, 0, false}, {1, 100, false}, {0, 24, false}, {0.05f, 1000, false}, {1, 5000, false},
                             {-24, 24, false}, {0, 1, true},   {0, 1, true},   {0, 300, false},      {0, 1, true},
                             {0, 100, false},  {0, 100, false}, {0, 1, true},   {5, 200, false},
                             {0, static_cast<float>(kMaxCompLookahead), true}, {0, 2, true},
                             {0, 64, true},   // ABI v45 (E33 S13): [16] detector-excluded lane + 1 (0 none)
                             {0, 1, true},    // ABI v66 (E38 S32): [17] mode (0 downward, 1 upward)
                             {0, 24, false},  // [18] upward max boost dB
                             {-96, -30, false}};  // [19] upward floor dBFS
constexpr Range kExp[16] = {{-120, 0, false}, {1, 20, false}, {-96, 0, false}, {0.05f, 1000, false}, {1, 5000, false},
                            {0, 1, true},     {0, 500, false}, {0, 24, false},  {0, 1, true},         {5, 200, false},
                            {0, 300, false},  {0, 100, false}, {0, 2, true},
                            {0, static_cast<float>(kMaxCompLookahead), true},  // ABI v41 (E33 S5a): [13] lookahead frames
                            {0, 1, true},                                        // ABI v43 (E32 S5): [14] timing swap
                            {0, 64, true}};                                      // ABI v45 (E33 S13): [15] detector-excluded lane + 1 (0 none)
constexpr Range kBand[N60_DYN_EQ_BAND_PARAMS] = {
    {0, 5, true},       {20, 20000, false}, {0.4f, 8, false}, {-18, 6, false}, {-60, 0, false},
    {1, 10, false},     {-24, 0, false},    {1, 100, false},  {10, 1000, false}, {0, 2, true},
    {-60, 0, false},    {1, 10, false},     {0, 12, false},   {0, 1, true},    {5, 200, false}};
constexpr Range kDenoise[9] = {{0, 4, true},       {0, 2, true},       {0, 1, false},      {-96, -30, false}, {0, 1, true},
                               {0, 20000, false}, {0, 20000, false},  {0, 2, true},       {0, 16777216.0f, true}};

bool inRange(const Range &r, float v) {
    return std::isfinite(v) && v >= r.lo && v <= r.hi && (!r.integer || v == std::floor(v));
}

uint32_t bandCountOf(uint32_t paramCount) { return paramCount >= 1 ? (paramCount - 1) / N60_DYN_EQ_BAND_PARAMS : 0; }

bool paramOk(uint32_t kind, uint32_t idx, float v, double rate) {
    switch (kind) {
        case N60_STAGE_COMPRESSOR: return idx < 20 && inRange(kComp[idx], v);
        case N60_STAGE_EXPANDER: return idx < 16 && inRange(kExp[idx], v);
        case N60_STAGE_DYN_EQ: {
            if (idx == 0) return v == 0.0f || v == 1.0f;
            const uint32_t f = (idx - 1) % N60_DYN_EQ_BAND_PARAMS;
            if (!inRange(kBand[f], v)) return false;
            return f != 1 || v < static_cast<float>(rate * 0.5);
        }
        case N60_STAGE_DENOISER:
            if (idx >= 9 || !inRange(kDenoise[idx], v)) return false;
            return idx != 6 || v < static_cast<float>(rate * 0.5);
        case N60_STAGE_FIR: return std::isfinite(v);
        default: return false;
    }
}

// Which parameters may change on a published snapshot (the rest need a new topology).
bool paramLive(uint32_t kind, uint32_t idx) {
    switch (kind) {
        case N60_STAGE_COMPRESSOR: return idx <= 8 || (idx >= 10 && idx <= 13) || idx == 15 || (idx >= 17 && idx <= 19);  // [16] excluded lane is topology; [17]..[19] upward mode, boost, floor are live
        case N60_STAGE_EXPANDER: return idx <= 4 || (idx >= 6 && idx <= 12) || idx == 14;  // [13] lookahead sizes the ring at build
        case N60_STAGE_DYN_EQ: {
            if (idx == 0) return false;
            const uint32_t f = (idx - 1) % N60_DYN_EQ_BAND_PARAMS;
            return f != 0 && f != 9;
        }
        case N60_STAGE_DENOISER: return idx >= 2;
        default: return false;
    }
}

uint32_t denoiseFft(float quality) { return 1024u << static_cast<uint32_t>(quality); }

// ---- compressor and expander -------------------------------------------------------

struct CompLane {
    double z[2];     // sidechain high-pass state
    double gainDB;   // smoothed gain (double since E7 S4: a 5 s release pole at 384 kHz is 1 - 5e-8); the shared gain of a linked group lives in the group's first lane
    std::atomic<uint32_t> grMaxBits;  // ABI v8: deepest reduction (dB, >= 0) since the last read, on every lane of the group
    std::atomic<uint32_t> grNowBits;  // reduction at the end of the last block
    double meanSq;                    // ABI v34: RMS detector mean square of this lane's sidechain (double since E28 S7d: a 200 ms window at 384 kHz)
    uint32_t ringPos;                 // ABI v34: lookahead ring write position (the ring follows the struct)
    double redDB;                     // E32 S5 (G8): the make-up-free reduction (dB, >= 0), smoothed with the gain's own pole, so a make-up edit never moves it; in upward mode (ABI v66) the make-up-free lift (dB, >= 0)
    std::atomic<uint32_t> boostMaxBits;  // ABI v66 (E38 S32): the largest lift (dB, >= 0) since the last read
    std::atomic<uint32_t> boostNowBits;  // lift at the end of the last block
};

struct CompShared {
    double hp[5];
    float usedHz;
    uint32_t hasHp;
    float mixS, linkS;  // ABI v34: mix and link fractions, smoothed over 5 ms
    float listenSide, listenDelta;  // ABI v35: crossfade weights of the sidechain and delta listen, ramped over 5 ms
};

// ABI v34: parameter blocks of 15 values carry the extras; the 10-value block keeps the v20 arithmetic exactly.
bool compExtended(const StageRec &r) { return r.paramCount >= 15; }

struct ExpLane {
    double gainDB;  // double since E7 S4, as CompLane
    std::atomic<uint32_t> grMaxBits;  // as CompLane
    std::atomic<uint32_t> grNowBits;
    double meanSq;      // ABI v35: RMS detector mean square (double since E28 S7d)
    double z[2];        // ABI v35: sidechain high-pass state
    uint32_t holdCnt;   // ABI v35: frames of hold left
    uint32_t ringPos;   // ABI v41: lookahead ring write position (two rings follow the struct: audio, then sidechain)
};

// ABI v35: the 13-value block adds hold, knee, detector, sidechain filter, link and listen; 6 values keep v20 exactly.
struct ExpShared {
    double hp[5];
    float usedHz;
    uint32_t hasHp;
    float linkS, listenSide, listenDelta, pad;
};

bool expExtended(const StageRec &r) { return r.paramCount >= 13; }

// Publishes the per-group gain reduction of one block to every lane of the group (control-thread readback).
// The caller has already flushed denormals in the gain; st[g * per] holds the group's gain.
template <typename Lane>
void publishReduction(Lane *const *st, uint32_t per, uint32_t groups, const double *grMax, double makeup = 0.0, const double *nowRed = nullptr) {
    for (uint32_t g = 0; g < groups; ++g) {
        const float now = static_cast<float>(std::max(0.0, nowRed != nullptr ? nowRed[g] : makeup - st[g * per]->gainDB));  // E32 S4/S5: reduction without make-up
        const float peak = static_cast<float>(std::max(0.0, grMax[g]));
        for (uint32_t k = 0; k < per; ++k) {
            Lane &ln = *st[g * per + k];
            atomicMaxFloat(ln.grMaxBits, peak);
            ln.grNowBits.store(floatToBits(now), std::memory_order_relaxed);
        }
    }
}

// One-pole ramp of a 0..1 weight toward its target that lands exactly on 0 and 1 (no tail, no denormal).
float rampSnap(float cur, float target, float c) {
    const float v = target + c * (cur - target);
    if (std::fabs(v - target) < 1e-6f) return target;
    return v;
}

float compTargetDb(float detDb, float thr, float slope, float knee, float makeup) {
    return dynlaw::compression(detDb - thr, slope, knee) + makeup;  // E38 S32: the law lives in dyn_law.hpp
}

// E28 S7d, G35: a lookahead ring as block passes. Reads the oldest `n` samples into `out` and writes `in` (non-finite values
// stored as zero), in contiguous runs; returns the new position.
uint32_t ringExchange(float *ring, uint32_t len, uint32_t pos, const float *in, float *out, uint32_t n) {
    uint32_t done = 0;
    if (pos >= len) pos = 0;
    while (done < n) {
        const uint32_t run = std::min(n - done, len - pos);
        std::memcpy(out + done, ring + pos, size_t(run) * sizeof(float));
        for (uint32_t k = 0; k < run; ++k) ring[pos + k] = std::isfinite(in[done + k]) ? in[done + k] : 0.0f;
        done += run;
        pos += run;
        if (pos == len) pos = 0;
    }
    return pos;
}

// ABI v34 (E28 S7a): the compressor with mix, link amount, peak/RMS detector and lookahead. Every lane keeps its own
// gain; the detector of a lane is link * (loudest lane of its group) + (1 - link) * its own level, so link 1 reproduces
// the shared gain exactly and link 0 leaves each lane independent. Lookahead delays the audio by a ring of
// params[14] frames while the detector reads the undelayed signal. Mix blends the delayed dry with the processed
// signal; make-up belongs to the wet path.
// ABI v45 (E33 S13): the index, within the stage's lanes, of the lane whose parameter value is `slot` (lane + 1; 0 means none).
// Returns the stage's lane count when there is none. A short loop over at most 64 lanes, once per block.
uint32_t excludedIndex(const StageRec &r, float slot) N60_RT_NONBLOCKING {
    const uint32_t want = static_cast<uint32_t>(slot);
    if (want == 0) return r.laneCount;
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        if (laneOf(r, l) == want - 1) return l;
    }
    return r.laneCount;
}

void runCompressorX(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    const float thr = p[0], ratio = p[1], knee = p[2], makeup = p[5], hpHz = p[8];
    // ABI v66 (E38 S32): the 20-value block adds the upward mode; upward always detects feed-forward.
    const bool upward = r.paramCount >= 20 && p[17] >= 0.5f;
    const float maxBoost = r.paramCount >= 20 ? p[18] : 0.0f, floorDb = r.paramCount >= 20 ? p[19] : -60.0f;
    const bool feedback = p[6] >= 0.5f && !upward, pdr = p[7] >= 0.5f, linked = p[9] >= 0.5f, rms = p[12] >= 0.5f;
    const float mixT = p[10] * 0.01f, linkT = p[11] * 0.01f;
    const uint32_t ringLen = static_cast<uint32_t>(p[14]);
    const bool hasListen = r.paramCount >= 16;
    const float listenMode = hasListen ? p[15] : 0.0f;
    const float sideT = listenMode == 1.0f ? 1.0f : 0.0f, deltaT = listenMode == 2.0f ? 1.0f : 0.0f;
    const float slope = 1.0f / ratio - 1.0f;
    const float upS = 1.0f - 1.0f / ratio;  // E38 S32: the upward law's s
    const double atk = poleD(rate, p[3]), rel = poleD(rate, p[4]);
    const double fast = poleD(rate, std::max(p[4] * 0.5f, 1.0f)), slow = poleD(rate, std::min(p[4] * 2.0f, 5000.0f));
    const double rmsC = poleD(rate, p[13]);
    const float rampC = pole(rate, 5.0f);
    CompShared &sh = *reinterpret_cast<CompShared *>(sharedState(h, r));
    if (hpHz != sh.usedHz) {
        sh.usedHz = hpHz;
        sh.hasHp = 0;
        if (hpHz > 0.0f && designBiquad(4, rate, hpHz, 0.0, 0.7071067811865476, sh.hp)) sh.hasHp = 1;
    }
    const uint32_t n = r.laneCount;
    float *lp[kMaxLanes];
    CompLane *st[kMaxLanes];
    float *ring[kMaxLanes];
    float *sideRing[kMaxLanes];  // ABI v35: the sidechain, delayed like the audio, so listening never changes latency
    for (uint32_t l = 0; l < n; ++l) {
        lp[l] = lanes[laneOf(r, l)];
        st[l] = reinterpret_cast<CompLane *>(laneState(h, r, l));
        ring[l] = reinterpret_cast<float *>(reinterpret_cast<uint8_t *>(st[l]) + up(sizeof(CompLane)));
        sideRing[l] = ring[l] + ringLen;
    }
    const uint32_t per = linked ? n : 1, groups = linked ? 1 : n;
    const uint32_t exLane = linked ? excludedIndex(r, r.paramCount >= 17 ? p[16] : 0.0f) : n;  // ABI v45: n = none
    double grMax[kMaxLanes] = {};
    float level[kMaxLanes];
    // E28 S7d, G35: the gain follower is sequential, so it runs per frame over a short chunk and records each frame's gain,
    // sidechain and the mix and listen ramps. The lookahead ring and the mix then run as block passes per lane.
    constexpr uint32_t kChunk = 64;
    static_assert(kChunk * kMaxLanes * 3 * sizeof(float) <= 64 * 1024, "chunk scratch stays small on the stack");
    float gainA[kMaxLanes][kChunk], gainNoMkA[kMaxLanes][kChunk], sideA[kMaxLanes][kChunk];
    float mixA[kChunk], lsSA[kChunk], lsDA[kChunk];
    static_assert(kChunk == kSideChunk, "the side-chain high-pass chunk matches the follower chunk");
    // E20 S10 part 4 (G14): without a feedback detector the side-chain high-pass input is the lane itself, so it runs for
    // the whole chunk in lane pairs ahead of the gain follower.
    const bool hpBulk = sh.hasHp != 0 && !feedback;
    double *zp[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) zp[l] = st[l]->z;
    float hpY[kMaxLanes][kSideChunk];
    for (uint32_t base = 0; base < frames; base += kChunk) {
      const uint32_t cn = std::min(kChunk, frames - base);
      if (hpBulk) sidechainHp(sh.hp, zp, lp, n, base, cn, hpY);
      bool listenAny = false;
      for (uint32_t c = 0; c < cn; ++c) {
        const uint32_t i = base + c;
        sh.mixS = mixT + rampC * (sh.mixS - mixT);
        sh.linkS = linkT + rampC * (sh.linkS - linkT);
        sh.listenSide = rampSnap(sh.listenSide, sideT, rampC);
        sh.listenDelta = rampSnap(sh.listenDelta, deltaT, rampC);
        const float link = sh.linkS;
        mixA[c] = sh.mixS;
        lsSA[c] = sh.listenSide;
        lsDA[c] = sh.listenDelta;
        const bool listening = lsSA[c] != 0.0f || lsDA[c] != 0.0f;
        listenAny = listenAny || listening;
        for (uint32_t g = 0; g < groups; ++g) {
            float loudest = 0.0f;
            for (uint32_t k = 0; k < per; ++k) {
                const uint32_t l = g * per + k;
                CompLane &ln = *st[l];
                const float feed = feedback ? db2lin(ln.gainDB) : 1.0f;
                const float xin = lp[l][i] * feed;
                const float y = hpBulk ? hpY[l][c] : sh.hasHp ? biquad(sh.hp, ln.z, xin) : xin;
                float d;
                if (rms) {
                    const double yy = std::min(std::fabs(y), 1e6f);
                    ln.meanSq = yy * yy + rmsC * (ln.meanSq - yy * yy);
                    d = static_cast<float>(std::sqrt(std::max(ln.meanSq, 0.0)));
                } else {
                    d = std::fabs(y);
                }
                level[l] = d;
                sideA[l][c] = y;
                if (l != exLane) loudest = std::max(loudest, d);
            }
            for (uint32_t k = 0; k < per; ++k) {
                const uint32_t l = g * per + k;
                CompLane &gs = *st[l];
                // ABI v45: the excluded lane (the LFE) is detected as the group's loudest, so it takes the group's gain.
                const float det = std::min(l == exLane ? loudest : link * loudest + (1.0f - link) * level[l], 1e6f);
                const float detLevel = lin2db(det, 1e-12f);
                const float target = upward ? dynlaw::upwardBoost(detLevel, thr, upS, knee, maxBoost, floorDb) + makeup
                                            : compTargetDb(detLevel, thr, slope, knee, makeup);
                double cf;
                if (target < gs.gainDB) {
                    cf = atk;
                } else if (pdr) {
                    // Upward (ABI v66): the depth is the lift, since the gain is above the make-up there, not below 0 dB.
                    const double depth = upward ? std::clamp((gs.gainDB - double(makeup)) / 12.0, 0.0, 1.0)
                                                : std::clamp(-gs.gainDB / 12.0, 0.0, 1.0);
                    cf = fast + depth * (slow - fast);
                } else {
                    cf = rel;
                }
                gs.gainDB = target + cf * (gs.gainDB - target);
                // E32 S5 (G8): the same recursion on the make-up-free target; upward: on the make-up-free lift.
                const double wantRed = upward ? double(target) - double(makeup) : double(makeup) - double(target);
                gs.redDB = wantRed + cf * (gs.redDB - wantRed);
                grMax[g] = std::max(grMax[g], gs.redDB);
                gainA[l][c] = db2lin(gs.gainDB);
                // Listen outputs never carry make-up: the delta is what the gain (without make-up) removed.
                if (listening) gainNoMkA[l][c] = db2lin(gs.gainDB - makeup);
            }
        }
      }
      for (uint32_t l = 0; l < n; ++l) {
        CompLane &gs = *st[l];
        float dryA[kChunk], scA[kChunk];
        std::memcpy(dryA, lp[l] + base, size_t(cn) * sizeof(float));
        if (ringLen != 0) {
            // A non-finite sample never enters the ring (it would be replayed ringLen frames later).
            float oldDry[kChunk];
            const uint32_t pos = gs.ringPos;
            gs.ringPos = ringExchange(ring[l], ringLen, pos, dryA, oldDry, cn);
            if (hasListen) {
                ringExchange(sideRing[l], ringLen, pos, sideA[l], scA, cn);
            } else {
                std::memcpy(scA, sideA[l], size_t(cn) * sizeof(float));
            }
            std::memcpy(dryA, oldDry, size_t(cn) * sizeof(float));
        } else {
            std::memcpy(scA, sideA[l], size_t(cn) * sizeof(float));
        }
        float *out = lp[l] + base;
        for (uint32_t c = 0; c < cn; ++c) {
            const float dry = dryA[c], gain = gainA[l][c], mix = mixA[c];
            const float wet = mix == 1.0f ? dry * gain : dry + mix * (dry * gain - dry);
            out[c] = wet;
        }
        if (listenAny) {
            for (uint32_t c = 0; c < cn; ++c) {
                const float lsS = lsSA[c], lsD = lsDA[c];
                if (lsS == 0.0f && lsD == 0.0f) continue;
                const float dry = dryA[c];
                const float delta = dry - dry * gainNoMkA[l][c];
                out[c] = std::max(0.0f, 1.0f - lsS - lsD) * out[c] + lsS * scA[c] + lsD * delta;
            }
        }
      }
    }
    double nowDb[kMaxLanes] = {};
    for (uint32_t l = 0; l < n; ++l) {
        heal(st[l]->z);
        heal(st[l]->gainDB);
        heal(st[l]->meanSq);
        heal(st[l]->redDB);
        nowDb[l / per] = std::max(nowDb[l / per], st[l]->redDB);  // E32 S4 (R8), S5 (G8)
    }
    if (upward) {
        // ABI v66: the lift is published as boostNow and boostMax; the reduction reads 0.
        for (uint32_t g = 0; g < groups; ++g) {
            for (uint32_t k = 0; k < per; ++k) {
                CompLane &ln = *st[g * per + k];
                atomicMaxFloat(ln.boostMaxBits, static_cast<float>(std::max(0.0, grMax[g])));
                ln.boostNowBits.store(floatToBits(static_cast<float>(std::max(0.0, nowDb[g]))), std::memory_order_relaxed);
                ln.grNowBits.store(0u, std::memory_order_relaxed);
            }
        }
        return;
    }
    // Every lane of a group reads the group's deepest reduction, as the shared gain did.
    const double *const nowPtr = nowDb;
    for (uint32_t g = 0; g < groups; ++g) {
        for (uint32_t k = 0; k < per; ++k) {
            CompLane &ln = *st[g * per + k];
            atomicMaxFloat(ln.grMaxBits, static_cast<float>(std::max(0.0, grMax[g])));
            ln.grNowBits.store(floatToBits(static_cast<float>(std::max(0.0, nowPtr[g]))), std::memory_order_relaxed);
            ln.boostNowBits.store(0u, std::memory_order_relaxed);  // ABI v66: no lift in downward mode
        }
    }
}

void runCompressor(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    if (compExtended(r)) {
        runCompressorX(h, r, lanes, frames);
        return;
    }
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    const float thr = p[0], ratio = p[1], knee = p[2], makeup = p[5], hpHz = p[8];
    const bool feedback = p[6] >= 0.5f, pdr = p[7] >= 0.5f, linked = p[9] >= 0.5f;
    const float slope = 1.0f / ratio - 1.0f;
    const double atk = poleD(rate, p[3]), rel = poleD(rate, p[4]);
    const double fast = poleD(rate, std::max(p[4] * 0.5f, 1.0f)), slow = poleD(rate, std::min(p[4] * 2.0f, 5000.0f));
    CompShared &sh = *reinterpret_cast<CompShared *>(sharedState(h, r));
    if (hpHz != sh.usedHz) {
        sh.usedHz = hpHz;
        sh.hasHp = 0;
        if (hpHz > 0.0f && designBiquad(4, rate, hpHz, 0.0, 0.7071067811865476, sh.hp)) sh.hasHp = 1;
    }
    const uint32_t n = r.laneCount;
    float *lp[kMaxLanes];
    CompLane *st[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) {
        lp[l] = lanes[laneOf(r, l)];
        st[l] = reinterpret_cast<CompLane *>(laneState(h, r, l));
    }
    const uint32_t per = linked ? n : 1, groups = linked ? 1 : n;
    double grMax[kMaxLanes] = {};
    const bool hpBulk = sh.hasHp != 0 && !feedback;  // E20 S10 part 4 (G14): see runCompressorX
    double *zp[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) zp[l] = st[l]->z;
    float hpY[kMaxLanes][kSideChunk];
    for (uint32_t base = 0; base < frames; base += kSideChunk) {
      const uint32_t cn = std::min(kSideChunk, frames - base);
      if (hpBulk) sidechainHp(sh.hp, zp, lp, n, base, cn, hpY);
      if (!feedback) {
        // E20 R3 critical path: without feedback the level of a group never depends on its own gain, so the chunk runs in three
        // passes (largest level over the group's lanes, the gain follower per sample, the gain applied lane by lane): the same
        // operations per sample as the loop below, without touching every lane's row for every frame.
        float detA[kSideChunk], gainA[kSideChunk];
        const float *rows[kMaxLanes];
        for (uint32_t l = 0; l < n; ++l) rows[l] = hpBulk ? hpY[l] : lp[l] + base;
        for (uint32_t g = 0; g < groups; ++g) {
            CompLane &gs = *st[g * per];
            absMaxRows(detA, rows + g * per, per, 0, cn);
            double gmax = grMax[g];
            for (uint32_t c = 0; c < cn; ++c) {
                const float det = std::min(detA[c], 1e6f);  // keeps an Inf input from poisoning the gain
                const float target = compTargetDb(lin2db(det, 1e-12f), thr, slope, knee, makeup);
                double cf;
                if (target < gs.gainDB) {
                    cf = atk;
                } else if (pdr) {
                    const double depth = std::clamp(-gs.gainDB / 12.0, 0.0, 1.0);
                    cf = fast + depth * (slow - fast);
                } else {
                    cf = rel;
                }
                gs.gainDB = target + cf * (gs.gainDB - target);
                const double wantRed = double(makeup) - double(target);  // E32 S5 (G8)
                gs.redDB = wantRed + cf * (gs.redDB - wantRed);
                gmax = std::max(gmax, gs.redDB);
                gainA[c] = db2lin(gs.gainDB);
            }
            grMax[g] = gmax;
            for (uint32_t k = 0; k < per; ++k) simd::mulVec(lp[g * per + k] + base, lp[g * per + k] + base, gainA, cn);
        }
        continue;
      }
      for (uint32_t c = 0; c < cn; ++c) {
        const uint32_t i = base + c;
        for (uint32_t g = 0; g < groups; ++g) {
            CompLane &gs = *st[g * per];
            const float feed = feedback ? db2lin(gs.gainDB) : 1.0f;
            float det = 0.0f;
            for (uint32_t k = 0; k < per; ++k) {
                const uint32_t l = g * per + k;
                const float xin = lp[l][i] * feed;
                const float y = hpBulk ? hpY[l][c] : sh.hasHp ? biquad(sh.hp, st[l]->z, xin) : xin;
                det = std::max(det, std::fabs(y));
            }
            det = std::min(det, 1e6f);  // keeps an Inf input from poisoning the gain
            const float target = compTargetDb(lin2db(det, 1e-12f), thr, slope, knee, makeup);
            double c;
            if (target < gs.gainDB) {
                c = atk;
            } else if (pdr) {
                const double depth = std::clamp(-gs.gainDB / 12.0, 0.0, 1.0);
                c = fast + depth * (slow - fast);
            } else {
                c = rel;
            }
            gs.gainDB = target + c * (gs.gainDB - target);
            const double wantRed = double(makeup) - double(target);  // E32 S5 (G8)
            gs.redDB = wantRed + c * (gs.redDB - wantRed);
            grMax[g] = std::max(grMax[g], gs.redDB);
            const float gain = db2lin(gs.gainDB);
            for (uint32_t k = 0; k < per; ++k) lp[g * per + k][i] *= gain;
        }
      }
    }
    for (uint32_t l = 0; l < n; ++l) {
        heal(st[l]->z);
        heal(st[l]->gainDB);
        heal(st[l]->redDB);
    }
    double nowRed[kMaxLanes];
    for (uint32_t g = 0; g < groups; ++g) nowRed[g] = st[g * per]->redDB;
    publishReduction(st, per, groups, grMax, makeup, nowRed);
}

// Expander gain computer (ABI v35): below the threshold the gain falls by (ratio - 1) dB per dB, with a quadratic soft knee
// centred on the threshold (the compressor's law mirrored, Giannoulis, Massberg and Reiss, JAES 60(6), 2012), floored at
// the range. Knee 0 is the v20 hard law.
float expTargetDb(float detDb, float thr, float ratio, float knee, float range) {
    const float over = detDb - thr, s = ratio - 1.0f;
    if (knee <= 0.0f) return over >= 0.0f ? 0.0f : std::max(s * over, range);
    const float half = knee * 0.5f;
    float c;
    if (over >= half) {
        c = 0.0f;
    } else if (over > -half) {
        const float k = over - half;
        c = -s * k * k / (2.0f * knee);
    } else {
        c = s * over;
    }
    return std::max(c, range);
}

// Stack: per-chunk arrays gainA/sideA/lsSA/lsDA (kMaxLanes x kChunk floats each) stay within the realtime stack budget.
// ABI v41: a 13-value block carries no ring; a 13-to-14 rebuild starts the ring empty and carries no gain state (documented in graph.h).
void runExpanderX(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    const float thr = p[0], ratio = p[1], range = p[2], knee = p[7], hpHz = p[10];
    const bool linked = p[5] >= 0.5f, rms = p[8] >= 0.5f;
    const uint32_t holdFrames = static_cast<uint32_t>(std::lround(static_cast<double>(p[6]) * rate / 1000.0));
    const float linkT = p[11] * 0.01f;
    const float sideT = p[12] == 1.0f ? 1.0f : 0.0f, deltaT = p[12] == 2.0f ? 1.0f : 0.0f;
    // ABI v43 (E32 S5): with the swap, Attack opens the gain (the gate convention) and Release closes it.
    const bool swapTiming = r.paramCount >= 15 && p[14] >= 0.5f;
    const double closeC = poleD(rate, swapTiming ? p[4] : p[3]), openC = poleD(rate, swapTiming ? p[3] : p[4]);
    const float rampC = pole(rate, 5.0f);
    const double rmsC = poleD(rate, p[9]);
    const uint32_t ringLen = r.paramCount >= 14 ? static_cast<uint32_t>(p[13]) : 0;
    ExpShared &sh = *reinterpret_cast<ExpShared *>(sharedState(h, r));
    if (hpHz != sh.usedHz) {
        sh.usedHz = hpHz;
        sh.hasHp = 0;
        if (hpHz > 0.0f && designBiquad(4, rate, hpHz, 0.0, 0.7071067811865476, sh.hp)) sh.hasHp = 1;
    }
    const uint32_t n = r.laneCount;
    float *lp[kMaxLanes];
    ExpLane *st[kMaxLanes];
    float *ring[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) {
        lp[l] = lanes[laneOf(r, l)];
        st[l] = reinterpret_cast<ExpLane *>(laneState(h, r, l));
        ring[l] = reinterpret_cast<float *>(reinterpret_cast<uint8_t *>(st[l]) + up(sizeof(ExpLane)));
    }
    const uint32_t per = linked ? n : 1, groups = linked ? 1 : n;
    const uint32_t exLane = linked ? excludedIndex(r, r.paramCount >= 16 ? p[15] : 0.0f) : n;  // ABI v45: n = none
    double grMax[kMaxLanes] = {};
    float level[kMaxLanes];
    // E33 S5a (ABI v41): the follower records each frame's gain, sidechain and listen weights; the lookahead ring and the
    // output then run as block passes per lane (the compressor's pattern). The detector reads the undelayed signal.
    float gainA[kMaxLanes][kSideChunk], sideA[kMaxLanes][kSideChunk], lsSA[kSideChunk], lsDA[kSideChunk];
    double *zp[kMaxLanes];  // E20 S10 part 4 (G14): the side-chain high-pass runs a chunk at a time in lane pairs (input is the lane)
    for (uint32_t l = 0; l < n; ++l) zp[l] = st[l]->z;
    float hpY[kMaxLanes][kSideChunk];
    for (uint32_t base = 0; base < frames; base += kSideChunk) {
      const uint32_t cn = std::min(kSideChunk, frames - base);
      if (sh.hasHp) sidechainHp(sh.hp, zp, lp, n, base, cn, hpY);
      for (uint32_t c = 0; c < cn; ++c) {
        const uint32_t i = base + c;
        sh.linkS = linkT + rampC * (sh.linkS - linkT);
        sh.listenSide = rampSnap(sh.listenSide, sideT, rampC);
        sh.listenDelta = rampSnap(sh.listenDelta, deltaT, rampC);
        const float link = sh.linkS, lsS = sh.listenSide, lsD = sh.listenDelta;
        lsSA[c] = lsS;
        lsDA[c] = lsD;
        for (uint32_t g = 0; g < groups; ++g) {
            float loudest = 0.0f;
            for (uint32_t k = 0; k < per; ++k) {
                const uint32_t l = g * per + k;
                ExpLane &ln = *st[l];
                const float y = sh.hasHp ? hpY[l][c] : lp[l][i];
                float d;
                if (rms) {
                    const double yy = std::min(std::fabs(y), 1e6f);
                    ln.meanSq = yy * yy + rmsC * (ln.meanSq - yy * yy);
                    d = static_cast<float>(std::sqrt(std::max(ln.meanSq, 0.0)));
                } else {
                    d = std::fabs(y);
                }
                level[l] = d;
                sideA[l][c] = y;
                if (l != exLane) loudest = std::max(loudest, d);
            }
            for (uint32_t k = 0; k < per; ++k) {
                const uint32_t l = g * per + k;
                ExpLane &gs = *st[l];
                const float det = std::min(l == exLane ? loudest : link * loudest + (1.0f - link) * level[l], 1e6f);
                const float detDb = lin2db(det, 1e-12f);
                float target = expTargetDb(detDb, thr, ratio, knee, range);
                // Hold: while the detector sits fully above the knee the counter is refilled; after it falls the gain
                // stays open for the hold time before the expansion may begin.
                if (detDb - thr >= knee * 0.5f) {
                    gs.holdCnt = holdFrames;
                } else if (gs.holdCnt != 0) {
                    --gs.holdCnt;
                    target = 0.0f;
                }
                const double cf = target < gs.gainDB ? closeC : openC;
                gs.gainDB = target + cf * (gs.gainDB - target);
                grMax[g] = std::max(grMax[g], -gs.gainDB);
                gainA[l][c] = db2lin(gs.gainDB);
            }
        }
      }
      for (uint32_t l = 0; l < n; ++l) {
        float dryA[kSideChunk], scA[kSideChunk];
        std::memcpy(dryA, lp[l] + base, size_t(cn) * sizeof(float));
        if (ringLen != 0) {
            // A non-finite sample never enters the ring (it would be replayed ringLen frames later). The sidechain is
            // delayed like the audio, so listening never changes latency.
            ExpLane &gs = *st[l];
            float oldDry[kSideChunk];
            const uint32_t pos = gs.ringPos;
            gs.ringPos = ringExchange(ring[l], ringLen, pos, dryA, oldDry, cn);
            ringExchange(ring[l] + ringLen, ringLen, pos, sideA[l], scA, cn);
            std::memcpy(dryA, oldDry, size_t(cn) * sizeof(float));
        } else {
            std::memcpy(scA, sideA[l], size_t(cn) * sizeof(float));
        }
        float *out = lp[l] + base;
        for (uint32_t c = 0; c < cn; ++c) {
            const float dry = dryA[c], wet = dry * gainA[l][c];
            const float lsS = lsSA[c], lsD = lsDA[c];
            out[c] = (lsS == 0.0f && lsD == 0.0f) ? wet : std::max(0.0f, 1.0f - lsS - lsD) * wet + lsS * scA[c] + lsD * (dry - wet);
        }
      }
    }
    for (uint32_t l = 0; l < n; ++l) {
        heal(st[l]->gainDB);
        heal(st[l]->meanSq);
        heal(st[l]->z);
    }
    // Per-lane gains: every lane of a group reads the group's deepest reduction.
    double nowDb[kMaxLanes] = {};
    for (uint32_t l = 0; l < n; ++l) nowDb[l / per] = std::max(nowDb[l / per], -st[l]->gainDB);
    for (uint32_t g = 0; g < groups; ++g) {
        for (uint32_t k = 0; k < per; ++k) {
            ExpLane &ln = *st[g * per + k];
            atomicMaxFloat(ln.grMaxBits, static_cast<float>(std::max(0.0, grMax[g])));
            ln.grNowBits.store(floatToBits(static_cast<float>(std::max(0.0, nowDb[g]))), std::memory_order_relaxed);
        }
    }
}

void runExpander(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    if (expExtended(r)) {
        runExpanderX(h, r, lanes, frames);
        return;
    }
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    const float thr = p[0], ratio = p[1], range = p[2];
    const bool linked = p[5] >= 0.5f;
    const double atk = poleD(rate, p[3]), rel = poleD(rate, p[4]);
    const uint32_t n = r.laneCount;
    float *lp[kMaxLanes];
    ExpLane *st[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) {
        lp[l] = lanes[laneOf(r, l)];
        st[l] = reinterpret_cast<ExpLane *>(laneState(h, r, l));
    }
    const uint32_t per = linked ? n : 1, groups = linked ? 1 : n;
    double grMax[kMaxLanes] = {};
    // E20 R3 critical path: a chunk runs in three passes (largest level over the group's lanes, the gain follower per
    // sample, the gain applied lane by lane) instead of one pass that touches every lane's row for every frame. Each sample
    // sees the same operations in the same order, so the output is bit-identical.
    float detA[kSideChunk], gainA[kSideChunk];
    for (uint32_t base = 0; base < frames; base += kSideChunk) {
        const uint32_t cn = std::min(kSideChunk, frames - base);
        for (uint32_t g = 0; g < groups; ++g) {
            ExpLane &gs = *st[g * per];
            absMaxRows(detA, lp + g * per, per, base, cn);
            double gmax = grMax[g];
            for (uint32_t c = 0; c < cn; ++c) {
                const float detDb = lin2db(std::min(detA[c], 1e6f), 1e-12f);
                const float target = detDb >= thr ? 0.0f : std::max((ratio - 1.0f) * (detDb - thr), range);
                const double cf = target < gs.gainDB ? atk : rel;
                gs.gainDB = target + cf * (gs.gainDB - target);
                gmax = std::max(gmax, -gs.gainDB);
                gainA[c] = db2lin(gs.gainDB);
            }
            grMax[g] = gmax;
            for (uint32_t k = 0; k < per; ++k) simd::mulVec(lp[g * per + k] + base, lp[g * per + k] + base, gainA, cn);
        }
    }
    for (uint32_t l = 0; l < n; ++l) heal(st[l]->gainDB);
    publishReduction(st, per, groups, grMax);
}

// ---- dynamic EQ --------------------------------------------------------------------

struct DqBand {
    double an[5], pr[5], sc[5];  // analysis, primary and secondary basis filters
    double atkC, relC, rmsC;  // double since E7 S4: a 1 s release or 200 ms window at 384 kHz is within a few float ulp of 1
    float usedShape;
    float usedFreq, usedQ, pad0, pad1;
};

struct DqShared {
    float bypassC;  // 5 ms pole for the static-gain and wet fades
    float pad[3];
    // DqBand bands[] follow
};

struct DqLaneBand {
    double aZ[2], pZ[2], sZ[2];
    double rms, dyn;  // double since E7 S4
    float stat, wet;
};

DqBand *dqBands(DqShared *s) { return reinterpret_cast<DqBand *>(s + 1); }

void dqDesign(uint32_t shape, double rate, double f, double q, DqBand &b) {
    const double w = 2.0 * 3.14159265358979323846 * f / rate;
    const double cw = std::cos(w), sw = std::sin(w);
    const double alpha = sw / (2.0 * q);
    const double a0 = 1.0 + alpha;
    const double a1 = -2.0 * cw / a0, a2 = (1.0 - alpha) / a0;
    const double bp[5] = {alpha / a0, 0.0, -alpha / a0, a1, a2};
    const double omc = 2.0 * std::sin(w * 0.5) * std::sin(w * 0.5);  // 1 - cos, without cancellation
    const double opc = 2.0 * std::cos(w * 0.5) * std::cos(w * 0.5);  // 1 + cos
    const double lp[5] = {omc * 0.5 / a0, omc / a0, omc * 0.5 / a0, a1, a2};
    const double hp[5] = {opc * 0.5 / a0, -opc / a0, opc * 0.5 / a0, a1, a2};
    const double id[5] = {1.0, 0.0, 0.0, 0.0, 0.0};
    const double *an = bp, *pr = bp, *sc = id;
    if (shape == 1) {
        an = pr = lp;
    } else if (shape == 2) {
        an = pr = hp;
    } else if (shape == 5) {
        an = bp;
        pr = lp;
        sc = hp;
    }
    std::memcpy(b.an, an, sizeof b.an);
    std::memcpy(b.pr, pr, sizeof b.pr);
    std::memcpy(b.sc, sc, sizeof b.sc);
}

void dqRefresh(const SnapHeader *h, const StageRec &r, DqShared *sh, const float *p) {
    const uint32_t nb = bandCountOf(r.paramCount);
    DqBand *bands = dqBands(sh);
    for (uint32_t b = 0; b < nb; ++b) {
        const float *prm = p + 1 + N60_DYN_EQ_BAND_PARAMS * b;
        DqBand &bc = bands[b];
        if (bc.usedShape != prm[0] || bc.usedFreq != prm[1] || bc.usedQ != prm[2]) {
            bc.usedShape = prm[0];
            bc.usedFreq = prm[1];
            bc.usedQ = prm[2];
            dqDesign(static_cast<uint32_t>(prm[0]), h->sampleRate, prm[1], prm[2], bc);
        }
        bc.atkC = poleD(h->sampleRate, prm[7]);
        bc.relC = poleD(h->sampleRate, prm[8]);
        bc.rmsC = poleD(h->sampleRate, prm[14]);
    }
}

float dqTargetDb(float detDb, const float *prm) {
    const uint32_t dir = static_cast<uint32_t>(prm[9]);
    float cut = 0.0f, boost = 0.0f;
    if ((dir == 0 || dir == 2) && detDb > prm[4] && prm[5] > 1.0f) {
        cut = std::max(-(detDb - prm[4]) * (1.0f - 1.0f / prm[5]), prm[6]);
    }
    if ((dir == 1 || dir == 2) && detDb < prm[10] && prm[11] > 1.0f) {
        boost = std::min((prm[10] - detDb) * (1.0f - 1.0f / prm[11]), prm[12]);
    }
    return cut + boost;
}

void runDynEq(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float *p = paramsOf(h, r);
    DqShared *sh = reinterpret_cast<DqShared *>(sharedState(h, r));
    dqRefresh(h, r, sh, p);
    const DqBand *bands = dqBands(sh);
    const uint32_t nb = bandCountOf(r.paramCount);
    const bool linked = p[0] >= 0.5f;
    const uint32_t n = r.laneCount;
    float *lp[kMaxLanes];
    DqLaneBand *lb[kMaxLanes];
    for (uint32_t l = 0; l < n; ++l) {
        lp[l] = lanes[laneOf(r, l)];
        lb[l] = reinterpret_cast<DqLaneBand *>(laneState(h, r, l));
    }
    const uint32_t per = linked ? n : 1, groups = linked ? 1 : n;
    const float bypassC = sh->bypassC;
    // E20 S10 part 5 (G14): the three basis filters of a band (analysis, primary, secondary) depend only on the band's input
    // (the previous band's output), never on the band's gain, so they run for a whole chunk in lane pairs through
    // simd::biquadPair, band by band; only the detector and gain follower stay per sample. Each band's input is complete for
    // the chunk before the band runs, because bands are serial and lanes never mix except in the linked detector (which
    // reads the filtered values, not state). Scratch: 3 x 32 x lanes floats on the stack (24 KB at 64 lanes, G39 limit 64 KB).
    constexpr uint32_t kDqChunk = 32;
    static_assert(3 * kDqChunk * kMaxLanes * sizeof(float) <= 24 * 1024, "dynamic EQ chunk scratch stays small on the stack");
    float aY[kMaxLanes][kDqChunk], pY[kMaxLanes][kDqChunk], sY[kMaxLanes][kDqChunk] = {};  // sY is read only for tilt bands; zeroed so no path reads indeterminate data (G43)
    double *zA[kMaxLanes], *zP[kMaxLanes], *zS[kMaxLanes];
    for (uint32_t base = 0; base < frames; base += kDqChunk) {
        const uint32_t cn = std::min(kDqChunk, frames - base);
        for (uint32_t b = 0; b < nb; ++b) {
            const float *prm = p + 1 + N60_DYN_EQ_BAND_PARAMS * b;
            const DqBand &bc = bands[b];
            const bool tilt = prm[0] == 5.0f;
            for (uint32_t l = 0; l < n; ++l) {
                zA[l] = lb[l][b].aZ;
                zP[l] = lb[l][b].pZ;
                zS[l] = lb[l][b].sZ;
            }
            sidechainHp(bc.an, zA, lp, n, base, cn, aY);
            sidechainHp(bc.pr, zP, lp, n, base, cn, pY);
            if (tilt) sidechainHp(bc.sc, zS, lp, n, base, cn, sY);
            // E20 R3 critical path: per group, the chunk runs in three passes (level over the group's lanes, the detector and gain
            // follower per sample, the band's correction added lane by lane), with the same operations per sample as a loop over
            // frames that visits every lane's row each time, so the output is bit-identical.
            const bool rmsDet = prm[13] >= 0.5f;
            float peakA[kDqChunk], powerA[kDqChunk], lowA[kDqChunk], highA[kDqChunk], flatA[kDqChunk];
            for (uint32_t g = 0; g < groups; ++g) {
                DqLaneBand &hold = lb[g * per][b];
                for (uint32_t c = 0; c < cn; ++c) {
                    peakA[c] = 0.0f;
                    powerA[c] = 0.0f;
                }
                for (uint32_t k = 0; k < per; ++k) {
                    const float *row = aY[g * per + k];
                    for (uint32_t c = 0; c < cn; ++c) {
                        const float a = std::clamp(row[c], -1e6f, 1e6f);
                        const float m = std::fabs(a);
                        peakA[c] = peakA[c] < m ? m : peakA[c];
                        powerA[c] += a * a;
                    }
                }
                for (uint32_t c = 0; c < cn; ++c) {
                    float det;
                    if (rmsDet) {
                        const double inst = double(powerA[c]) / double(per);
                        hold.rms = inst + bc.rmsC * (hold.rms - inst);
                        det = static_cast<float>(std::sqrt(std::max(hold.rms, 0.0)));
                    } else {
                        det = peakA[c];
                        hold.rms = double(det) * double(det);
                    }
                    const float target = dqTargetDb(lin2db(det, 1e-20f), prm);
                    const double cf = std::fabs(double(target)) > std::fabs(hold.dyn) ? bc.atkC : bc.relC;
                    hold.dyn = target + cf * (hold.dyn - target);
                    hold.stat = prm[3] + bypassC * (hold.stat - prm[3]);
                    hold.wet = 1.0f + bypassC * (hold.wet - 1.0f);
                    const float total = std::clamp(hold.stat + static_cast<float>(hold.dyn), -42.0f, 18.0f);
                    const float half = 0.5f * total;
                    lowA[c] = tilt ? (db2lin(-half) - 1.0f) * hold.wet : 0.0f;
                    highA[c] = tilt ? (db2lin(half) - 1.0f) * hold.wet : 0.0f;
                    flatA[c] = (db2lin(total) - 1.0f) * hold.wet;
                }
                for (uint32_t k = 0; k < per; ++k) {
                    const uint32_t l = g * per + k;
                    float *x = lp[l] + base;
                    const float *pr = pY[l], *sc = sY[l];
                    if (tilt) {
                        for (uint32_t c = 0; c < cn; ++c) x[c] = x[c] + lowA[c] * pr[c] + highA[c] * sc[c];
                    } else {
                        for (uint32_t c = 0; c < cn; ++c) x[c] = x[c] + flatA[c] * pr[c];
                    }
                }
            }
        }
    }
    for (uint32_t l = 0; l < n; ++l) {
        for (uint32_t b = 0; b < nb; ++b) {
            heal(lb[l][b].aZ);
            heal(lb[l][b].pZ);
            heal(lb[l][b].sZ);
            heal(lb[l][b].dyn);
            heal(lb[l][b].rms);
            heal(lb[l][b].stat);
        }
    }
}

// ---- spectral denoiser -------------------------------------------------------------

struct DnShared {
    uint32_t n, bins, hop, quality;
    uint32_t filled, sinceFrame, w, o;  // stream position, common to every lane
    uint32_t adaptiveFrames, adaptiveTarget, adaptiveBlocks, lastRevision;
    uint32_t captureCollected, captureTarget;
    float windowSum;
    bool adaptiveFresh, profileReady, captured, captureActive;
    bool history, pad[3];
    // ABI v70 readback (realtime writes, the control thread reads; relaxed). Nothing here feeds the audio path.
    std::atomic<uint32_t> flagBits, progressBits, noiseBits, meanBits, maxBits, framesRun;
};

struct DnLayout {
    size_t plan, window, noise, aMin, capSum, prevEnh, linked, target, smooth, total;
};

DnLayout dnLayout(uint32_t n) {
    DnLayout L;
    const size_t bins = n / 2 + 1;
    size_t off = up(sizeof(DnShared));
    L.plan = off;
    off += up(fft::planBytes(n));
    L.window = off;
    off += up(sizeof(float) * n);
    auto bin = [&](size_t &slot) {
        slot = off;
        off += up(sizeof(float) * bins);
    };
    bin(L.noise);
    bin(L.aMin);
    bin(L.capSum);
    bin(L.prevEnh);
    bin(L.linked);
    bin(L.target);
    bin(L.smooth);
    L.total = off;
    return L;
}

// Per-lane layout: float in[n]; float acc[2n]; Complex spec[n].
size_t dnLaneBytes(uint32_t n) { return up(sizeof(float) * 3 * n + sizeof(Complex) * n); }

struct DnTuning {
    float minGain, alpha, attack, release;
    uint32_t radius;
    float dehiss;
};

DnTuning dnTuning(uint32_t id) {
    switch (id) {
        case 0: return {0.35f, 0.97f, 0.82f, 0.45f, 2, 0.0f};
        case 2: return {0.08f, 0.94f, 0.68f, 0.30f, 1, 0.0f};
        case 3: return {0.18f, 0.96f, 0.78f, 0.35f, 2, 1.0f};
        default: return {0.20f, 0.96f, 0.75f, 0.35f, 1, 0.0f};  // standard and custom
    }
}

struct DnView {
    DnShared *s;
    const void *plan;
    float *window, *noise, *aMin, *capSum, *prevEnh, *linked, *target, *smooth;
};

DnView dnView(uint8_t *base) {
    DnShared *s = reinterpret_cast<DnShared *>(base);
    const DnLayout L = dnLayout(s->n);
    return {s, base + L.plan, reinterpret_cast<float *>(base + L.window), reinterpret_cast<float *>(base + L.noise),
            reinterpret_cast<float *>(base + L.aMin), reinterpret_cast<float *>(base + L.capSum),
            reinterpret_cast<float *>(base + L.prevEnh), reinterpret_cast<float *>(base + L.linked),
            reinterpret_cast<float *>(base + L.target), reinterpret_cast<float *>(base + L.smooth)};
}

// Learns, or captures, the per-bin noise power from the linked power spectrum.
void dnUpdateProfile(DnView &V, double rate, float ceilingPower) {
    DnShared &S = *V.s;
    const uint32_t bins = S.bins;
    if (S.adaptiveTarget == 0) {
        S.adaptiveTarget = std::max<uint32_t>(4, static_cast<uint32_t>(std::ceil(rate * 1.0 / S.hop)));
    }
    if (S.captureActive) {
        const bool first = S.captureCollected == 0;
        for (uint32_t b = 0; b < bins; ++b) V.capSum[b] = first ? V.linked[b] : V.capSum[b] + V.linked[b];
        if (++S.captureCollected >= S.captureTarget) {
            const float scale = 1.0f / static_cast<float>(S.captureCollected);
            for (uint32_t b = 0; b < bins; ++b) V.noise[b] = std::max(V.capSum[b] * scale, 1e-20f);
            S.profileReady = S.captured = true;
            S.captureActive = false;
            S.history = false;
            S.adaptiveFrames = 0;
            S.adaptiveFresh = true;
        }
        return;
    }
    if (S.captured) return;
    // Adaptive learning is conservative: bins above the threshold are treated as program
    // content and never promoted into the noise model.
    const bool first = S.adaptiveFresh;
    for (uint32_t b = 0; b < bins; ++b) {
        if (V.linked[b] <= ceilingPower) {
            V.aMin[b] = first ? V.linked[b] : std::min(V.aMin[b], V.linked[b]);
        } else if (first) {
            V.aMin[b] = 3.4028235e38f;
        }
    }
    S.adaptiveFresh = false;
    if (++S.adaptiveFrames < S.adaptiveTarget) return;
    bool learned = false;
    for (uint32_t b = 0; b < bins; ++b) {
        if (V.aMin[b] == 3.4028235e38f) {
            if (S.adaptiveBlocks == 0) V.noise[b] = 0.0f;
            continue;
        }
        learned = true;
        float cand = std::max(V.aMin[b], 1e-20f);
        if (S.adaptiveBlocks == 0 || V.noise[b] <= 0.0f) {
            V.noise[b] = cand;
        } else {
            const float prev = V.noise[b];
            if (cand > prev) cand = std::min(cand, prev * 1.2589254f);  // at most +1 dB per block
            const float c = cand < prev ? 0.55f : 0.90f;
            V.noise[b] = c * prev + (1.0f - c) * cand;
        }
    }
    if (learned) {
        const bool was = S.profileReady;
        ++S.adaptiveBlocks;
        if (S.adaptiveBlocks >= 2) S.profileReady = true;
        if (!was && S.profileReady) S.history = false;
    }
    S.adaptiveFrames = 0;
    S.adaptiveFresh = true;
}

// The noise estimate of a ready profile, dBFS: the power of its bins, each one-sided (0 Hz and Nyquist count whole).
float dnNoiseDb(const DnView &V) {
    const DnShared &S = *V.s;
    if (!S.profileReady) return -120.0f;
    double sum = 0.0;
    for (uint32_t b = 0; b < S.bins; ++b) sum += (b == 0 || b + 1 == S.bins ? 1.0 : 0.5) * static_cast<double>(V.noise[b]);
    return static_cast<float>(10.0 * std::log10(std::max(sum, 1e-20)));
}

// Readback only: -20 log10(g) of a normal g in (0, 1], within 4e-5 dB, without a library log for each bin of a frame.
// ln m = 2 atanh((m - 1) / (m + 1)), three terms, for m in [sqrt(1/2), sqrt(2)).
inline float dnReductionDb(float g) N60_RT_NONBLOCKING {
    const uint32_t bits = floatToBits(g);
    const uint32_t shift = bits - 0x3f3504f3u;                     // sqrt(1/2)
    const float e = static_cast<float>(static_cast<int32_t>(shift) >> 23);
    const float m = bitsToFloat((shift & 0x007fffffu) + 0x3f3504f3u);
    const float t = (m - 1.0f) / (m + 1.0f), t2 = t * t;
    return -8.685889638f * (e * 0.693147181f + 2.0f * t * (1.0f + t2 * (1.0f / 3.0f + t2 * 0.2f)));
}

void dnFrame(SnapHeader *h, const StageRec &r, DnView &V, const float *p, const DnTuning &T,
             uint8_t *const *laneBase, uint32_t nLanes) {
    DnShared &S = *V.s;
    const uint32_t n = S.n, bins = S.bins, nyq = n / 2;
    const double rate = h->sampleRate;
    (void)r;
    Complex *spec[kMaxLanes];
    float *in[kMaxLanes], *acc[kMaxLanes];
    for (uint32_t l = 0; l < nLanes; ++l) {
        in[l] = reinterpret_cast<float *>(laneBase[l]);
        acc[l] = in[l] + n;
        spec[l] = reinterpret_cast<Complex *>(laneBase[l] + sizeof(float) * 3 * size_t(n));
        for (uint32_t idx = 0; idx < n; ++idx) {
            spec[l][idx] = {in[l][(S.w + idx) & (n - 1)] * V.window[idx], 0.0f};
        }
        fft::forward(V.plan, spec[l]);
    }
    const float ws = S.windowSum;
    for (uint32_t b = 0; b < bins; ++b) {
        const float sc = (b == 0 || b == nyq) ? 1.0f / ws : 2.0f / ws;
        float pw = 0.0f;
        for (uint32_t l = 0; l < nLanes; ++l) {
            const Complex c = spec[l][b];
            pw = std::max(pw, (c.re * c.re + c.im * c.im) * sc * sc);
        }
        V.linked[b] = pw;
    }
    const float reduction = p[2];
    const float thresholdPower = std::pow(10.0f, p[3] / 10.0f);
    dnUpdateProfile(V, rate, thresholdPower);

    const bool protectOn = p[4] >= 0.5f;
    const double protLo = p[5], protHi = p[6];
    auto isProtected = [&](uint32_t b) {
        if (!protectOn) return false;
        const double f = static_cast<double>(b) * rate / n;
        return f >= protLo && f <= protHi;
    };
    const bool history = S.history && S.profileReady;
    for (uint32_t b = 0; b < bins; ++b) {
        float target = 1.0f;
        if (S.profileReady && reduction > 0.0f && !isProtected(b)) {
            float noise = std::min(std::max(V.noise[b], 1e-20f), thresholdPower);
            if (T.dehiss > 0.0f) {
                const double f = static_cast<double>(b) * rate / n;
                const double nyqHz = rate * 0.5;
                const float hw = nyqHz > 3000.0 ? std::clamp(static_cast<float>((f - 3000.0) / (nyqHz - 3000.0)), 0.0f, 1.0f) : 0.0f;
                noise *= 1.0f + 1.5f * T.dehiss * hw;
            }
            const float power = std::max(V.linked[b], 1e-20f);
            const float posterior = power / std::max(noise, 1e-20f);
            const float inst = std::max(posterior - 1.0f, 0.0f);
            const float prev = history ? V.prevEnh[b] / std::max(noise, 1e-20f) : 0.0f;
            const float prior = T.alpha * prev + (1.0f - T.alpha) * inst;
            const float wiener = prior / (1.0f + prior);
            target = std::pow(std::max(wiener, T.minGain), reduction);
        }
        V.target[b] = std::clamp(target, T.minGain, 1.0f);
    }
    const int radius = static_cast<int>(T.radius);
    float least = 1.0f;            // readback only, like the two sums
    double takenDb = 0.0, power = 0.0;
    for (uint32_t b = 0; b < bins; ++b) {
        float target = V.target[b];
        if (radius > 0 && !isProtected(b)) {
            double sum = 0.0, wsum = 0.0;
            for (int nb = static_cast<int>(b) - radius; nb <= static_cast<int>(b) + radius; ++nb) {
                if (nb < 0 || nb >= static_cast<int>(bins)) continue;
                const int d = nb > static_cast<int>(b) ? nb - static_cast<int>(b) : static_cast<int>(b) - nb;
                const double wgt = static_cast<double>(radius + 1 - d);
                sum += static_cast<double>(V.target[nb]) * wgt;
                wsum += wgt;
            }
            if (wsum > 0.0) target = static_cast<float>(sum / wsum);
        }
        if (isProtected(b)) target = 1.0f;
        const float prev = history ? V.smooth[b] : 1.0f;
        const float c = target < prev ? T.attack : T.release;
        const float gain = std::clamp(target + c * (prev - target), T.minGain, 1.0f);
        V.smooth[b] = gain;
        least = std::min(least, gain);
        power += static_cast<double>(V.linked[b]);
        takenDb += static_cast<double>(dnReductionDb(gain)) * static_cast<double>(V.linked[b]);
        V.prevEnh[b] = V.linked[b] * gain * gain;
        for (uint32_t l = 0; l < nLanes; ++l) {
            spec[l][b].re *= gain;
            spec[l][b].im *= gain;
            if (b > 0 && b < nyq) {
                spec[l][n - b].re *= gain;
                spec[l][n - b].im *= gain;
            }
        }
    }
    S.history = S.profileReady;
    S.noiseBits.store(floatToBits(dnNoiseDb(V)), std::memory_order_relaxed);
    S.meanBits.store(floatToBits(power > 1e-20 ? static_cast<float>(takenDb / power) : 0.0f), std::memory_order_relaxed);
    S.maxBits.store(floatToBits(least < 1.0f ? -20.0f * std::log10(std::max(least, 1e-9f)) : 0.0f), std::memory_order_relaxed);
    S.framesRun.fetch_add(1u, std::memory_order_relaxed);
    for (uint32_t l = 0; l < nLanes; ++l) {
        fft::inverse(V.plan, spec[l]);
        for (uint32_t idx = 0; idx < n; ++idx) {
            acc[l][(S.o + 1 + idx) & (2 * n - 1)] += spec[l][idx].re * V.window[idx];
        }
    }
}

void runDenoiser(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    const float *p = paramsOf(h, r);
    DnView V = dnView(sharedState(h, r));
    DnShared &S = *V.s;
    const DnTuning T = dnTuning(static_cast<uint32_t>(p[0]));
    const uint32_t n = S.n;
    // Profile commands run once when the revision changes (checked at block start).
    const uint32_t revision = static_cast<uint32_t>(p[8]);
    if (revision != S.lastRevision) {
        S.lastRevision = revision;
        const uint32_t cmd = static_cast<uint32_t>(p[7]);
        if (cmd == 2) {
            S.profileReady = S.captured = S.captureActive = false;
            S.history = false;
            S.adaptiveBlocks = 0;
            S.captureCollected = S.captureTarget = 0;
            S.adaptiveFrames = 0;
            S.adaptiveFresh = true;
        } else if (cmd == 1) {
            S.captureCollected = 0;
            S.captureTarget = std::max<uint32_t>(4, static_cast<uint32_t>(std::ceil(h->sampleRate * 1.0 / S.hop)));
            S.captureActive = true;
        }
    }
    const uint32_t nl = r.laneCount;
    uint8_t *laneBase[kMaxLanes];
    float *lp[kMaxLanes], *in[kMaxLanes], *acc[kMaxLanes];
    for (uint32_t l = 0; l < nl; ++l) {
        laneBase[l] = laneState(h, r, l);
        lp[l] = lanes[laneOf(r, l)];
        in[l] = reinterpret_cast<float *>(laneBase[l]);
        acc[l] = in[l] + n;
    }
    for (uint32_t i = 0; i < frames; ++i) {
        for (uint32_t l = 0; l < nl; ++l) in[l][S.w] = lp[l][i];
        S.w = (S.w + 1) & (n - 1);
        if (S.filled < n) ++S.filled;
        ++S.sinceFrame;
        if (S.filled == n && S.sinceFrame >= S.hop) {
            S.sinceFrame = 0;
            dnFrame(h, r, V, p, T, laneBase, nl);
        }
        for (uint32_t l = 0; l < nl; ++l) {
            lp[l][i] = acc[l][S.o];
            acc[l][S.o] = 0.0f;
        }
        S.o = (S.o + 1) & (2 * n - 1);
    }
    const float progress = S.captureActive && S.captureTarget > 0
        ? std::min(1.0f, static_cast<float>(S.captureCollected) / static_cast<float>(S.captureTarget)) : (S.captured ? 1.0f : 0.0f);
    S.progressBits.store(floatToBits(progress), std::memory_order_relaxed);
    if (!S.profileReady) S.noiseBits.store(floatToBits(-120.0f), std::memory_order_relaxed);  // a reset profile, at once
    S.flagBits.store((S.profileReady ? 1u : 0u) | (S.captured ? 2u : 0u) | (S.captureActive ? 4u : 0u), std::memory_order_relaxed);
}

// ---- program FIR -------------------------------------------------------------------

constexpr uint32_t kPart = N60_FIR_PARTITION_FRAMES;  // 256
constexpr uint32_t kFft = 2 * kPart;                  // 512
constexpr uint32_t kFirBins = kPart + 1;              // 257

struct FirShared {
    uint32_t parts, taps, hashLo, hashHi;  // hash: FNV-1a of the tap bit patterns (identity for state carry)
};
// epoch: which SnapHeader::historyEpoch the lane state belongs to (a mismatch means the history is stale and is
// dropped, O(1), before the lane runs). valid: partition spectra written since then (capped at the part count);
// only those take part in the multiply-accumulate, so stale spectra never need clearing.
struct FirLane {
    uint32_t fill, head, epoch, valid;
};

struct FirLayout {
    size_t plan, spectra, work, acc, total;
};
FirLayout firLayout(uint32_t parts) {
    FirLayout L;
    size_t off = up(sizeof(FirShared));
    L.plan = off;
    off += up(fft::planBytes(kFft));
    L.spectra = off;
    off += up(sizeof(Complex) * kFirBins * parts);
    L.work = off;
    off += up(sizeof(Complex) * kFft);
    L.acc = off;
    off += up(sizeof(Complex) * kFft);
    L.total = off;
    return L;
}
// Per-lane: header, float in[512], float out[256], Complex fdl[parts * 257].
size_t firLaneBytes(uint32_t parts) {
    return up(sizeof(FirLane) + sizeof(float) * (kFft + kPart) + sizeof(Complex) * kFirBins * parts);
}
uint32_t firParts(uint32_t taps) { return (taps + kPart - 1) / kPart; }
uint64_t firTapHash(const float *p, uint32_t n) {
    uint64_t h = 1469598103934665603ull;
    for (uint32_t i = 0; i < n; ++i) {
        uint32_t b;
        std::memcpy(&b, &p[i], sizeof b);
        h = (h ^ b) * 1099511628211ull;
    }
    return h;
}

// One partitioned-convolution context: shared plan and spectra, plus the scratch buffers (used by one lane at a time).
struct FirCtx {
    const void *plan;
    const Complex *H;
    Complex *work, *acc;
    uint32_t P;
};

// One sample through a partitioned convolver: returns the output of the block before (256 frames of latency).
inline float firStep(const FirCtx &c, FirLane &st, float *in, float *out, Complex *fdl, float x) {
    const float y = out[st.fill];
    in[kPart + st.fill] = x;
    if (++st.fill < kPart) return y;
    st.fill = 0;
    Complex *work = c.work, *acc = c.acc;
    for (uint32_t k = 0; k < kFft; ++k) work[k] = {in[k], 0.0f};
    fft::forward(c.plan, work);
    std::memcpy(fdl + size_t(st.head) * kFirBins, work, sizeof(Complex) * kFirBins);
    if (st.valid < c.P) ++st.valid;
    for (uint32_t k = 0; k < kFirBins; ++k) acc[k] = {0.0f, 0.0f};
    uint32_t slot = st.head;
    for (uint32_t q = 0; q < st.valid; ++q) {
        const Complex *xs = fdl + size_t(slot) * kFirBins;
        const Complex *hq = c.H + size_t(q) * kFirBins;
        for (uint32_t k = 0; k < kFirBins; ++k) {
            acc[k].re += hq[k].re * xs[k].re - hq[k].im * xs[k].im;
            acc[k].im += hq[k].re * xs[k].im + hq[k].im * xs[k].re;
        }
        slot = slot == 0 ? c.P - 1 : slot - 1;
    }
    for (uint32_t k = 1; k < kPart; ++k) acc[kFft - k] = {acc[k].re, -acc[k].im};
    fft::inverse(c.plan, acc);
    for (uint32_t j = 0; j < kPart; ++j) out[j] = acc[kPart + j].re;
    std::memcpy(in, in + kPart, sizeof(float) * kPart);
    st.head = st.head + 1 == c.P ? 0 : st.head + 1;
    return y;
}

// Non-uniform engine (ABI v20, firScheme 1).
void runFirNonUniform(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        float *buf = lanes[laneOf(r, l)];
        if (!dspFirLaneReady(h, r, l)) {
            std::memset(buf, 0, sizeof(float) * frames);  // still clearing: silent, input dropped
            continue;
        }
        dspFirLaneRun(h, r, l, buf, frames, nullptr, h->tailHost);
    }
}

void runFir(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    if (h->firScheme == N60_FIR_SCHEME_NONUNIFORM) {
        runFirNonUniform(h, r, lanes, frames);
        return;
    }
    uint8_t *shBase = sharedState(h, r);
    const FirShared &S = *reinterpret_cast<FirShared *>(shBase);
    const FirLayout L = firLayout(S.parts);
    const FirCtx ctx{shBase + L.plan, reinterpret_cast<const Complex *>(shBase + L.spectra),
                     reinterpret_cast<Complex *>(shBase + L.work), reinterpret_cast<Complex *>(shBase + L.acc), S.parts};
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        uint8_t *lb = laneState(h, r, l);
        FirLane &st = *reinterpret_cast<FirLane *>(lb);
        float *in = reinterpret_cast<float *>(lb + sizeof(FirLane));
        float *out = in + kFft;
        Complex *fdl = reinterpret_cast<Complex *>(out + kPart);
        if (st.epoch != h->historyEpoch) {
            st.epoch = h->historyEpoch;
            st.fill = 0;
            st.head = 0;
            st.valid = 0;
            std::memset(in, 0, sizeof(float) * (kFft + kPart));
        }
        float *buf = lanes[laneOf(r, l)];
        for (uint32_t i = 0; i < frames; ++i) buf[i] = firStep(ctx, st, in, out, fdl, buf[i]);
    }
}

// ---- two-band room FIR (ABI v15, E10 S3) -------------------------------------------
// Full-rate FIR (delayed) + half-band decimate / low-rate FIR / half-band interpolate, summed. See graph.h.

constexpr uint32_t kHbK = kHalfbandK;                 // half-band length 4K+1 = 73 taps, delay 2K per filter
constexpr uint32_t kHbOdd = 2 * kHbK;         // non-zero off-centre taps on one side of the centre (odd offsets)
constexpr uint32_t kHbRing = 128;             // power of two >= 4K+1
constexpr uint32_t kRfMaxLevels = 5;          // D = 32
constexpr uint32_t kRfDelayPerLevel = 4 * kHbK;

struct RfLevel {
    uint32_t phase, dpos, zpos, pad;
    float dec[kHbRing];  // input history of the decimator
    float z[kHbRing];    // inner-rate results feeding the interpolator
};
struct RfHead {
    FirLane full, low;
    uint32_t ringPos, ringFill, pad[2];  // ringFill: slots written since the last reset (the rest read as zero)
    RfLevel lv[kRfMaxLevels];
};
struct RfShared {
    uint32_t D, levels, taps1, taps2, parts1, parts2, delay, lowLatency, hashLo, hashHi, extra, pad;
    float hodd[kHbOdd];  // h[2i+1] of the half-band, i = 0..2K-1 (centre tap is 0.5)
};
struct RfLayout {
    size_t plan, spec1, spec2, work, acc, total;
};
struct RfLaneLayout {
    size_t in1, in2, ring, fdl1, fdl2, total;
};

uint32_t rfLevels(uint32_t D) { return D <= 1 ? 0u : static_cast<uint32_t>(std::countr_zero(D)); }
bool rfValidD(float d) { return d == 1.0f || d == 2.0f || d == 4.0f || d == 8.0f || d == 16.0f || d == 32.0f; }
// Latency of the low path in full-rate frames; the full-rate path is delayed by the difference to 256.
uint32_t rfLowLatency(uint32_t D) { return kRfDelayPerLevel * (D - 1) + kPart * D; }
uint32_t rfDelay(uint32_t D) { return rfLowLatency(D) - kPart; }
// ABI v16: an optional fourth header word E (full-rate pure delay in frames) sits before the taps when paramCount is
// 4 + N + M; the full-rate path takes E extra delay frames, so a long design delay need not be stored as leading zeros.
bool rfHasExtra(const float *p, uint32_t paramCount) {
    return static_cast<uint64_t>(paramCount) == 4ull + static_cast<uint32_t>(p[1]) + static_cast<uint32_t>(p[2]);
}
uint32_t rfExtraOf(const float *p, uint32_t paramCount) { return rfHasExtra(p, paramCount) ? static_cast<uint32_t>(p[3]) : 0u; }

RfLayout rfLayout(uint32_t p1, uint32_t p2) {
    RfLayout L;
    size_t off = up(sizeof(RfShared));
    L.plan = off;
    off += up(fft::planBytes(kFft));
    L.spec1 = off;
    off += up(sizeof(Complex) * kFirBins * p1);
    L.spec2 = off;
    off += up(sizeof(Complex) * kFirBins * p2);
    L.work = off;
    off += up(sizeof(Complex) * kFft);
    L.acc = off;
    off += up(sizeof(Complex) * kFft);
    L.total = off;
    return L;
}
RfLaneLayout rfLaneLayout(uint32_t p1, uint32_t p2, uint32_t delay) {
    RfLaneLayout L;
    size_t off = up(sizeof(RfHead));
    L.in1 = off;
    off += up(sizeof(float) * (kFft + kPart));
    L.in2 = off;
    off += up(sizeof(float) * (kFft + kPart));
    L.ring = off;
    off += up(sizeof(float) * delay);
    L.fdl1 = off;
    off += up(sizeof(Complex) * kFirBins * p1);
    L.fdl2 = off;
    off += up(sizeof(Complex) * kFirBins * p2);
    L.total = off;
    return L;
}

// Everything the per-sample chain needs, resolved once per block.
struct RfCtx {
    FirCtx full, low;
    const float *hodd;
    uint32_t levels;
    float *in2, *out2;
    Complex *fdl2;
    FirLane *lowState;
    RfLevel *lv;
};

// Sample `x` at the rate of `level` (0 = full rate); returns the interpolated low-band output at that rate.
float rfChain(const RfCtx &c, uint32_t level, float x) {
    if (level == c.levels) return firStep(c.low, *c.lowState, c.in2, c.out2, c.fdl2, x);
    RfLevel &L = c.lv[level];
    L.dec[L.dpos++ & (kHbRing - 1)] = x;
    const bool even = L.phase == 0;
    L.phase ^= 1u;
    if (even) {
        float acc = 0.5f * L.dec[(L.dpos - 1 - 2 * kHbK) & (kHbRing - 1)];
        for (uint32_t i = 0; i < kHbOdd; ++i) acc += c.hodd[i] * L.dec[(L.dpos - 2 - 2 * i) & (kHbRing - 1)];
        const float z = rfChain(c, level + 1, acc);
        L.z[L.zpos++ & (kHbRing - 1)] = z;
        return L.z[(L.zpos - 1 - kHbK) & (kHbRing - 1)];
    }
    float a = 0.0f;
    for (uint32_t i = 0; i < kHbOdd; ++i) a += c.hodd[i] * L.z[(L.zpos - 1 - i) & (kHbRing - 1)];
    return 2.0f * a;
}

void runRoomFirTwoBand(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) {
    uint8_t *shBase = sharedState(h, r);
    const RfShared &S = *reinterpret_cast<RfShared *>(shBase);
    const RfLayout L = rfLayout(S.parts1, S.parts2);
    const RfLaneLayout LL = rfLaneLayout(S.parts1, S.parts2, S.delay);
    Complex *work = reinterpret_cast<Complex *>(shBase + L.work);
    Complex *acc = reinterpret_cast<Complex *>(shBase + L.acc);
    const FirCtx full{shBase + L.plan, reinterpret_cast<const Complex *>(shBase + L.spec1), work, acc, S.parts1};
    const FirCtx low{shBase + L.plan, reinterpret_cast<const Complex *>(shBase + L.spec2), work, acc, S.parts2};
    for (uint32_t l = 0; l < r.laneCount; ++l) {
        uint8_t *lb = laneState(h, r, l);
        RfHead &st = *reinterpret_cast<RfHead *>(lb);
        float *in1 = reinterpret_cast<float *>(lb + LL.in1);
        float *out1 = in1 + kFft;
        float *in2 = reinterpret_cast<float *>(lb + LL.in2);
        float *out2 = in2 + kFft;
        float *ring = reinterpret_cast<float *>(lb + LL.ring);
        Complex *fdl1 = reinterpret_cast<Complex *>(lb + LL.fdl1);
        Complex *fdl2 = reinterpret_cast<Complex *>(lb + LL.fdl2);
        if (st.full.epoch != h->historyEpoch) {
            std::memset(&st, 0, sizeof st);
            st.full.epoch = st.low.epoch = h->historyEpoch;
            std::memset(in1, 0, sizeof(float) * (kFft + kPart));
            std::memset(in2, 0, sizeof(float) * (kFft + kPart));
            // The delay ring is not cleared here (it can be megabytes): slots read as zero until written (ringFill).
        }
        const RfCtx c{full, low, S.hodd, S.levels, in2, out2, fdl2, &st.low, st.lv};
        float *buf = lanes[laneOf(r, l)];
        for (uint32_t i = 0; i < frames; ++i) {
            const float x = buf[i];
            float yFull = firStep(full, st.full, in1, out1, fdl1, x);
            if (S.delay != 0) {
                float d = 0.0f;
                if (st.ringFill < S.delay) {
                    ++st.ringFill;
                } else {
                    d = ring[st.ringPos];
                }
                ring[st.ringPos] = yFull;
                yFull = d;
                st.ringPos = st.ringPos + 1 == S.delay ? 0 : st.ringPos + 1;
            }
            buf[i] = yFull + rfChain(c, 0, x);
        }
    }
}

void rfDesignHalfband(float *hodd) { halfbandOddTaps(hodd); }

}  // namespace

// ---- public entry points -----------------------------------------------------------

bool readDenoiser(SnapHeader *h, uint32_t stageId, n60_denoiser_readback *out) {
    const StageRec *r = nullptr;
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (stages(h)[i].id == stageId && stages(h)[i].kind == N60_STAGE_DENOISER) r = &stages(h)[i];
    }
    if (r == nullptr) return false;
    const DnShared &S = *dnView(sharedState(h, *r)).s;
    const uint32_t flags = S.flagBits.load(std::memory_order_relaxed);
    // Shed, the stage does not run: nothing is taken from what is heard, whatever its last frame did.
    const bool off = r->shedOff != 0 && shedOf(h, *r)->mirror.load(std::memory_order_relaxed) == N60_SHED_SHED;
    out->fftSize = S.n;
    out->hopSize = S.hop;
    out->latencyFrames = S.n;
    out->profileReady = flags & 1u;
    out->capturedProfile = (flags >> 1) & 1u;
    out->captureActive = (flags >> 2) & 1u;
    out->captureProgress = bitsToFloat(S.progressBits.load(std::memory_order_relaxed));
    out->estimatedNoiseDbfs = bitsToFloat(S.noiseBits.load(std::memory_order_relaxed));
    out->meanSuppressionDb = off ? 0.0f : bitsToFloat(S.meanBits.load(std::memory_order_relaxed));
    out->maxSuppressionDb = off ? 0.0f : bitsToFloat(S.maxBits.load(std::memory_order_relaxed));
    out->framesProcessed = S.framesRun.load(std::memory_order_relaxed);
    return true;
}

bool readDspDynamics(SnapHeader *h, const StageRec &r, uint32_t lane, n60_dynamics_readback *out) {
    if (r.kind != N60_STAGE_COMPRESSOR && r.kind != N60_STAGE_EXPANDER) return false;
    uint32_t k = 0;
    for (; k < r.laneCount; ++k) {
        if (laneOf(r, k) == lane) break;
    }
    if (k == r.laneCount) return false;
    uint8_t *st = laneState(h, r, k);
    std::atomic<uint32_t> *maxBits;
    std::atomic<uint32_t> *nowBits;
    if (r.kind == N60_STAGE_COMPRESSOR) {
        maxBits = &reinterpret_cast<CompLane *>(st)->grMaxBits;
        nowBits = &reinterpret_cast<CompLane *>(st)->grNowBits;
    } else {
        maxBits = &reinterpret_cast<ExpLane *>(st)->grMaxBits;
        nowBits = &reinterpret_cast<ExpLane *>(st)->grNowBits;
    }
    out->kind = r.kind;
    out->grMaxDb = bitsToFloat(maxBits->exchange(0, std::memory_order_relaxed));
    out->grNowDb = bitsToFloat(nowBits->load(std::memory_order_relaxed));
    out->boostNowDb = 0.0f;  // ABI v66 (E38 S32): the upward compressor's lift
    out->boostMaxDb = 0.0f;
    if (r.kind == N60_STAGE_COMPRESSOR) {
        CompLane *cl = reinterpret_cast<CompLane *>(st);
        out->boostMaxDb = bitsToFloat(cl->boostMaxBits.exchange(0, std::memory_order_relaxed));
        out->boostNowDb = bitsToFloat(cl->boostNowBits.load(std::memory_order_relaxed));
    }
    out->inTruePeak = 0.0f;
    out->outTruePeak = 0.0f;
    out->guardActive = 0;
    out->reserved = 0;
    out->effectiveReleaseMs = 0.0f;
    return true;
}

bool isDspKind(uint32_t kind) N60_RT_NONBLOCKING {
    return kind == N60_STAGE_COMPRESSOR || kind == N60_STAGE_EXPANDER || kind == N60_STAGE_DYN_EQ ||
           kind == N60_STAGE_DENOISER || kind == N60_STAGE_FIR || kind == N60_STAGE_ROOM_FIR_TWO_BAND;
}

n60_status validateDspStage(const n60_stage_desc &s, double rate, uint32_t outCh, uint32_t firScheme) {
    if (s.laneMask != 0) {
        if (s.laneA != 0 || s.laneB != 0) return N60_STATUS_BAD_ARGUMENT;
        if (outCh < 64 && (s.laneMask >> outCh) != 0) return N60_STATUS_BAD_ARGUMENT;
    } else {
        if (s.laneB != 0 || (s.laneA != N60_LANE_ALL && s.laneA >= outCh)) return N60_STATUS_BAD_ARGUMENT;
    }
    if (s.kind == N60_STAGE_FIR) {
        const uint32_t maxTaps = firScheme == N60_FIR_SCHEME_NONUNIFORM ? N60_FIR_MAX_TAPS_LONG : N60_FIR_MAX_TAPS;
        if (s.paramCount < 1 || s.paramCount > maxTaps || s.capacityFrames > N60_GRAPH_MAX_DELAY_FRAMES) {
            return N60_STATUS_BAD_ARGUMENT;
        }
        return N60_STATUS_OK;
    }
    if (s.kind == N60_STAGE_ROOM_FIR_TWO_BAND) {
        if (s.paramCount < 5 || s.capacityFrames > N60_GRAPH_MAX_DELAY_FRAMES) return N60_STATUS_BAD_ARGUMENT;
        const float d = s.params[0], n1 = s.params[1], n2 = s.params[2];
        const float maxTaps = static_cast<float>(N60_FIR_MAX_TAPS);
        if (!rfValidD(d) || n1 != std::floor(n1) || n2 != std::floor(n2) || n1 < 1.0f || n2 < 1.0f || n1 > maxTaps ||
            n2 > maxTaps) {
            return N60_STATUS_BAD_ARGUMENT;
        }
        const uint64_t base = static_cast<uint64_t>(static_cast<uint32_t>(n1)) + static_cast<uint32_t>(n2);
        if (static_cast<uint64_t>(s.paramCount) == 4ull + base) {
            const float e = s.params[3];
            if (e != std::floor(e) || e < 0.0f || e > static_cast<float>(N60_GRAPH_MAX_DELAY_FRAMES)) return N60_STATUS_BAD_ARGUMENT;
        } else if (static_cast<uint64_t>(s.paramCount) != 3ull + base) {
            return N60_STATUS_BAD_ARGUMENT;
        }
        return N60_STATUS_OK;
    }
    if (s.capacityFrames != 0) return N60_STATUS_BAD_ARGUMENT;
    uint32_t expected = 0;
    switch (s.kind) {
        case N60_STAGE_COMPRESSOR:
            if (s.paramCount != 10 && s.paramCount != 15 && s.paramCount != 16 && s.paramCount != 17 && s.paramCount != 20) return N60_STATUS_BAD_ARGUMENT;
            expected = s.paramCount;
            break;
        case N60_STAGE_EXPANDER:
            if (s.paramCount != 6 && s.paramCount != 13 && s.paramCount != 14 && s.paramCount != 15 && s.paramCount != 16) return N60_STATUS_BAD_ARGUMENT;
            expected = s.paramCount;
            break;
        case N60_STAGE_DENOISER: expected = 9; break;
        case N60_STAGE_DYN_EQ: {
            const uint32_t nb = bandCountOf(s.paramCount);
            if (nb < 1 || nb > N60_DYN_EQ_MAX_BANDS || s.paramCount != 1 + nb * N60_DYN_EQ_BAND_PARAMS) {
                return N60_STATUS_BAD_ARGUMENT;
            }
            expected = s.paramCount;
            break;
        }
        default: return N60_STATUS_BAD_ARGUMENT;
    }
    if (s.paramCount != expected) return N60_STATUS_BAD_ARGUMENT;
    for (uint32_t i = 0; i < s.paramCount; ++i) {
        if (!paramOk(s.kind, i, s.params[i], rate)) return N60_STATUS_BAD_ARGUMENT;
    }
    if (s.kind == N60_STAGE_DENOISER && s.params[5] > s.params[6]) return N60_STATUS_BAD_ARGUMENT;
    // ABI v45 (E33 S13): the excluded lane must be a lane of this linked group, and the group needs another lane to listen to.
    const uint32_t exSlot = s.kind == N60_STAGE_COMPRESSOR && s.paramCount >= 17 ? 16u : s.kind == N60_STAGE_EXPANDER && s.paramCount >= 16 ? 15u : 0u;
    if (exSlot != 0 && s.params[exSlot] != 0.0f) {
        const uint32_t ex = static_cast<uint32_t>(s.params[exSlot]) - 1;
        const bool linkedFlag = s.params[s.kind == N60_STAGE_COMPRESSOR ? 9 : 5] >= 0.5f;
        const bool inGroup = s.laneMask != 0 ? (ex < 64 && ((s.laneMask >> ex) & 1u) != 0 && std::popcount(s.laneMask) >= 2)
                                              : (s.laneA == N60_LANE_ALL && ex < outCh && outCh >= 2);
        if (!linkedFlag || !inGroup) return N60_STATUS_BAD_ARGUMENT;
    }
    if (s.kind == N60_STAGE_DYN_EQ) {
        for (uint32_t b = 0; b < bandCountOf(s.paramCount); ++b) {
            const float *prm = s.params + 1 + N60_DYN_EQ_BAND_PARAMS * b;
            if (prm[0] == 3.0f && prm[9] != 0.0f) return N60_STATUS_BAD_ARGUMENT;  // a notch only cuts
        }
    }
    return N60_STATUS_OK;
}

void dspSizes(const n60_stage_desc &s, uint32_t firScheme, size_t &perLane, size_t &shared) {
    perLane = shared = 0;
    switch (s.kind) {
        case N60_STAGE_COMPRESSOR:
            perLane = up(up(sizeof(CompLane)) + (s.paramCount >= 15 ? size_t(s.params[14]) * sizeof(float) * (s.paramCount >= 16 ? 2 : 1) : 0));
            shared = up(sizeof(CompShared));
            break;
        case N60_STAGE_EXPANDER:
            perLane = up(up(sizeof(ExpLane)) + (s.paramCount >= 14 ? size_t(s.params[13]) * sizeof(float) * 2 : 0));
            if (s.paramCount >= 13) shared = up(sizeof(ExpShared));
            break;
        case N60_STAGE_DYN_EQ: {
            const uint32_t nb = bandCountOf(s.paramCount);
            perLane = up(sizeof(DqLaneBand) * nb);
            shared = up(sizeof(DqShared) + sizeof(DqBand) * nb);
            break;
        }
        case N60_STAGE_DENOISER: {
            const uint32_t n = denoiseFft(s.params[1]);
            perLane = dnLaneBytes(n);
            shared = dnLayout(n).total;
            break;
        }
        case N60_STAGE_FIR: {
            if (firScheme == N60_FIR_SCHEME_NONUNIFORM) {
                perLane = conv::laneBytes(s.params, s.paramCount);
                shared = conv::sharedBytes(s.params, s.paramCount);
                break;
            }
            const uint32_t parts = firParts(s.paramCount);
            perLane = firLaneBytes(parts);
            shared = firLayout(parts).total;
            break;
        }
        case N60_STAGE_ROOM_FIR_TWO_BAND: {
            const uint32_t D = static_cast<uint32_t>(s.params[0]);
            const uint32_t p1 = firParts(static_cast<uint32_t>(s.params[1])), p2 = firParts(static_cast<uint32_t>(s.params[2]));
            perLane = rfLaneLayout(p1, p2, rfDelay(D) + rfExtraOf(s.params, s.paramCount)).total;
            shared = rfLayout(p1, p2).total;
            break;
        }
        default: break;
    }
}

void dspInit(SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    uint8_t *sh = sharedState(h, r);
    switch (r.kind) {
        case N60_STAGE_COMPRESSOR: {
            CompShared *cs = reinterpret_cast<CompShared *>(sh);
            cs->usedHz = -1.0f;
            if (r.paramCount >= 15) {
                cs->mixS = p[10] * 0.01f;
                cs->linkS = p[11] * 0.01f;
            }
            if (r.paramCount >= 16) {
                cs->listenSide = p[15] == 1.0f ? 1.0f : 0.0f;
                cs->listenDelta = p[15] == 2.0f ? 1.0f : 0.0f;
            }
            break;
        }
        case N60_STAGE_EXPANDER:
            if (r.paramCount >= 13) {
                ExpShared *es = reinterpret_cast<ExpShared *>(sh);
                es->usedHz = -1.0f;
                es->linkS = p[11] * 0.01f;
                es->listenSide = p[12] == 1.0f ? 1.0f : 0.0f;
                es->listenDelta = p[12] == 2.0f ? 1.0f : 0.0f;
            }
            break;
        case N60_STAGE_DYN_EQ: {
            DqShared *s = reinterpret_cast<DqShared *>(sh);
            s->bypassC = pole(h->sampleRate, 5.0f);
            for (uint32_t b = 0; b < bandCountOf(r.paramCount); ++b) dqBands(s)[b].usedShape = -1.0f;
            break;
        }
        case N60_STAGE_DENOISER: {
            DnShared *s = reinterpret_cast<DnShared *>(sh);
            const uint32_t n = denoiseFft(p[1]);
            s->quality = static_cast<uint32_t>(p[1]);
            s->n = n;
            s->bins = n / 2 + 1;
            s->hop = n / 2;
            s->adaptiveFresh = true;
            s->noiseBits.store(floatToBits(-120.0f), std::memory_order_relaxed);
            const DnLayout L = dnLayout(n);
            fft::planInit(sh + L.plan, n);
            float *window = reinterpret_cast<float *>(sh + L.window);
            double sum = 0.0;
            for (uint32_t i = 0; i < n; ++i) {
                const double hann = 0.5 - 0.5 * std::cos(2.0 * 3.14159265358979323846 * i / n);
                window[i] = static_cast<float>(std::sqrt(std::max(hann, 0.0)));
                sum += window[i];
            }
            s->windowSum = static_cast<float>(sum);
            break;
        }
        case N60_STAGE_FIR: {
            if (h->firScheme == N60_FIR_SCHEME_NONUNIFORM) {
                conv::init(sh, p, r.paramCount);
                conv::Shared *cs = reinterpret_cast<conv::Shared *>(sh);
                const uint64_t hash = firTapHash(p, r.paramCount);
                cs->hashLo = static_cast<uint32_t>(hash);
                cs->hashHi = static_cast<uint32_t>(hash >> 32);
                break;
            }
            FirShared *s = reinterpret_cast<FirShared *>(sh);
            s->parts = firParts(r.paramCount);
            s->taps = r.paramCount;
            const uint64_t hash = firTapHash(p, r.paramCount);
            s->hashLo = static_cast<uint32_t>(hash);
            s->hashHi = static_cast<uint32_t>(hash >> 32);
            const FirLayout L = firLayout(s->parts);
            fft::planInit(sh + L.plan, kFft);
            Complex *H = reinterpret_cast<Complex *>(sh + L.spectra);
            Complex *work = reinterpret_cast<Complex *>(sh + L.work);
            for (uint32_t q = 0; q < s->parts; ++q) {
                for (uint32_t k = 0; k < kFft; ++k) {
                    const size_t t = size_t(q) * kPart + k;
                    work[k] = {k < kPart && t < r.paramCount ? p[t] : 0.0f, 0.0f};
                }
                fft::forward(sh + L.plan, work);
                std::memcpy(H + size_t(q) * kFirBins, work, sizeof(Complex) * kFirBins);
            }
            std::memset(work, 0, sizeof(Complex) * kFft);
            break;
        }
        case N60_STAGE_ROOM_FIR_TWO_BAND: {
            RfShared *s = reinterpret_cast<RfShared *>(sh);
            s->D = static_cast<uint32_t>(p[0]);
            s->levels = rfLevels(s->D);
            s->taps1 = static_cast<uint32_t>(p[1]);
            s->taps2 = static_cast<uint32_t>(p[2]);
            s->parts1 = firParts(s->taps1);
            s->parts2 = firParts(s->taps2);
            s->extra = rfExtraOf(p, r.paramCount);
            s->delay = rfDelay(s->D) + s->extra;
            s->lowLatency = rfLowLatency(s->D);
            const uint64_t hash = firTapHash(p, r.paramCount);
            s->hashLo = static_cast<uint32_t>(hash);
            s->hashHi = static_cast<uint32_t>(hash >> 32);
            rfDesignHalfband(s->hodd);
            const RfLayout L = rfLayout(s->parts1, s->parts2);
            fft::planInit(sh + L.plan, kFft);
            Complex *work = reinterpret_cast<Complex *>(sh + L.work);
            const uint32_t hdr = rfHasExtra(p, r.paramCount) ? 4u : 3u;
            const float *taps[2] = {p + hdr, p + hdr + s->taps1};
            const uint32_t counts[2] = {s->taps1, s->taps2};
            Complex *spectra[2] = {reinterpret_cast<Complex *>(sh + L.spec1), reinterpret_cast<Complex *>(sh + L.spec2)};
            const uint32_t parts[2] = {s->parts1, s->parts2};
            for (int b = 0; b < 2; ++b) {
                for (uint32_t q = 0; q < parts[b]; ++q) {
                    for (uint32_t k = 0; k < kFft; ++k) {
                        const size_t t = size_t(q) * kPart + k;
                        work[k] = {k < kPart && t < counts[b] ? taps[b][t] : 0.0f, 0.0f};
                    }
                    fft::forward(sh + L.plan, work);
                    std::memcpy(spectra[b] + size_t(q) * kFirBins, work, sizeof(Complex) * kFirBins);
                }
            }
            std::memset(work, 0, sizeof(Complex) * kFft);
            break;
        }
        default: break;
    }
}

bool dspFirParallel(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    return r.kind == N60_STAGE_FIR && h->firScheme == N60_FIR_SCHEME_NONUNIFORM;
}

bool dspFirLaneReady(SnapHeader *h, const StageRec &r, uint32_t laneIndex) N60_RT_NONBLOCKING {
    uint8_t *lb = laneState(h, r, laneIndex);
    return conv::laneEpoch(lb) == h->historyEpoch || conv::resetStep(sharedState(h, r), lb, h->historyEpoch, h->rtBudget);
}

void dspFirLaneRun(SnapHeader *h, const StageRec &r, uint32_t laneIndex, float *buf, uint32_t frames, void *scratch,
                   const conv::TailHost *tail) N60_RT_NONBLOCKING {
    conv::process(sharedState(h, r), laneState(h, r, laneIndex), buf, frames, nullptr, scratch, tail);
}

size_t dspFirScratchBytes() { return conv::scratchBytes(); }

void runDsp(SnapHeader *h, StageRec &r, float *const *lanes, uint32_t frames) N60_RT_NONBLOCKING {
    switch (r.kind) {
        case N60_STAGE_COMPRESSOR: runCompressor(h, r, lanes, frames); break;
        case N60_STAGE_EXPANDER: runExpander(h, r, lanes, frames); break;
        case N60_STAGE_DYN_EQ: runDynEq(h, r, lanes, frames); break;
        case N60_STAGE_DENOISER: runDenoiser(h, r, lanes, frames); break;
        case N60_STAGE_FIR: runFir(h, r, lanes, frames); break;
        case N60_STAGE_ROOM_FIR_TWO_BAND: runRoomFirTwoBand(h, r, lanes, frames); break;
        default: break;
    }
}

n60_status validateDspParam(const SnapHeader *h, const StageRec &r, uint32_t idx, float value) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_FIR || r.kind == N60_STAGE_ROOM_FIR_TWO_BAND) {
        return idx < r.paramCount ? N60_STATUS_UNSUPPORTED : N60_STATUS_BAD_ARGUMENT;
    }
    if (idx >= r.paramCount) return N60_STATUS_BAD_ARGUMENT;
    if (!paramOk(r.kind, idx, value, h->sampleRate)) return N60_STATUS_BAD_ARGUMENT;
    return paramLive(r.kind, idx) ? N60_STATUS_OK : N60_STATUS_UNSUPPORTED;
}

// E33 S5a (ABI v41): at adopt, an EXPANDER stage with a lookahead (14 values) starts from the running state of the stage with
// the same id and lane count in `from`: gain, detector and filter state, hold counter, the listen and link smoothers, and
// both lookahead rings. The lookahead is fixed at build, so an edit rebuilds; the most recent min(old, new) frames of each ring
// are carried aligned by age (oldest first, read position 0), and a longer new ring starts with silence for the extra delay.
// Bounded copy, no allocation; returns the bytes copied.
uint64_t expanderCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING {
    uint64_t bytes = 0;
    if (from == nullptr || to == nullptr || from->sampleRate != to->sampleRate) return bytes;
    const StageRec *src = stages(from);
    StageRec *dst = stages(to);
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        if (dst[i].kind != N60_STAGE_EXPANDER || dst[i].paramCount < 14) continue;
        for (uint32_t j = 0; j < from->stageCount; ++j) {
            if (src[j].kind != N60_STAGE_EXPANDER || src[j].id != dst[i].id || src[j].paramCount < 14 ||
                src[j].laneCount != dst[i].laneCount) {
                continue;
            }
            const uint32_t la = static_cast<uint32_t>(paramsOf(from, src[j])[13]), lb = static_cast<uint32_t>(paramsOf(to, dst[i])[13]);
            const ExpShared &sa = *reinterpret_cast<const ExpShared *>(sharedState(from, src[j]));
            ExpShared &sb = *reinterpret_cast<ExpShared *>(sharedState(to, dst[i]));
            sb.linkS = sa.linkS;
            sb.listenSide = sa.listenSide;
            sb.listenDelta = sa.listenDelta;
            bytes += 3 * sizeof(float);
            for (uint32_t l = 0; l < dst[i].laneCount; ++l) {
                const ExpLane &a = *reinterpret_cast<const ExpLane *>(laneState(from, src[j], l));
                ExpLane &b = *reinterpret_cast<ExpLane *>(laneState(to, dst[i], l));
                b.gainDB = a.gainDB;
                b.meanSq = a.meanSq;
                b.z[0] = a.z[0];
                b.z[1] = a.z[1];
                b.holdCnt = a.holdCnt;
                bytes += 5 * sizeof(double);
                if (la == 0 || lb == 0) continue;
                const float *ra = reinterpret_cast<const float *>(reinterpret_cast<const uint8_t *>(&a) + up(sizeof(ExpLane)));
                float *rb = reinterpret_cast<float *>(reinterpret_cast<uint8_t *>(&b) + up(sizeof(ExpLane)));
                const uint32_t pa = a.ringPos >= la ? 0 : a.ringPos;
                for (uint32_t ring = 0; ring < 2; ++ring) {  // audio, then sidechain
                    const float *x = ra + size_t(ring) * la;
                    float *y = rb + size_t(ring) * lb;
                    for (uint32_t k = 0; k < lb; ++k) {
                        const uint32_t age = lb - k;  // 1 is the newest sample
                        y[k] = age <= la ? x[(pa + la - age) % la] : 0.0f;
                    }
                }
                b.ringPos = 0;
                bytes += size_t(2) * lb * sizeof(float);
            }
            break;
        }
    }
    return bytes;
}

uint32_t dspLatency(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    if (r.kind == N60_STAGE_FIR) return kPart + r.capacity;
    if (r.kind == N60_STAGE_ROOM_FIR_TWO_BAND) {
        return reinterpret_cast<const RfShared *>(bytes(h) + r.sharedOff)->lowLatency + r.capacity;
    }
    if (r.kind == N60_STAGE_DENOISER) return denoiseFft(paramsOf(h, r)[1]);
    if (r.kind == N60_STAGE_COMPRESSOR && r.paramCount >= 15) return static_cast<uint32_t>(paramsOf(h, r)[14]);
    if (r.kind == N60_STAGE_EXPANDER && r.paramCount >= 14) return static_cast<uint32_t>(paramsOf(h, r)[13]);
    return 0;
}

// ---- ABI v10 FIR state carry ---------------------------------------------------------

// Same stage (id, kind, lanes, scheme) in both snapshots. The tap content may differ for scheme 1: *seed* is set
// then (the schedule and so the state layout still match).
bool dspFirSameFilter(const SnapHeader *a, const StageRec &ra, const SnapHeader *b, const StageRec &rb, bool *seed) {
    if (seed != nullptr) *seed = false;
    if (ra.kind != N60_STAGE_FIR || rb.kind != N60_STAGE_FIR || ra.id != rb.id) return false;
    if (ra.laneCount != rb.laneCount) return false;
    if (a->firScheme != b->firScheme) return false;
    if (a->firScheme == N60_FIR_SCHEME_NONUNIFORM) {
        const conv::Shared &cx = *reinterpret_cast<const conv::Shared *>(bytes(a) + ra.sharedOff);
        const conv::Shared &cy = *reinterpret_cast<const conv::Shared *>(bytes(b) + rb.sharedOff);
        // The same layout: the state of one is the state of the other.
        if (cx.mode != cy.mode || cx.delay != cy.delay || ra.stateStride != rb.stateStride) return false;
        if (cx.mode == 0 && (cx.parts[0] != cy.parts[0] || cx.parts[1] != cy.parts[1] || cx.parts[2] != cy.parts[2])) return false;
        const bool same = cx.taps == cy.taps && cx.hashLo == cy.hashLo && cx.hashHi == cy.hashHi;
        if (!same && seed == nullptr) return false;
        if (seed != nullptr) *seed = !same;
    } else {
        if (ra.paramCount != rb.paramCount) return false;
        const FirShared &x = *reinterpret_cast<const FirShared *>(bytes(a) + ra.sharedOff);
        const FirShared &y = *reinterpret_cast<const FirShared *>(bytes(b) + rb.sharedOff);
        if (x.parts != y.parts || x.taps != y.taps || x.hashLo != y.hashLo || x.hashHi != y.hashHi) return false;
    }
    for (uint32_t k = 0; k < ra.laneCount; ++k) {
        if (laneOf(ra, k) != laneOf(rb, k)) return false;
    }
    return true;
}

// Every stage before index `i` of `to` is the stage at the same index of `from` with the same parameters, so a
// FIR at `i` sees the same input in both. Conservative: a long parameter array or a stage that is not plainly
// comparable counts as changed.
bool dspUpstreamSame(const SnapHeader *from, const SnapHeader *to, uint32_t i) {
    if (from->stageCount < i || from->inputChannels != to->inputChannels) return false;
    const StageRec *a = stages(from), *b = stages(to);
    for (uint32_t j = 0; j < i; ++j) {
        const StageRec &x = a[j], &y = b[j];
        if (x.kind != y.kind || x.id != y.id || x.laneMask != y.laneMask || x.laneA != y.laneA || x.laneB != y.laneB ||
            x.laneFirst != y.laneFirst || x.laneCount != y.laneCount || x.paramCount != y.paramCount) {
            return false;
        }
        if (x.kind == N60_STAGE_ROOM_FIR_TWO_BAND) return false;
        if (x.kind == N60_STAGE_FIR) {
            if (from->firScheme != to->firScheme) return false;
            if (from->firScheme == N60_FIR_SCHEME_NONUNIFORM) {
                const conv::Shared &cx = *reinterpret_cast<const conv::Shared *>(bytes(from) + x.sharedOff);
                const conv::Shared &cy = *reinterpret_cast<const conv::Shared *>(bytes(to) + y.sharedOff);
                if (cx.taps != cy.taps || cx.hashLo != cy.hashLo || cx.hashHi != cy.hashHi) return false;
            } else {
                const FirShared &fx = *reinterpret_cast<const FirShared *>(bytes(from) + x.sharedOff);
                const FirShared &fy = *reinterpret_cast<const FirShared *>(bytes(to) + y.sharedOff);
                if (fx.taps != fy.taps || fx.hashLo != fy.hashLo || fx.hashHi != fy.hashHi) return false;
            }
            continue;
        }
        if (x.paramCount > 4096) return false;
        if (x.paramCount != 0 &&
            std::memcmp(paramsOf(from, x), paramsOf(to, y), sizeof(float) * x.paramCount) != 0) {
            return false;
        }
    }
    return true;
}

// Warm-up frames the two-band stage needs from silence: its longest path, in full-rate frames.
static uint32_t rfWarmFrames(const RfShared &s) { return std::max(s.taps1 + kPart + s.extra, s.lowLatency + s.taps2 * s.D); }

static void rfCopyFdl(Complex *dst, const Complex *src, const FirLane &st, uint32_t P) {
    uint32_t slot = st.head;
    for (uint32_t q = 0; q < st.valid && q < P; ++q) {
        std::memcpy(dst + size_t(slot) * kFirBins, src + size_t(slot) * kFirBins, sizeof(Complex) * kFirBins);
        slot = slot == 0 ? P - 1 : slot - 1;
    }
}

// Carries the running state of the same two-band filter from `from` into `to`; returns the warm-up still needed.
static uint32_t rfCarry(SnapHeader *from, SnapHeader *to, StageRec &b) {
    const RfShared &y = *reinterpret_cast<const RfShared *>(sharedState(to, b));
    StageRec *src = stages(from);
    for (uint32_t j = 0; j < from->stageCount; ++j) {
        StageRec &a = src[j];
        if (a.kind != b.kind || a.id != b.id || a.paramCount != b.paramCount || a.laneCount != b.laneCount) continue;
        const RfShared &x = *reinterpret_cast<const RfShared *>(sharedState(from, a));
        if (x.D != y.D || x.taps1 != y.taps1 || x.taps2 != y.taps2 || x.hashLo != y.hashLo || x.hashHi != y.hashHi) continue;
        bool sameLanes = true;
        for (uint32_t k = 0; k < a.laneCount; ++k) sameLanes = sameLanes && laneOf(a, k) == laneOf(b, k);
        if (!sameLanes) continue;
        const RfLaneLayout LL = rfLaneLayout(y.parts1, y.parts2, y.delay);
        bool stale = false;
        for (uint32_t k = 0; k < b.laneCount; ++k) {
            uint8_t *sl = laneState(from, a, k);
            uint8_t *dl = laneState(to, b, k);
            const RfHead &sh = *reinterpret_cast<RfHead *>(sl);
            if (sh.full.epoch != from->historyEpoch) {
                stale = true;
                continue;
            }
            // Bounded copy (once per rebuild, never per block): the head, rings and sample buffers, then only the
            // spectra written so far.
            // Layout order: in1, in2, delay ring and half-band rings all precede fdl1 (see rfLaneLayout).
            std::memcpy(dl, sl, LL.fdl1);
            rfCopyFdl(reinterpret_cast<Complex *>(dl + LL.fdl1), reinterpret_cast<const Complex *>(sl + LL.fdl1), sh.full,
                      y.parts1);
            rfCopyFdl(reinterpret_cast<Complex *>(dl + LL.fdl2), reinterpret_cast<const Complex *>(sl + LL.fdl2), sh.low,
                      y.parts2);
            RfHead &dh = *reinterpret_cast<RfHead *>(dl);
            dh.full.epoch = dh.low.epoch = to->historyEpoch;
        }
        return stale ? rfWarmFrames(y) : 0;
    }
    return rfWarmFrames(y);
}

uint32_t dspFirCarry(SnapHeader *from, SnapHeader *to, bool lazy, bool *pending, uint64_t *syncBudget) N60_RT_NONBLOCKING {
    uint32_t warm = 0, upCopied = 0;
    // Stages of `to` that are FIR lanes copied whole in this call: the only upstream FIRs a later lockstep stage may
    // sit behind (a lazily carried or warming one is not yet exact), E9 S2d.
    uint8_t firExact[N60_GRAPH_MAX_STAGES] = {};
    bool upstreamFailed = false;  // a stateful stage ahead of an earlier FIR could not be carried: later ones cannot either
    if (pending != nullptr) *pending = false;
    StageRec *dst = stages(to);
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        StageRec &b = dst[i];
        b.carrySrc = 0;
        if (b.kind == N60_STAGE_ROOM_FIR_TWO_BAND) {
            warm = std::max(warm, rfCarry(from, to, b));
            continue;
        }
        if (b.kind == N60_STAGE_CROSSTALK) {  // E35 S2: never carried; warms for its whole filter length
            warm = std::max(warm, xtc::historyFrames(paramsOf(to, b)));
            continue;
        }
        if (b.kind == N60_STAGE_BASS_MGMT) {  // E38 S8: phase-mode FIRs and delays are never carried; they warm
            warm = std::max(warm, systemHistoryFrames(to, b));
            continue;
        }
        if (b.kind == N60_STAGE_UPMIX) {  // E14 S2: never carried; warms for a frame and the strength warm-up
            warm = std::max(warm, upmixstage::historyFrames(to->sampleRate));
            continue;
        }
        if (b.kind != N60_STAGE_FIR) continue;
        bool carried = false, staleSource = false;
        StageRec *src = stages(from);
        for (uint32_t j = 0; j < from->stageCount && !carried; ++j) {
            StageRec &a = src[j];
            bool seed = false;
            if (!dspFirSameFilter(from, a, to, b, &seed)) continue;
            // New taps on the same schedule: the input history is the same, so it is copied, but only while the
            // stage sees the same input as before (same position, every stage upstream unchanged).
            if (seed && !(j == i && dspUpstreamSame(from, to, i))) continue;
            // A lazy carry runs both instances in lockstep, which needs the same input in both: same position and
            // unchanged upstream. Otherwise the stage warms in full (a whole-lane copy without a fade is the one
            // exception, below). A seed with no fade would be audible at once with the old taps' partial sums, so it
            // warms too.
            bool lockstep = j == i && dspUpstreamSame(from, to, i);
            bool upstreamRefused = false;
            // E9 S2c (G7), S2d (G9): the incoming upstream stages start with the outgoing ones' running state, so both
            // instances see the same input from this tick and the carried history is exact (no cold-start
            // transient). Where a stateful stage ahead cannot be carried (not a known plain-data kind, over this
            // callback's budget, or an upstream FIR that is not exact) the stage is not run in lockstep: it warms in
            // full instead, never a history with a transient in it.
            if (lockstep && to->firScheme == N60_FIR_SCHEME_NONUNIFORM) {
                if (upstreamFailed ||
                    !upstreamStateCarriable(from, to, i, syncBudget != nullptr ? *syncBudget : 0, syncBudget == nullptr,
                                            upCopied, firExact)) {
                    upstreamFailed = upstreamRefused = true;
                    lockstep = false;
                }
            }
            if (to->firScheme == N60_FIR_SCHEME_NONUNIFORM && (lazy ? !lockstep : seed)) continue;
            if (lockstep && to->firScheme == N60_FIR_SCHEME_NONUNIFORM) {
                carryUpstreamState(from, to, i, syncBudget, upCopied);
                upCopied = std::max(upCopied, i);
            }
            if (to->firScheme == N60_FIR_SCHEME_NONUNIFORM) {
                const conv::Shared &cs = *reinterpret_cast<const conv::Shared *>(bytes(to) + b.sharedOff);
                // No fade: the outgoing instance is gone at once, so a copy that fits this callback's budget is
                // made whole now (the lane is identical at once); a larger one goes the lazy way.
                bool useLazy = lazy;
                if (!lazy && upstreamRefused) {
                    // An upstream stage cannot be carried (S2d): a whole copy would sit behind a cold stage. Warm in
                    // full next to the live instance; the fade-less swap waits for it.
                    if (pending != nullptr) *pending = true;
                    continue;
                }
                if (!lazy) {
                    const uint64_t need = static_cast<uint64_t>(b.stateStride) * b.laneCount;
                    if (syncBudget == nullptr || need <= *syncBudget) {
                        if (syncBudget != nullptr) *syncBudget -= need;
                    } else if (lockstep) {
                        useLazy = true;
                    } else {
                        // Too large to copy now and not in lockstep (E9 S2c, G8): the history of a different upstream
                        // is not worth a non-lockstep copy, so the stage warms in full next to the live one and the
                        // swap, still without a fade, waits for it (never refused for CPU) instead of starting empty.
                        if (pending != nullptr) *pending = true;
                        continue;
                    }
                }
                if (useLazy) {
                    uint32_t settle = 0;
                    for (uint32_t k = 0; k < b.laneCount; ++k) {
                        uint8_t *sl = laneState(from, a, k);
                        uint8_t *dl = laneState(to, b, k);
                        if (conv::laneEpoch(sl) != from->historyEpoch) {
                            staleSource = true;
                            continue;
                        }
                        conv::carryHeader(&cs, sl, dl, to->historyEpoch);
                        settle = conv::carrySettleFrames(&cs);
                        if (pending != nullptr) *pending = true;
                    }
                    b.carrySrc = j + 1;
                    warm = std::max(warm, settle);
                    carried = true;
                    continue;
                }
                for (uint32_t k = 0; k < b.laneCount; ++k) {
                    uint8_t *sl = laneState(from, a, k);
                    uint8_t *dl = laneState(to, b, k);
                    if (conv::laneEpoch(sl) != from->historyEpoch) {
                        staleSource = true;
                        continue;
                    }
                    // Whole lane (rings, spectra, accumulators, output blocks): the incoming lane is identical at once.
                    std::memcpy(dl, sl, b.stateStride);
                    conv::carryHeader(&cs, sl, dl, to->historyEpoch);
                }
                firExact[i] = (staleSource || !lockstep) ? 0 : 1;
                carried = true;
                continue;
            }
            const uint32_t P = reinterpret_cast<FirShared *>(sharedState(to, b))->parts;
            const size_t headBytes = sizeof(FirLane) + sizeof(float) * (kFft + kPart);
            for (uint32_t k = 0; k < b.laneCount; ++k) {
                uint8_t *sl = laneState(from, a, k);
                uint8_t *dl = laneState(to, b, k);
                const FirLane &s = *reinterpret_cast<FirLane *>(sl);
                // A source lane whose history was invalidated and has not run since is empty: ours stays
                // empty and needs the full silent warm.
                if (s.epoch != from->historyEpoch) {
                    staleSource = true;
                    continue;
                }
                // Bounded copy: the lane header and sample rings, then only the spectra written so far
                // (at most the whole delay line, 1 KiB per 256 taps; it runs once per rebuild, never per block).
                std::memcpy(dl, sl, headBytes);
                const Complex *sf = reinterpret_cast<const Complex *>(sl + headBytes);
                Complex *df = reinterpret_cast<Complex *>(dl + headBytes);
                uint32_t slot = s.head;
                for (uint32_t q = 0; q < s.valid && q < P; ++q) {
                    std::memcpy(df + size_t(slot) * kFirBins, sf + size_t(slot) * kFirBins, sizeof(Complex) * kFirBins);
                    slot = slot == 0 ? P - 1 : slot - 1;
                }
                reinterpret_cast<FirLane *>(dl)->epoch = to->historyEpoch;
            }
            carried = true;
        }
        if (!carried || staleSource) warm = std::max(warm, b.paramCount + kPart);
    }
    return warm;
}

uint64_t dspFirCarryStep(SnapHeader *from, SnapHeader *to, FirCarryCursor &c, uint64_t maxBytes, bool *done) N60_RT_NONBLOCKING {
    uint64_t spent = 0;
    StageRec *dst = stages(to);
    StageRec *src = stages(from);
    // A history invalidation mid-carry ends it: the lanes reset themselves and the copy must not resume later.
    if (from->historyEpoch != c.fromEpoch || to->historyEpoch != c.toEpoch) c.stage = to->stageCount;
    while (c.stage < to->stageCount) {
        StageRec &b = dst[c.stage];
        if (b.carrySrc == 0 || b.carrySrc > from->stageCount || c.lane >= b.laneCount) {
            ++c.stage;
            c.lane = 0;
            c.offset = 0;
            continue;
        }
        StageRec &a = src[b.carrySrc - 1];
        const void *cs = bytes(to) + b.sharedOff;
        uint8_t *sl = laneState(from, a, c.lane);
        uint8_t *dl = laneState(to, b, c.lane);
        // A lane whose history was invalidated meanwhile resets itself; leave it.
        const bool live = conv::laneEpoch(sl) == from->historyEpoch && conv::laneEpoch(dl) == to->historyEpoch;
        const uint64_t total = conv::carryBytes(cs);
        if (live && c.offset < total && spent < maxBytes) {
            const size_t n = conv::carryCopy(cs, sl, dl, static_cast<size_t>(c.offset), static_cast<size_t>(maxBytes - spent));
            c.offset += n;
            spent += n;
        }
        if (!live || c.offset >= total) {
            ++c.lane;
            c.offset = 0;
            continue;
        }
        break;  // budget used up inside this lane
    }
    if (done != nullptr) *done = c.stage >= to->stageCount;
    return spent;
}

uint32_t dspFirHistoryFrames(const SnapHeader *h) N60_RT_NONBLOCKING {
    if (h == nullptr) return 0;
    uint32_t frames = 0;
    const StageRec *s = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (s[i].kind == N60_STAGE_FIR) frames = std::max(frames, s[i].paramCount + kPart);
        if (s[i].kind == N60_STAGE_CROSSTALK) frames = std::max(frames, xtc::historyFrames(paramsOf(h, s[i])));
        if (s[i].kind == N60_STAGE_BASS_MGMT) frames = std::max(frames, systemHistoryFrames(h, s[i]));
        if (s[i].kind == N60_STAGE_UPMIX) frames = std::max(frames, upmixstage::historyFrames(h->sampleRate));
        if (s[i].kind == N60_STAGE_ROOM_FIR_TWO_BAND) {
            frames = std::max(frames, rfWarmFrames(*reinterpret_cast<const RfShared *>(bytes(h) + s[i].sharedOff)));
        }
    }
    return frames;
}

// ---- ABI v9 denoiser profile hand-off ----------------------------------------------

namespace {

constexpr uint32_t kDnReady = 1, kDnCaptured = 2, kDnCapturing = 4, kDnFresh = 8;

StageRec *firstDenoiser(SnapHeader *h) {
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        if (stages(h)[i].kind == N60_STAGE_DENOISER) return &stages(h)[i];
    }
    return nullptr;
}

// Back to a fresh profile; the stream state (and the arrays, which are only read once flagged) is untouched.
void dnClearProfile(DnShared &S, uint32_t lastRevision) {
    S.profileReady = S.captured = S.captureActive = false;
    S.history = false;
    S.adaptiveFresh = true;
    S.adaptiveFrames = S.adaptiveTarget = S.adaptiveBlocks = 0;
    S.captureCollected = S.captureTarget = 0;
    S.lastRevision = lastRevision;
}

}  // namespace

void denoiserStateFresh(n60_denoiser_state *st, uint32_t fftSize, uint32_t lastRevision) {
    st->fftSize = fftSize;
    st->flags = kDnFresh;
    st->adaptiveFrames = st->adaptiveTarget = st->adaptiveBlocks = 0;
    st->captureCollected = st->captureTarget = 0;
    st->lastRevision = lastRevision;
}

void denoiserParkedApplyView(n60_denoiser_state *st, uint32_t fftSize, uint32_t revision, uint32_t command) N60_RT_NONBLOCKING {
    if (fftSize == 0) return;
    if (st->fftSize != fftSize) {  // the kernel resets on a quality change, then reads the command
        denoiserStateFresh(st, fftSize, revision);
        return;
    }
    if (revision == st->lastRevision) return;
    st->lastRevision = revision;
    if (command == 2) {
        const uint32_t rev = st->lastRevision;
        denoiserStateFresh(st, fftSize, rev);
    }
}

bool dspDenoiserCarry(SnapHeader *from, SnapHeader *to) N60_RT_NONBLOCKING {
    StageRec *a = firstDenoiser(from);
    StageRec *b = firstDenoiser(to);
    if (a == nullptr || b == nullptr) return false;
    DnView src = dnView(sharedState(from, *a));
    DnView dst = dnView(sharedState(to, *b));
    if (src.s->n != dst.s->n) return false;
    DnShared &S = *src.s, &D = *dst.s;
    D.adaptiveFrames = S.adaptiveFrames;
    D.adaptiveTarget = S.adaptiveTarget;
    D.adaptiveBlocks = S.adaptiveBlocks;
    D.lastRevision = S.lastRevision;
    D.captureCollected = S.captureCollected;
    D.captureTarget = S.captureTarget;
    D.adaptiveFresh = S.adaptiveFresh;
    D.profileReady = S.profileReady;
    D.captured = S.captured;
    D.captureActive = S.captureActive;
    D.history = false;  // the new stage's stream is fresh
    // The readings go on from the old stage until this one has run its first frame (ABI v70).
    D.flagBits.store(S.flagBits.load(std::memory_order_relaxed), std::memory_order_relaxed);
    D.progressBits.store(S.progressBits.load(std::memory_order_relaxed), std::memory_order_relaxed);
    D.noiseBits.store(S.noiseBits.load(std::memory_order_relaxed), std::memory_order_relaxed);
    D.meanBits.store(S.meanBits.load(std::memory_order_relaxed), std::memory_order_relaxed);
    D.maxBits.store(S.maxBits.load(std::memory_order_relaxed), std::memory_order_relaxed);
    D.framesRun.store(S.framesRun.load(std::memory_order_relaxed), std::memory_order_relaxed);
    const size_t bytes = sizeof(float) * S.bins;
    std::memcpy(dst.noise, src.noise, bytes);
    std::memcpy(dst.aMin, src.aMin, bytes);
    std::memcpy(dst.capSum, src.capSum, bytes);
    return true;
}

bool dspDenoiserExport(SnapHeader *h, n60_denoiser_state *out) N60_RT_NONBLOCKING {
    StageRec *r = firstDenoiser(h);
    return r != nullptr && dspDenoiserExportStage(h, *r, out);
}

bool dspDenoiserExportStage(SnapHeader *h, const StageRec &r, n60_denoiser_state *out) N60_RT_NONBLOCKING {
    if (r.kind != N60_STAGE_DENOISER) return false;
    DnView V = dnView(sharedState(h, r));
    const DnShared &S = *V.s;
    out->fftSize = S.n;
    out->flags = (S.profileReady ? kDnReady : 0u) | (S.captured ? kDnCaptured : 0u) |
                 (S.captureActive ? kDnCapturing : 0u) | (S.adaptiveFresh ? kDnFresh : 0u);
    out->adaptiveFrames = S.adaptiveFrames;
    out->adaptiveTarget = S.adaptiveTarget;
    out->adaptiveBlocks = S.adaptiveBlocks;
    out->lastRevision = S.lastRevision;
    out->captureCollected = S.captureCollected;
    out->captureTarget = S.captureTarget;
    const size_t bytes = sizeof(float) * S.bins;
    std::memcpy(out->noise, V.noise, bytes);
    std::memcpy(out->adaptiveMin, V.aMin, bytes);
    std::memcpy(out->captureSum, V.capSum, bytes);
    return true;
}

bool dspDenoiserImport(SnapHeader *h, const n60_denoiser_state *in) N60_RT_NONBLOCKING {
    StageRec *r = firstDenoiser(h);
    return r != nullptr && dspDenoiserImportStage(h, *r, in);
}

bool dspDenoiserImportStage(SnapHeader *h, const StageRec &r, const n60_denoiser_state *in) N60_RT_NONBLOCKING {
    if (r.kind != N60_STAGE_DENOISER) return false;
    DnView V = dnView(sharedState(h, r));
    DnShared &S = *V.s;
    if (in->fftSize != S.n) {  // nothing usable for this stage: a fresh profile, as the kernel has after a reset
        dnClearProfile(S, 0);
        return true;
    }
    S.adaptiveFrames = in->adaptiveFrames;
    S.adaptiveTarget = in->adaptiveTarget;
    S.adaptiveBlocks = in->adaptiveBlocks;
    S.lastRevision = in->lastRevision;
    S.captureCollected = in->captureCollected;
    S.captureTarget = in->captureTarget;
    S.adaptiveFresh = (in->flags & kDnFresh) != 0;
    S.profileReady = (in->flags & kDnReady) != 0;
    S.captured = (in->flags & kDnCaptured) != 0;
    S.captureActive = (in->flags & kDnCapturing) != 0;
    S.history = false;
    const size_t bytes = sizeof(float) * S.bins;
    std::memcpy(V.noise, in->noise, bytes);
    std::memcpy(V.aMin, in->adaptiveMin, bytes);
    std::memcpy(V.capSum, in->captureSum, bytes);
    return true;
}

bool dspFirCarryUpstream(const SnapHeader *to, uint32_t stageId) N60_RT_NONBLOCKING {
    const StageRec *st = stages(to);
    int64_t at = -1, last = -1;
    for (uint32_t i = 0; i < to->stageCount; ++i) {
        if (st[i].id == stageId) at = i;
        if (st[i].carrySrc != 0) last = i;
    }
    return at >= 0 && at <= last;
}

}  // namespace n60
