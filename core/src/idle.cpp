// E23 S5a, S5c: idle render path tables (see idle.hpp).
#include "idle.hpp"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstring>

#include "stages_dsp.hpp"
#include "stages_generator.hpp"
#include "stages_matrix.hpp"
#include "stages_mimo.hpp"
#include "stages_multiband.hpp"
#include "stages_restore.hpp"
#include "stages_system.hpp"
#include "shed.hpp"
#include "upmix/stage.hpp"
#include "xtc/stage.hpp"

namespace n60 {
namespace {

constexpr double kLn2To24 = 16.635532333438686;  // ln(2^24): decay to 2^-24 of full scale
constexpr double kFullReduction = 27.6;           // time constants for 96 dB of gain (dB domain) to fall to within 2^-24 of rest
constexpr double kMaxSeconds = 600.0;
constexpr double kTwoPi = 6.283185307179586;
constexpr double kDetectorTau = 30.0;             // time constants for a squared (RMS or power) detector to settle to rest
constexpr double kButterworthMinRe = 0.195;       // sin(pi / 16): real part of the slowest pole of any Butterworth of order <= 8, per unit corner
constexpr double kProgramReleaseFactor = 2.0;     // the compressor kernel's slow program release is poleD(min(2 x release, 5 s))
constexpr double kRampFrames = 8192.0;            // the longest parameter ramp (4096 frames) with margin

uint32_t secondsToFrames(double seconds, double rate) {
    return static_cast<uint32_t>(std::min(std::max(seconds, 0.0), kMaxSeconds) * rate + 0.5);
}

uint32_t clampFrames(double frames, double rate) {
    return static_cast<uint32_t>(std::min(std::max(frames, 0.0), kMaxSeconds * rate) + 0.5);
}

double msFrames(double ms, double rate) { return std::max(ms, 0.0) * 1e-3 * rate; }

// Frames for the impulse response of a biquad of corner f (Hz) and quality q to fall to 2^-24: the analogue prototype pole
// (a complex pair decays at w0 / (2 Q); real poles at the slower root).
double biquadDecay(double f, double q, double rate) {
    f = std::max(f, 1e-3);
    q = std::max(q, 0.01);
    const double w0 = kTwoPi * f / rate;  // rad per frame
    const double k2 = 1.0 / (2.0 * q);
    const double decay = q >= 0.5 ? w0 * k2 : w0 * (k2 - std::sqrt(std::max(k2 * k2 - 1.0, 0.0)));
    return decay > 0.0 ? kLn2To24 / decay : kMaxSeconds * rate;
}

// A Butterworth-family filter of any order up to 8 (also Bessel, and the Linkwitz-Riley pairs) at corner f.
double butterworthDecay(double f, double rate) {
    return kLn2To24 / std::max(kTwoPi * std::max(f, 1e-3) / rate * kButterworthMinRe, 1e-12);
}

// Frames for the poles of z^2 + a1 z + a2 to fall to 2^-24. Every caller doubles this, which covers a repeated pole's
// n r^n.
double poleDecay(double a1, double a2, double rate) {
    const double disc = a1 * a1 - 4.0 * a2;
    const double radius = disc < 0.0 ? std::sqrt(a2) : 0.5 * (std::abs(a1) + std::sqrt(disc));
    if (radius >= 1.0) return kMaxSeconds * rate;
    return radius > 0.0 ? kLn2To24 / -std::log(radius) : 0.0;
}

// PEQ-style sections (type, Hz, dB, Q) from p[first] to p[end): the slowest decay among them.
double sectionsDecay(const float *p, uint32_t first, uint32_t end, double rate) {
    double worst = 0.0;
    for (uint32_t k = first; k + 3 < end; k += 4) {
        // Types 9 and 10 are the halves of one prepared biquad (E33 G124): the numerator (9) rings for two frames, and
        // the denominator (10) holds the poles, as a1 a2 or in deviation form (designPeqSection).
        const int type = static_cast<int>(p[k]);
        if (type == 9) continue;
        if (type == 10) {
            double a1 = p[k + 1], a2 = p[k + 2];
            if (p[k + 3] == 1.0f) {
                const double d0 = p[k + 1], d1 = p[k + 2];
                a1 = d1 + 2.0 * d0 - 2.0;
                a2 = 1.0 - d0 - d1;
            }
            worst = std::max(worst, poleDecay(a1, a2, rate));
            continue;
        }
        worst = std::max(worst, biquadDecay(std::max(static_cast<double>(p[k + 1]), 1e-3), p[k + 3], rate));
    }
    return worst;
}

uint32_t peqTail(const SnapHeader *h, const StageRec &r) {
    return clampFrames(2.0 * sectionsDecay(paramsOf(h, r), 0, r.paramCount, h->sampleRate) + 64.0, h->sampleRate);  // 2x: warping and matched designs
}

uint32_t releaseTail(const SnapHeader *h, double releaseMs, uint32_t lookahead) {
    return std::min(lookahead + secondsToFrames(kFullReduction * releaseMs * 1e-3, h->sampleRate), secondsToFrames(kMaxSeconds, h->sampleRate));
}

// BASS_MGMT: the main high-pass and bass low-pass at [0] (Linkwitz-Riley, or any family and order up to 8), the LFE low-pass [4],
// then each sub's EQ sections; the corners and the sections are in series along the bass path.
uint32_t bassMgmtTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    if (r.paramCount < 9) return 0;
    const double split = std::max(butterworthDecay(p[0], rate), butterworthDecay(p[4], rate));
    uint32_t i = 9;
    const uint32_t n0 = static_cast<uint32_t>(std::max(p[8], 0.0f));
    double eq = sectionsDecay(p, i, std::min(r.paramCount, i + 4 * n0), rate);
    i += 4 * n0;
    if (i < r.paramCount) {  // extension word, then per extra sub: lane, gain, polarity, section count, sections
        const uint32_t extra = static_cast<uint32_t>(std::max(p[i], 0.0f)) & 7u;
        ++i;
        for (uint32_t s = 0; s < extra && i + 3 < r.paramCount; ++s) {
            const uint32_t n = static_cast<uint32_t>(std::max(p[i + 3], 0.0f));
            i += 4;
            eq = std::max(eq, sectionsDecay(p, i, std::min(r.paramCount, i + 4 * n), rate));
            i += 4 * n;
        }
    }
    // E38 S8: a phase mode adds its FIRs and alignment delays (whole lengths, as the FIR stage's tail).
    return clampFrames(2.0 * (split + eq) + 64.0 + kRampFrames + static_cast<double>(systemHistoryFrames(h, r)), rate);
}

// CLEANUP: the parts run in series and each is on or off through a 5 ms mix, so the tail is the sum of the parts that are on.
uint32_t cleanupTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    if (r.paramCount < 10) return 0;
    double frames = kRampFrames;  // on/off mix and the notch retune crossfade
    if (p[0] >= 0.5f) frames += kLn2To24 / (kTwoPi * 0.5 / rate);  // DC blocker, 0.5 Hz corner
    if (p[1] >= 0.5f) {  // Butterworth of 2, 4 or 8 biquads: the sharpest section has Q = 1 / (2 sin(pi / (2 N)))
        const double order = 4.0 * std::pow(2.0, std::min(std::max(static_cast<double>(p[3]), 0.0), 2.0));
        frames += 2.0 * biquadDecay(p[2], 1.0 / (2.0 * std::sin(3.14159265358979323846 / (2.0 * order))), rate);
    }
    if (p[4] >= 0.5f) frames += 2.0 * biquadDecay(p[5], p[7], rate);  // the fundamental is the lowest and slowest notch
    return clampFrames(frames, rate);
}

// PROTECTION: limiter release (dB-domain gain), auto release (400 ms blend plus the 1 s sustain follower), the gain rider
// (speed 3, 10 or 30 s; switched off but still letting go it blocks idle instead, `protectionIdleBlocked`), the look-ahead and the half-band histories.
uint32_t protectionTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    if (r.paramCount < 7) return 0;
    const bool hasWord = r.paramCount == 8 || r.paramCount == 19;
    const uint32_t word = hasWord ? static_cast<uint32_t>(std::max(p[r.paramCount - 1], 0.0f)) : 0u;
    double seconds = 0.0;
    if (p[0] >= 0.5f) {
        seconds = (word & 4u) != 0 ? kFullReduction * (0.4 + 1.0) : kFullReduction * p[3] * 1e-3;
        seconds += p[4] * 1e-3;  // look-ahead
    }
    if (r.paramCount >= 18 && p[14] >= 0.5f) {
        const int speed = static_cast<int>(p[17]);
        seconds = std::max(seconds, kFullReduction * (speed == 0 ? 3.0 : speed == 1 ? 10.0 : 30.0));
    }
    return clampFrames(seconds * rate + 1024.0, rate);
}

// DYN_EQ: per band the filter, the detector window and the slower of attack and release (the gain smoother runs in dB); an
// upward band drifts toward its boost at silence, which these cover.
uint32_t dynEqTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    double worst = 0.0;
    for (uint32_t k = 1; k + (N60_DYN_EQ_BAND_PARAMS - 1) < r.paramCount; k += N60_DYN_EQ_BAND_PARAMS) {
        const double filter = 2.0 * biquadDecay(p[k + 1], p[k + 2], rate);
        const double det = kDetectorTau * msFrames(p[k + 14], rate) + kFullReduction * msFrames(std::max(p[k + 7], p[k + 8]), rate);
        worst = std::max(worst, filter + det);
    }
    return clampFrames(worst + 64.0, rate);
}

uint32_t compressorTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    const double rel = r.paramCount > 4 ? p[4] : 0.0;
    const double atk = r.paramCount > 3 ? p[3] : 0.0;
    const bool prog = r.paramCount > 7 && p[7] >= 0.5f;
    double ms = (prog ? kProgramReleaseFactor : 1.0) * rel;
    if (r.paramCount > 6 && p[6] >= 0.5f) ms = std::max(ms, atk);
    if (r.paramCount >= 20 && p[17] >= 0.5f) ms = std::max(ms, atk);  // ABI v66: upward is feed-forward; the lift falls at Attack, rises at Release
    const double window = (r.paramCount > 13 && p[12] >= 0.5f) ? p[13] : 0.0;
    const double hp = (r.paramCount > 8 && p[8] > 0.0f) ? 2.0 * biquadDecay(p[8], 0.7071, rate) : 0.0;  // side-chain high-pass
    return clampFrames(releaseTail(h, ms, r.paramCount >= 15 ? static_cast<uint32_t>(p[14]) : 0u) + kDetectorTau * msFrames(window, rate) + hp, rate);
}

uint32_t expanderTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    // Opening and closing speeds can swap ([14]), so take the slower of attack and release, plus hold and the RMS window.
    const double rel = r.paramCount > 4 ? std::max(p[3], p[4]) : 0.0;
    const double hold = r.paramCount > 6 ? p[6] : 0.0;
    const double window = (r.paramCount > 9 && p[8] >= 0.5f) ? p[9] : 0.0;
    const double hp = (r.paramCount > 10 && p[10] > 0.0f) ? 2.0 * biquadDecay(p[10], 0.7071, rate) : 0.0;
    return clampFrames(releaseTail(h, rel, r.paramCount >= 14 ? static_cast<uint32_t>(p[13]) : 0u) + msFrames(hold, rate) + kDetectorTau * msFrames(window, rate) + hp, rate);
}

// CROSSTALK (E35 S2): a 2x2 FIR of [0] taps behind one 256-frame partition and the dry delay, plus the strength ramp.
uint32_t crosstalkTail(const SnapHeader *h, const StageRec &r) {
    return clampFrames(static_cast<double>(xtc::tailFrames(paramsOf(h, r))) + kRampFrames, h->sampleRate);
}

// HEADPHONE: the 512-frame delay ring, the crossfeed low-pass [4], the ear sections (A then B from [11]) and the ramp.
uint32_t headphoneTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    if (r.paramCount < 11) return clampFrames(kRampFrames, rate);
    const double lp = biquadDecay(p[4], 0.7071, rate);
    const double sec = sectionsDecay(p, 11, r.paramCount, rate);
    return clampFrames(512.0 + 2.0 * (lp + sec) + kRampFrames, rate);
}

// PAUSE_GATE: the detector falls at a fixed 10 ms (to rest from full scale down to the threshold, and on to 2^-24), then
// the hold, then the fade-out; fade-in only runs when the signal is back.
uint32_t pauseGateTail(const SnapHeader *h, const StageRec &r) {
    const double rate = h->sampleRate;
    if (r.paramCount < 5) return 0;
    const float *p = paramsOf(h, r);
    const double det = 10.0 * (kLn2To24 + std::abs(static_cast<double>(p[0])) * 0.115129);
    return clampFrames(msFrames(det + p[2] + kLn2To24 * p[3], rate) + 1024.0, rate);
}

// XOVER: the two corners (any family, order up to 8), the Linkwitz transform poles and the EQ sections, in series.
uint32_t xoverTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    if (r.paramCount < 14) return 0;
    double worst = 0.0;
    if (p[0] < 3.0f) worst += butterworthDecay(p[2], rate);
    if (p[3] < 3.0f) worst += butterworthDecay(p[5], rate);
    if (p[8] >= 0.5f) worst += biquadDecay(p[11], p[12], rate) + biquadDecay(p[9], p[10], rate);
    worst += sectionsDecay(p, 14, r.paramCount, rate);
    return clampFrames(2.0 * worst + 64.0 + kRampFrames, rate);
}

// IMAGE: the 5 ms glide and the widener's Linkwitz-Riley 4 splits (two Butterworth biquads, Q 0.7071, in series).
uint32_t imageTail(const SnapHeader *h, const StageRec &r) {
    const double rate = h->sampleRate;
    if (r.paramCount < 5) return 0;
    const float *p = paramsOf(h, r);
    return clampFrames(4.0 * std::max(biquadDecay(p[3], 0.7071, rate), biquadDecay(p[4], 0.7071, rate)) + kRampFrames, rate);
}

// DEESS: the de-harsh shelf, the band-pass side chain (centre f 2^(-1/Q)) and the gain smoother (dB domain) at the slower
// of attack and release.
uint32_t deessTail(const SnapHeader *h, const StageRec &r) {
    const double rate = h->sampleRate;
    if (r.paramCount < 12) return 0;
    const float *p = paramsOf(h, r);
    const double shelf = biquadDecay(p[1], 0.7071, rate);
    const double q = std::max(static_cast<double>(p[8]), 0.5);
    const double band = biquadDecay(p[4] * std::pow(2.0, -1.0 / q), q, rate);
    const double gain = kFullReduction * msFrames(std::max(p[9], p[10]), rate);
    return clampFrames(2.0 * std::max(shelf, band) + gain + kDetectorTau * msFrames(10.0, rate) + kRampFrames, rate);
}

// Two-band room and driver FIR: [0] D, [1] N, [2] M, [3] E when paramCount = 4 + N + M. Full-rate taps, decimated taps (M x D
// frames) and the half-band states.
uint32_t twoBandTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    if (r.paramCount < 4) return 0;
    const double d = std::max(static_cast<double>(p[0]), 1.0), n = p[1], m = p[2];
    const double e = (r.paramCount == 4 + static_cast<uint32_t>(n) + static_cast<uint32_t>(m)) ? p[3] : 0.0;
    return clampFrames(e + std::max(n, m * d) + dspLatency(h, r) + 2.0 * N60_FIR_PARTITION_FRAMES + 4096.0, h->sampleRate);
}

// DENOISER: the spectral frame (up to 4096), its overlap and the gain smoothing. The noise profile it learns in silence is
// held, not decayed (design note S5, Q12: the denoiser profile is never touched); test_idle checks it with reduction off.
uint32_t denoiserTail(const SnapHeader *h) { return clampFrames(4.0 * 4096.0 + 0.5 * h->sampleRate, h->sampleRate); }

constexpr double kGainTau = 20.0;  // time constants for a dB-domain gain smoother (at most 20 dB of travel) to settle within 2^-24

// STEREO_CROSSOVER (all parameters fixed at build): the mains high-pass and sub low-pass of any family and order up to 8, in
// series with the optional alignment all-pass; the sub path runs the low-pass then the all-pass.
uint32_t stereoCrossoverTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    if (r.paramCount < 8) return 0;
    double worst = 2.0 * butterworthDecay(p[0], rate);  // Butterworth, Bessel and Linkwitz-Riley of any order up to 8, high-pass and low-pass
    if (p[5] != 0.0f) worst += biquadDecay(p[6], p[7], rate);
    return clampFrames(2.0 * worst + 64.0, rate);
}

// LOUDNESS: three parts, each on or off through a 5 ms bypass. Match and an integrated per-band contour share a 3 s
// mean-square measurement that must fall to the 1e-12 floor (30 time constants) so a resume starts from the state a never-idle
// twin reaches; the match gain then settles on its attack and release poles. The contour glides on a 50 ms pole and the
// leveler runs two detectors, an envelope, a 0.5 Hz-class modulation high-pass and a modulation measurement, then its boost.
uint32_t loudnessTail(const SnapHeader *h, const StageRec &r) {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    if (r.paramCount < 32) return 0;
    const bool matchOn = p[0] >= 0.5f;
    const bool contourOn = p[6] >= 0.5f;
    const bool integrated = contourOn && p[8] >= 0.5f && p[9] == 1.0f;  // source 2 (calibrated) measures nothing
    const bool levOn = p[14] >= 0.5f;
    double frames = msFrames(150.0, rate);  // a part fading to bypass on its 5 ms pole
    if (matchOn || integrated) {
        frames += kDetectorTau * 3.0 * rate;                                                                           // measurement
        frames += 2.0 * (biquadDecay(38.13547, 0.5003270373, rate) + biquadDecay(1681.97445, 0.7071752369, rate));  // K-weighting
        if (matchOn) frames += kGainTau * std::max(p[4], p[5]) * rate;
    }
    if (contourOn) frames += 2.0 * (biquadDecay(120.0, 0.7071067812, rate) + biquadDecay(8000.0, 0.7071067812, rate)) + kGainTau * 0.05 * rate;
    if (levOn) {
        const double modTau = 1.0 / (kTwoPi * std::max(static_cast<double>(p[25]), 0.1));
        frames += 2.0 * std::max(biquadDecay(p[16], 0.7071067812, rate), biquadDecay(p[17], 0.7071067812, rate));
        frames += kDetectorTau * (msFrames(p[21], rate) + msFrames(p[27], rate) + modTau * rate + msFrames(p[28], rate));
        frames += kGainTau * msFrames(std::max(p[22], p[23]), rate);
    }
    return clampFrames(frames, rate);
}

// MULTIBAND: the lookahead rings, the crossover tree (the lowest corner decides; at most four sections in series), the band
// sidechain high-pass, the RMS window and the slowest gain smoother. Off: only the lookahead and the 5 ms fade.
uint32_t multibandTail(const SnapHeader *h, const StageRec &r) {
    const double rate = h->sampleRate;
    const MultibandIdle d = multibandIdle(h, r);
    double frames = d.lookahead + msFrames(150.0, rate);
    if (d.on) {
        frames += 4.0 * butterworthDecay(d.lowestCornerHz, rate) + 64.0;
        if (d.maxSidechainHz > 0.0f) frames += 2.0 * biquadDecay(d.maxSidechainHz, 0.7071067812, rate);
        frames += kDetectorTau * msFrames(d.rmsWindowMs, rate) + kFullReduction * msFrames(d.slowestMs, rate);
    }
    return clampFrames(frames, rate);
}

// FRAC_DELAY: ring of 8192 frames and a Thiran all-pass of order at most 3.
constexpr double kFracDelayFrames = 8192.0 + 4096.0;

// A bound host processor blocks idle unless it registered a quiescence query that says yes (ABI v76). Asked on every silent
// block, idle ones included, so a processor that has work again is called again by that block.
bool externalIdleBlocked(const ExternalSlot *x) N60_RT_NONBLOCKING {
    if (x == nullptr || x->fn.load(std::memory_order_acquire) == nullptr) return false;
    const n60_external_quiescent_fn query = x->quiescent.load(std::memory_order_acquire);
    if (query == nullptr) return true;
    N60_RT_TRUST_BEGIN  // the callback obeys the realtime rules by contract (graph.h)
    return query(x->context) == 0;
    N60_RT_TRUST_END
}

// Guard params [0] and [1] are its error and reference lanes; -1 (both, for a host-fed pair) leaves only the anti-noise lane,
// which is exact zero whenever the graph may idle.
bool guardIdleBlocked(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    if (r.kind != N60_STAGE_ANC_GUARD) return false;
    const float *p = paramsOf(h, r);
    return r.paramCount < 2 || p[0] >= 0.0f || p[1] >= 0.0f;
}

}  // namespace

IdleClass idleClassOf(uint32_t kind) N60_RT_NONBLOCKING {
    if (isRetiredStageKind(kind)) return IdleClass::Unaudited;  // E23 S9 (G113): never a real kind again
    switch (kind) {
        case N60_STAGE_METER_IN:
        case N60_STAGE_METER_OUT:  // FINAL_METER runs as METER_OUT
        case N60_STAGE_ANALYSER_TAP_EQ:
        case N60_STAGE_ANALYSER_TAP_DYN:
        case N60_STAGE_THERMAL_LIMIT:
        // E14 S4 (G8): the upmix keeps its STFT frame grid, statistics and pass-through state in step with a graph that never
        // idles (the mask is not shift-invariant, so a skip could not resume like a twin); its tail holds entry until its
        // output is exact zero, so only zeros reach the skipped stages after it.
        // E38 S18: the HPR dynamics restore is the same: its STFT grids are not shift-invariant, so it keeps running, and its tail
        // (latency, look-ahead and two stage-A frames) holds entry until its output is exact zero.
        case N60_STAGE_DYN_RESTORE_HPR:
        // The howl guard keeps running: its histories, ramps and counters then match a graph that never idles. A guard that
        // listens to a microphone or a reference lane still refuses idle (guardIdleBlocked).
        case N60_STAGE_ANC_GUARD:
        case N60_STAGE_UPMIX: return IdleClass::Keep;
        case N60_STAGE_GENERATOR:  // PROBE_FEED runs as the generator
        case N60_STAGE_ANC_INJECT:
        case N60_STAGE_ANC_CAPTURE:
        case N60_STAGE_MIMO:
        case N60_STAGE_MIMO_ROUTED:
        case N60_STAGE_EXTERNAL: return IdleClass::Blocker;
        case N60_STAGE_SANITISE:  // FINAL_SANITISE runs as SANITISE
        case N60_STAGE_GAIN:      // OUTPUT_GAIN runs as GAIN
        case N60_STAGE_MS_ENCODE:
        case N60_STAGE_MS_DECODE:
        case N60_STAGE_MUTE:
        case N60_STAGE_DITHER:
        case N60_STAGE_DELAY:  // LANE_DELAY runs as DELAY
        case N60_STAGE_PEQ:
        case N60_STAGE_DYN_EQ:
        case N60_STAGE_FIR:  // ROOM_FIR, SPEAKER_IR and DRIVER_FIR run as FIR
        case N60_STAGE_COMPRESSOR:  // CORE_DYNAMICS runs as the compressor
        case N60_STAGE_EXPANDER:
        case N60_STAGE_BASS_MGMT:
        case N60_STAGE_CLEANUP:
        case N60_STAGE_AMBIENT:
        case N60_STAGE_PROTECTION:
        // E23 S5c: audited from the parameters; each has a per-kind twin test in test_idle.
        case N60_STAGE_CROSSFEED:
        case N60_STAGE_CROSSTALK:
        case N60_STAGE_HEADPHONE:
        case N60_STAGE_PAUSE_GATE:
        case N60_STAGE_FRAC_DELAY:
        case N60_STAGE_ROUTE:
        case N60_STAGE_XOVER:
        case N60_STAGE_IMAGE:
        case N60_STAGE_DEESS:
        case N60_STAGE_DENOISER:
        case N60_STAGE_ROOM_FIR_TWO_BAND:  // DRIVER_FIR_TWO_BAND runs as ROOM_FIR_TWO_BAND
        // E23 S5d: the last kinds, each with a per-kind twin test in test_idle.
        case N60_STAGE_STEREO_CROSSOVER:
        case N60_STAGE_LOUDNESS:
        case N60_STAGE_MULTIBAND:
        case N60_STAGE_BINAURAL:
            return IdleClass::Safe;
        default: return IdleClass::Unaudited;
    }
}

namespace {

uint32_t plainStageTail(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    const float *p = paramsOf(h, r);
    switch (r.kind) {
        case N60_STAGE_FIR: return r.paramCount + dspLatency(h, r) + 2 * N60_FIR_PARTITION_FRAMES;  // taps + latency + partition
        case N60_STAGE_DELAY: return r.capacity + secondsToFrames(0.005, h->sampleRate);  // frames in use (<= capacity) + 5 ms crossfade
        case N60_STAGE_PEQ: return peqTail(h, r);
        case N60_STAGE_COMPRESSOR: return compressorTail(h, r);
        case N60_STAGE_EXPANDER: return expanderTail(h, r);
        case N60_STAGE_AMBIENT: {
            // Derived from the parts that are on: match release [5] s, leveler release [23] ms; a part that is off adds
            // nothing beyond the 6 s floor shared with the other slow stages.
            double seconds = 6.0;
            if (r.paramCount > 5 && p[0] >= 0.5f) seconds = std::max(seconds, kLn2To24 * p[5]);
            if (r.paramCount > 23 && p[14] >= 0.5f) seconds = std::max(seconds, kLn2To24 * p[23] * 1e-3);
            return secondsToFrames(seconds, h->sampleRate);
        }
        case N60_STAGE_DYN_EQ: return dynEqTail(h, r);
        case N60_STAGE_BASS_MGMT: return bassMgmtTail(h, r);
        case N60_STAGE_CLEANUP: return cleanupTail(h, r);
        case N60_STAGE_PROTECTION: return protectionTail(h, r);
        case N60_STAGE_CROSSFEED:
        case N60_STAGE_ROUTE: return clampFrames(kRampFrames, h->sampleRate);  // memoryless; only the gain ramp
        case N60_STAGE_CROSSTALK: return crosstalkTail(h, r);
        case N60_STAGE_HEADPHONE: return headphoneTail(h, r);
        case N60_STAGE_PAUSE_GATE: return pauseGateTail(h, r);
        case N60_STAGE_FRAC_DELAY: return clampFrames(kFracDelayFrames, h->sampleRate);
        case N60_STAGE_XOVER: return xoverTail(h, r);
        case N60_STAGE_IMAGE: return imageTail(h, r);
        case N60_STAGE_DEESS: return deessTail(h, r);
        case N60_STAGE_DENOISER: return denoiserTail(h);
        case N60_STAGE_ROOM_FIR_TWO_BAND: return twoBandTail(h, r);
        case N60_STAGE_STEREO_CROSSOVER: return stereoCrossoverTail(h, r);
        case N60_STAGE_LOUDNESS: return loudnessTail(h, r);
        case N60_STAGE_MULTIBAND: return multibandTail(h, r);
        case N60_STAGE_DYN_RESTORE_HPR: return clampFrames(hprIdleFrames(h, r), h->sampleRate);
        case N60_STAGE_BINAURAL: return matrixIdleTail(h, r);
        case N60_STAGE_UPMIX: return upmixstage::idleTail(h, r);
        default: return 0;  // memoryless (gain, M/S, mute, dither, sanitise) and the keep-running and blocker classes
    }
}

}  // namespace

namespace {

// E23 S5e. Q of a modulated boost or cut can ring this much longer than the band's own Q.
constexpr double kModulatedQ = 8.0;
constexpr double kShelfQ = 0.7071067812 * 4.0;

double ramped(double frames) { return frames + kRampFrames; }

// The audio path of a kind in idleSettles: filters in the signal path and gain ramps. Look-ahead rings are lookaheadFrames.
// Detectors, side chains, measurements, holds and releases are control state and are not here.
uint32_t audibleStageTail(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    const float *p = paramsOf(h, r);
    const double rate = h->sampleRate;
    switch (r.kind) {
        case N60_STAGE_COMPRESSOR:
        case N60_STAGE_EXPANDER: {
            // Listen puts the side-chain high-pass in the signal path: compressor [8] with [15], expander [10] with [12].
            const bool comp = r.kind == N60_STAGE_COMPRESSOR;
            const uint32_t listen = comp ? 15u : 12u;
            const float hp = r.paramCount > listen && p[listen] >= 0.5f ? p[comp ? 8 : 10] : 0.0f;
            return clampFrames(ramped(hp > 0.0f ? 2.0 * butterworthDecay(hp, rate) : 0.0), rate);
        }
        case N60_STAGE_DYN_EQ: {
            double worst = 0.0;
            for (uint32_t k = 1; k + (N60_DYN_EQ_BAND_PARAMS - 1) < r.paramCount; k += N60_DYN_EQ_BAND_PARAMS) {
                worst = std::max(worst, biquadDecay(p[k + 1], std::max(static_cast<double>(p[k + 2]), 0.7071) * kModulatedQ, rate));
            }
            return clampFrames(ramped(2.0 * worst + 64.0), rate);
        }
        case N60_STAGE_LOUDNESS: {
            if (r.paramCount < 32) return clampFrames(kRampFrames, rate);
            double frames = msFrames(150.0, rate);
            if (p[6] >= 0.5f) frames += 2.0 * (biquadDecay(120.0, kShelfQ, rate) + biquadDecay(8000.0, kShelfQ, rate));
            if (p[14] >= 0.5f) frames += 2.0 * (biquadDecay(p[16], kShelfQ, rate) + biquadDecay(p[17], kShelfQ, rate));
            return clampFrames(ramped(frames), rate);
        }
        case N60_STAGE_MULTIBAND: {
            const MultibandIdle d = multibandIdle(h, r);
            double frames = msFrames(150.0, rate);
            if (d.on) frames += 4.0 * butterworthDecay(d.lowestCornerHz, rate) + 64.0;
            if (d.on && d.maxSidechainHz > 0.0f) frames += 2.0 * butterworthDecay(d.maxSidechainHz, rate);  // listen: in the path
            return clampFrames(ramped(frames), rate);
        }
        case N60_STAGE_DEESS: {
            if (r.paramCount < 12) return clampFrames(kRampFrames, rate);
            const double q = std::max(static_cast<double>(p[8]), 0.5);
            const double shelf = biquadDecay(p[1], kShelfQ, rate);
            const double band = biquadDecay(p[4] * std::pow(2.0, -1.0 / q), q, rate);
            return clampFrames(ramped(2.0 * std::max(shelf, band)), rate);
        }
        case N60_STAGE_PROTECTION: return clampFrames(ramped(1024.0), rate);  // half-band histories
        case N60_STAGE_AMBIENT: return secondsToFrames(6.0, rate);           // the floor of its full wait
        default: return plainStageTail(h, r);
    }
}

// Look-ahead rings of a kind in idleSettles. They are in series, so the graph sums them (the full waits are long enough to
// cover them without).
uint32_t lookaheadFrames(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    const float *p = paramsOf(h, r);
    switch (r.kind) {
        case N60_STAGE_COMPRESSOR: return r.paramCount >= 15 ? static_cast<uint32_t>(std::max(p[14], 0.0f)) : 0u;
        case N60_STAGE_EXPANDER: return r.paramCount >= 14 ? static_cast<uint32_t>(std::max(p[13], 0.0f)) : 0u;
        case N60_STAGE_MULTIBAND: return multibandIdle(h, r).lookahead;
        case N60_STAGE_PROTECTION: return r.paramCount > 4 ? clampFrames(msFrames(p[4], h->sampleRate), h->sampleRate) : 0u;
        default: return 0;
    }
}

}  // namespace

bool idleSettles(uint32_t kind) N60_RT_NONBLOCKING {
    switch (kind) {
        case N60_STAGE_LOUDNESS:
        case N60_STAGE_PROTECTION:
        case N60_STAGE_COMPRESSOR:
        case N60_STAGE_EXPANDER:
        case N60_STAGE_DYN_EQ:
        case N60_STAGE_MULTIBAND:
        case N60_STAGE_DEESS:
        case N60_STAGE_AMBIENT: return true;
        default: return false;
    }
}

// E23 S7a: a shed stage's tail is its ring; one in transition adds its ring and fade to its own tail (shed.hpp).
uint32_t idleStageTail(const SnapHeader *h, const StageRec &r) N60_RT_NONBLOCKING {
    return shedIdleTail(h, r, plainStageTail(h, r));
}

namespace {

// Delay lines and FIRs fill in series and add; every other stage is recursive memory that decays by feedback.
bool isStructural(uint32_t kind) {
    switch (kind) {
        case N60_STAGE_FIR:
        case N60_STAGE_DELAY:
        case N60_STAGE_FRAC_DELAY:
        case N60_STAGE_BINAURAL:
        case N60_STAGE_DYN_RESTORE_HPR:
        case N60_STAGE_UPMIX:  // a frame and the overlap-add flush in series; its decorrelator decay is counted in its own tail
        case N60_STAGE_ROOM_FIR_TWO_BAND: return true;
        default: return false;
    }
}

// Safe stages, and the keep-running upmix (E14 S4, G8), whose output must be exact zero before the stages after it are
// skipped. The other keep-running stages (meters, analyser taps, thermal limiter) write no signal of their own.
bool hasIdleTail(uint32_t kind) N60_RT_NONBLOCKING {
    const IdleClass c = idleClassOf(kind);
    return c == IdleClass::Safe || kind == N60_STAGE_UPMIX || kind == N60_STAGE_DYN_RESTORE_HPR;
}

// Sets a stage's full wait and the part of it entry waits for (idle.hpp).
void stageTails(const SnapHeader *h, StageRec &r) N60_RT_NONBLOCKING {
    r.tailFrames = hasIdleTail(r.kind) ? idleStageTail(h, r) : 0u;
    r.audibleTail = idleSettles(r.kind) ? std::min(shedIdleTail(h, r, audibleStageTail(h, r)), r.tailFrames) : r.tailFrames;
}

void aggregate(SnapHeader *h) {
    const StageRec *table = stages(h);
    uint64_t structural = 0, lookahead = 0;
    uint32_t recursive = 0, audible = 0;
    float entry = kIdleEntryPeak;
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        const StageRec &r = table[i];
        if (isStructural(r.kind)) {
            structural += r.tailFrames;
        } else {
            recursive = std::max(recursive, r.tailFrames);
            audible = std::max(audible, r.audibleTail);
            if (idleSettles(r.kind)) lookahead += lookaheadFrames(h, r);
        }
        if (r.kind == N60_STAGE_DITHER && r.paramCount >= 1) {
            entry = std::max(entry, std::ldexp(2.0f, 1 - static_cast<int>(paramsOf(h, r)[0])));  // TPDF peaks reach two steps of 2^-(bits-1)
        }
    }
    // Memory that decays by feedback overlaps in a cascade, so the slowest bounds them all; the factor 2 covers the cascade's
    // t * exp(-t / tau) shape. Delay lines and FIRs fill in series and add.
    const uint64_t total = std::min<uint64_t>(structural + 2ull * recursive, 0xffffffffu);
    // E23 S5e: entry waits for the audible tails; the settling stages run on to the full wait.
    h->idleSettleFrames = static_cast<uint32_t>(total);
    h->idleTailFrames = static_cast<uint32_t>(std::min<uint64_t>(structural + lookahead + 2ull * audible, total));
    h->idleEntryPeak = entry;
}

}  // namespace

void idleComputeTails(SnapHeader *h) N60_RT_NONBLOCKING {
    StageRec *table = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        StageRec &r = table[i];
        stageTails(h, r);
        r.tailDirty = 0;
    }
    aggregate(h);
}

bool idleRefreshTails(SnapHeader *h) N60_RT_NONBLOCKING {
    StageRec *table = stages(h);
    bool any = false;
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        StageRec &r = table[i];
        if (r.tailDirty == 0) continue;
        r.tailDirty = 0;
        stageTails(h, r);
        any = true;
    }
    if (any) aggregate(h);
    return any;
}

uint32_t idleBlockers(const SnapHeader *h) N60_RT_NONBLOCKING {
    uint32_t bits = 0;
    const StageRec *table = stages(h);
    for (uint32_t i = 0; i < h->stageCount; ++i) {
        const StageRec &r = table[i];
        if (protectionIdleBlocked(h, r)) bits |= N60_IDLE_BLOCK_RIDER;
        if (guardIdleBlocked(h, r)) bits |= N60_IDLE_BLOCK_ANC;
        switch (idleClassOf(r.kind)) {
            case IdleClass::Safe:
            case IdleClass::Keep: break;
            case IdleClass::Unaudited: bits |= N60_IDLE_BLOCK_UNAUDITED; break;
            case IdleClass::Blocker:
                switch (r.kind) {
                    case N60_STAGE_GENERATOR:
                        if (generatorIdleBlocked(h, r)) bits |= N60_IDLE_BLOCK_GENERATOR;
                        break;
                    case N60_STAGE_ANC_INJECT:
                        if (r.paramCount > 1 && paramsOf(h, r)[1] != 0.0f) bits |= N60_IDLE_BLOCK_ANC;
                        break;
                    case N60_STAGE_ANC_CAPTURE:
                        if (r.paramCount > 0 && paramsOf(h, r)[0] != 0.0f) bits |= N60_IDLE_BLOCK_ANC;
                        break;
                    case N60_STAGE_MIMO:
                    case N60_STAGE_MIMO_ROUTED:
                        if (mimoIdleBlocked(h, r)) bits |= N60_IDLE_BLOCK_MIMO;
                        break;
                    default:  // EXTERNAL
                        if (externalIdleBlocked(h->external)) bits |= N60_IDLE_BLOCK_EXTERNAL;
                        break;
                }
                break;
        }
    }
    return bits;
}

bool idleInputSilent(const float *const *in, uint32_t channels, uint32_t frames) N60_RT_NONBLOCKING {
    constexpr uint32_t kChunk = 256;
    for (uint32_t c = 0; c < channels; ++c) {
        const float *x = in[c];
        for (uint32_t start = 0; start < frames; start += kChunk) {
            const uint32_t n = std::min(kChunk, frames - start);
            uint32_t acc = 0;
            for (uint32_t i = 0; i < n; ++i) acc |= std::bit_cast<uint32_t>(x[start + i]) & 0x7fffffffu;
            if (acc != 0) return false;  // early exit: music is rejected after 256 samples
        }
    }
    return true;
}

bool idleAtOrBelow(const float *const *lanes, uint32_t channels, uint32_t frames, float bound) N60_RT_NONBLOCKING {
    uint32_t bad = 0;
    for (uint32_t c = 0; c < channels; ++c) {
        const float *x = lanes[c];
        for (uint32_t i = 0; i < frames; ++i) bad |= std::fabs(x[i]) <= bound ? 0u : 1u;  // NaN fails the test
    }
    return bad == 0;
}

}  // namespace n60
