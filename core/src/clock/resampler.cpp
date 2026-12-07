// E37 S1: adaptive polyphase resampler for a satellite output (C++ port and replacement of the legacy
// N60AdaptiveSampleRate, with the Q1 kernel) and its low-frequency variant. See n60/clock.h for the contract.
//
// Derivation. The kernel is a Kaiser-windowed sinc, h(d) = c sinc(c d) I0(beta sqrt(1 - (d/H)^2)) / I0(beta), c the
// cutoff in units of the lower Nyquist and H half the tap count, sampled on a table of `phases` fractional offsets with
// linear interpolation between neighbouring rows (Smith, "Digital Audio Resampling", JOS). With c = 1 the transition band
// runs from 0.9 to 1.1 x Nyquist; beta = 12.3 gives about 120 dB of stopband (Kaiser's formula beta = 0.1102 (A - 8.7)),
// and 96 taps meet the width (N = (A - 8) / (2.285 dw), dw = 2 pi 0.1). Each row is normalised to unit DC gain.
// Realtime: push and pull allocate nothing and take no lock; the ring indices are single-writer atomics.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <new>

#include "../halfband.hpp"
#include "n60/clock.h"
#include "n60/nothrow_array.hpp"
#include "resampler_internal.hpp"

static_assert(std::atomic<uint64_t>::is_always_lock_free, "ring indices must be lock-free");

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kKaiserBeta = 12.3;
constexpr uint32_t kMaxHalvings = 4;
constexpr uint32_t kChunk = 512;  // input frames per decimation chunk
constexpr uint32_t kHistSlots = 128;
constexpr uint32_t kInterpSlots = 64;
constexpr uint32_t kHalfbandOdd = 2 * n60::kHalfbandK;  // 36 odd taps
constexpr double kMaxPpm = 5000.0;

inline bool finitePositive(double v) { return std::isfinite(v) && v > 0.0; }

double besselI0(double x) {
    double sum = 1.0, term = 1.0;
    const double y = x * x * 0.25;
    for (int k = 1; k <= 60; ++k) {
        term *= y / (static_cast<double>(k) * k);
        sum += term;
        if (term <= sum * 1e-17) break;
    }
    return sum;
}

double normalizedSinc(double v) {
    if (std::fabs(v) < 1e-12) return 1.0;
    const double a = kPi * v;
    return std::sin(a) / a;
}

uint32_t nextPow2(uint32_t v) {
    uint32_t p = 1;
    while (p < v && p < 0x80000000u) p <<= 1;
    return p;
}

// One half-band stage of the low-frequency lane. Decimating and interpolating variants share the state layout.
struct HalfbandStage {
    n60::NothrowArray<float> hist;  // [slot][channel]
    uint32_t widx = 0;
    uint32_t parity = 0;
};

}  // namespace

struct n60_clock_resampler {
    n60_clock_resampler_config cfg{};
    uint32_t channels = 0, taps = 0, half = 0, phases = 0, mask = 0, target = 0, halvings = 0, D = 1;
    double laneInRate = 0.0, laneOutRate = 0.0, nominalStep = 1.0;
    bool bypassAllowed = false;
    n60::NothrowArray<float> ring, table;
    n60::NothrowArray<double> sums;
    n60::NothrowArray<float> hodd;
    // Low-frequency lane. dec* and scratchA/B belong to the producer; itp*, ipA/B and pend to the consumer.
    HalfbandStage dec[kMaxHalvings], itp[kMaxHalvings];
    n60::NothrowArray<float> scratchA, scratchB, ipA, ipB, pend;
    uint32_t pendCount = 0, pendPos = 0;

    // Producer-owned.
    std::atomic<uint64_t> write{0};
    std::atomic<uint64_t> pushed{0}, dropped{0}, overruns{0};
    // Consumer-owned.
    std::atomic<uint64_t> reclaim{0};
    std::atomic<uint64_t> readIndex{0};
    std::atomic<uint64_t> produced{0}, starved{0}, underruns{0};
    std::atomic<uint32_t> primedFlag{0}, bypassFlag{0};
    // E37 G30: set by the first pull after create, reset or a re-arm (satellite relock). Until the consumer runs, the
    // producer's drops are start-up fill (a satellite that starts after the master), not overruns, so push does not count
    // them. Pull sets it; the control thread clears it, normally while both sides are stopped (a clear while running only
    // mis-gates one callback's count).
    std::atomic<uint32_t> pulledFlag{0};
    double pos = 0.0, mix = 0.0, gain = 0.0;
    int64_t posB = 0;
    bool primed = false, recentrePending = false, bypassPending = false;
    int64_t oldestPending = -1;
    double anchor = std::numeric_limits<double>::quiet_NaN();  // E37 S4a: consumer-owned prime position (NaN: none this pull)
    bool anchoredMode = false;                                 // set at create by the satellite; never changes after
    bool anchorFallback = false;                               // anchored mode: the v3 prime is allowed this pull
    std::atomic<bool> recentreRequest{false}, restartRequest{false};
};

namespace {

bool configValid(const n60_clock_resampler_config &c, uint32_t taps, uint32_t phases) {
    if (c.structSize < sizeof(n60_clock_resampler_config)) return false;
    if (c.channels == 0 || c.channels > N60_CLOCK_MAX_CHANNELS) return false;
    if (!finitePositive(c.inputRate) || !finitePositive(c.outputRate)) return false;
    if (c.lowFrequencyHalvings > kMaxHalvings) return false;
    if (taps < 16 || taps > N60_CLOCK_MAX_TAPS || (taps & 1u)) return false;
    if (phases < 64 || phases > N60_CLOCK_MAX_PHASES) return false;
    if (c.capacityFrames < 256 || c.capacityFrames > N60_CLOCK_MAX_RING_FRAMES) return false;
    if (c.targetFillFrames < taps || c.capacityFrames < 2u * c.targetFillFrames) return false;
    if (c.capacityFrames < c.targetFillFrames + 4u * taps) return false;
    return true;
}

bool buildTable(n60_clock_resampler *r) {
    const uint32_t taps = r->taps, phases = r->phases, half = r->half;
    const double cutoff = std::min(1.0, r->laneOutRate / r->laneInRate);
    const double i0Beta = besselI0(kKaiserBeta);
    for (uint32_t p = 0; p <= phases; ++p) {
        const double frac = static_cast<double>(p) / phases;
        float *row = r->table.data() + static_cast<size_t>(p) * taps;
        double coef[N60_CLOCK_MAX_TAPS];
        double sum = 0.0;
        for (uint32_t t = 0; t < taps; ++t) {
            const double d = (static_cast<double>(t) - (static_cast<double>(half) - 1.0)) - frac;
            const double u = d / half;
            double w = 0.0;
            if (std::fabs(u) <= 1.0) w = besselI0(kKaiserBeta * std::sqrt(std::max(0.0, 1.0 - u * u))) / i0Beta;
            coef[t] = cutoff * normalizedSinc(cutoff * d) * w;
            sum += coef[t];
        }
        if (!std::isfinite(sum) || std::fabs(sum) < 1e-12) return false;
        for (uint32_t t = 0; t < taps; ++t) row[t] = static_cast<float>(coef[t] / sum);
    }
    return true;
}

// Half-band decimation by two of n interleaved frames; returns frames written. The stage keeps its phase between calls.
uint32_t decimate(n60_clock_resampler *r, HalfbandStage &s, const float *in, uint32_t n, float *out) {
    const uint32_t ch = r->channels;
    uint32_t produced = 0;
    double acc[N60_CLOCK_MAX_CHANNELS];
    for (uint32_t f = 0; f < n; ++f) {
        float *slot = s.hist.data() + static_cast<size_t>(s.widx & (kHistSlots - 1)) * ch;
        std::memcpy(slot, in + static_cast<size_t>(f) * ch, ch * sizeof(float));
        if (s.parity) {
            const float *centre = s.hist.data() + static_cast<size_t>((s.widx - 2 * n60::kHalfbandK) & (kHistSlots - 1)) * ch;
            for (uint32_t c = 0; c < ch; ++c) acc[c] = 0.5 * static_cast<double>(centre[c]);
            for (uint32_t i = 0; i < kHalfbandOdd; ++i) {
                const float *x = s.hist.data() + static_cast<size_t>((s.widx - (2 * i + 1)) & (kHistSlots - 1)) * ch;
                const double h = r->hodd[i];
                for (uint32_t c = 0; c < ch; ++c) acc[c] += h * static_cast<double>(x[c]);
            }
            float *o = out + static_cast<size_t>(produced) * ch;
            for (uint32_t c = 0; c < ch; ++c) o[c] = static_cast<float>(acc[c]);
            ++produced;
        }
        s.parity ^= 1u;
        ++s.widx;
    }
    return produced;
}

// One input frame to two output frames (x2 half-band interpolation, unit gain).
void interpolate(n60_clock_resampler *r, HalfbandStage &s, const float *in, float *out2) {
    const uint32_t ch = r->channels;
    float *slot = s.hist.data() + static_cast<size_t>(s.widx & (kInterpSlots - 1)) * ch;
    std::memcpy(slot, in, ch * sizeof(float));
    const float *centre = s.hist.data() + static_cast<size_t>((s.widx - n60::kHalfbandK) & (kInterpSlots - 1)) * ch;
    std::memcpy(out2, centre, ch * sizeof(float));
    double acc[N60_CLOCK_MAX_CHANNELS] = {};
    for (uint32_t i = 0; i < kHalfbandOdd; ++i) {
        const float *x = s.hist.data() + static_cast<size_t>((s.widx - i) & (kInterpSlots - 1)) * ch;
        const double h = 2.0 * r->hodd[i];
        for (uint32_t c = 0; c < ch; ++c) acc[c] += h * static_cast<double>(x[c]);
    }
    for (uint32_t c = 0; c < ch; ++c) out2[ch + c] = static_cast<float>(acc[c]);
    ++s.widx;
}

// Renders one lane frame at the current position; false when the ring does not yet hold the input it needs.
bool renderFrame(n60_clock_resampler *r, float *out, bool wantBypass, double ppm) {
    const uint32_t ch = r->channels;
    const uint64_t w = r->write.load(std::memory_order_acquire);
    const double mixTarget = wantBypass ? 1.0 : 0.0;
    if (r->mix == 0.0 && mixTarget == 1.0) r->posB = static_cast<int64_t>(std::llround(r->pos));
    if (r->mix == 1.0 && mixTarget == 0.0) r->pos = static_cast<double>(r->posB);
    constexpr double kMixStep = 1.0 / N60_CLOCK_FADE_FRAMES;
    double m = r->mix;
    if (m < mixTarget) m = std::min(mixTarget, m + kMixStep);
    else if (m > mixTarget) m = std::max(mixTarget, m - kMixStep);
    const bool needA = m < 1.0, needB = m > 0.0;
    int64_t centre = 0;
    if (needA) {
        centre = static_cast<int64_t>(std::floor(r->pos));
        if (centre < 0 || static_cast<uint64_t>(centre + static_cast<int64_t>(r->half)) >= w) return false;
    }
    if (needB && (r->posB < 0 || static_cast<uint64_t>(r->posB) >= w)) return false;
    r->mix = m;

    float a[N60_CLOCK_MAX_CHANNELS];
    float b[N60_CLOCK_MAX_CHANNELS];
    if (needA) {
        const double fracPos = (r->pos - static_cast<double>(centre)) * r->phases;
        uint32_t phase = static_cast<uint32_t>(fracPos);
        if (phase >= r->phases) phase = r->phases - 1;
        const float mixF = static_cast<float>(fracPos - phase);
        const float *row0 = r->table.data() + static_cast<size_t>(phase) * r->taps;
        const float *row1 = row0 + r->taps;
        double *sums = r->sums.data();
        for (uint32_t c = 0; c < ch; ++c) sums[c] = 0.0;
        const int64_t left = centre - (static_cast<int64_t>(r->half) - 1);
        for (uint32_t t = 0; t < r->taps; ++t) {
            const double coef = static_cast<double>(row0[t] + (row1[t] - row0[t]) * mixF);
            const float *x = r->ring.data() + (static_cast<size_t>(static_cast<uint64_t>(left + t) & r->mask)) * ch;
            for (uint32_t c = 0; c < ch; ++c) sums[c] += static_cast<double>(x[c]) * coef;
        }
        for (uint32_t c = 0; c < ch; ++c) a[c] = static_cast<float>(sums[c]);
    }
    if (needB) {
        const float *x = r->ring.data() + (static_cast<size_t>(static_cast<uint64_t>(r->posB) & r->mask)) * ch;
        std::memcpy(b, x, ch * sizeof(float));
    }
    if (needA && needB) {
        const float mf = static_cast<float>(m);
        for (uint32_t c = 0; c < ch; ++c) out[c] = (1.0f - mf) * a[c] + mf * b[c];
    } else if (needA) {
        std::memcpy(out, a, ch * sizeof(float));
    } else {
        std::memcpy(out, b, ch * sizeof(float));
    }

    int64_t oldest = INT64_MAX;
    if (needA) {
        r->pos += r->nominalStep * (1.0 + ppm * 1e-6);
        oldest = std::min(oldest, static_cast<int64_t>(std::floor(r->pos)));
    }
    if (needB) {
        ++r->posB;
        oldest = std::min(oldest, r->posB);
    }
    // Published once per block by publishProgress (E37 G3: no per-frame atomic stores).
    r->oldestPending = oldest;
    r->bypassPending = m == 1.0;
    return true;
}

// Consumer side: publishes the read position, the reclaim index and the bypass flag, once per pull.
void publishProgress(n60_clock_resampler *r) {
    if (r->oldestPending < 0) return;
    const int64_t oldest = r->oldestPending;
    r->readIndex.store(static_cast<uint64_t>(oldest), std::memory_order_relaxed);
    const int64_t rc = oldest - static_cast<int64_t>(r->half) - 2;
    r->reclaim.store(rc > 0 ? static_cast<uint64_t>(rc) : 0u, std::memory_order_release);
    r->bypassFlag.store(r->bypassPending ? 1u : 0u, std::memory_order_relaxed);
    r->oldestPending = -1;
}

void resetState(n60_clock_resampler *r) {
    std::memset(r->ring.data(), 0, r->ring.size() * sizeof(float));
    for (uint32_t s = 0; s < kMaxHalvings; ++s) {
        if (!r->dec[s].hist.empty()) std::memset(r->dec[s].hist.data(), 0, r->dec[s].hist.size() * sizeof(float));
        if (!r->itp[s].hist.empty()) std::memset(r->itp[s].hist.data(), 0, r->itp[s].hist.size() * sizeof(float));
        r->dec[s].widx = r->dec[s].parity = r->itp[s].widx = r->itp[s].parity = 0;
    }
    r->pendCount = r->pendPos = 0;
    r->write.store(0, std::memory_order_release);
    r->reclaim.store(0, std::memory_order_release);
    r->readIndex.store(0, std::memory_order_relaxed);
    r->pushed.store(0, std::memory_order_relaxed);
    r->dropped.store(0, std::memory_order_relaxed);
    r->overruns.store(0, std::memory_order_relaxed);
    r->produced.store(0, std::memory_order_relaxed);
    r->starved.store(0, std::memory_order_relaxed);
    r->underruns.store(0, std::memory_order_relaxed);
    r->primedFlag.store(0, std::memory_order_relaxed);
    r->bypassFlag.store(0, std::memory_order_relaxed);
    r->pulledFlag.store(0, std::memory_order_relaxed);
    r->recentreRequest.store(false, std::memory_order_relaxed);
    r->restartRequest.store(false, std::memory_order_relaxed);
    r->pos = 0.0;
    r->posB = 0;
    r->mix = 0.0;
    r->gain = 0.0;
    r->primed = false;
    r->recentrePending = false;
    r->bypassPending = false;
    r->oldestPending = -1;
    r->anchor = std::numeric_limits<double>::quiet_NaN();
}

}  // namespace

extern "C" {

void n60_clock_resampler_config_default(n60_clock_resampler_config *cfg, double inputRate, double outputRate,
                                        uint32_t channels) {
    if (cfg == nullptr) return;
    std::memset(cfg, 0, sizeof *cfg);
    cfg->structSize = sizeof *cfg;
    cfg->channels = channels;
    cfg->inputRate = inputRate;
    cfg->outputRate = outputRate;
    cfg->capacityFrames = 8192;
    cfg->targetFillFrames = 1024;
}

n60_clock_resampler *n60_clock_resampler_create(const n60_clock_resampler_config *cfgIn) {
    if (cfgIn == nullptr) return nullptr;
    n60_clock_resampler_config c = *cfgIn;
    const uint32_t taps = c.taps ? c.taps : N60_CLOCK_DEFAULT_TAPS;
    const uint32_t phases = c.phases ? c.phases : N60_CLOCK_DEFAULT_PHASES;
    if (!configValid(c, taps, phases)) return nullptr;
    auto *r = new (std::nothrow) n60_clock_resampler();
    if (r == nullptr) return nullptr;
    r->cfg = c;
    r->channels = c.channels;
    r->taps = taps;
    r->half = taps / 2;
    r->phases = phases;
    r->halvings = c.lowFrequencyHalvings;
    r->D = 1u << r->halvings;
    r->laneInRate = c.inputRate / r->D;
    r->laneOutRate = c.outputRate / r->D;
    r->nominalStep = c.inputRate / c.outputRate;
    r->bypassAllowed = r->halvings == 0 && std::fabs(r->nominalStep - 1.0) < 1e-9;
    r->target = c.targetFillFrames;
    const uint32_t cap = nextPow2(c.capacityFrames);
    r->mask = cap - 1;
    const size_t ch = c.channels;
    bool ok = r->ring.allocate(static_cast<size_t>(cap) * ch) && r->table.allocate(static_cast<size_t>(phases + 1) * taps) &&
              r->sums.allocate(ch) && r->hodd.allocate(kHalfbandOdd);
    if (ok && r->halvings > 0) {
        n60::halfbandOddTaps(r->hodd.data());
        for (uint32_t s = 0; s < r->halvings && ok; ++s) {
            ok = r->dec[s].hist.allocate(static_cast<size_t>(kHistSlots) * ch) &&
                 r->itp[s].hist.allocate(static_cast<size_t>(kInterpSlots) * ch);
        }
        ok = ok && r->scratchA.allocate(static_cast<size_t>(kChunk) * ch) && r->scratchB.allocate(static_cast<size_t>(kChunk) * ch) &&
             r->ipA.allocate(static_cast<size_t>(r->D) * ch) && r->ipB.allocate(static_cast<size_t>(r->D) * ch) &&
             r->pend.allocate(static_cast<size_t>(r->D) * ch);
    }
    if (!ok || !buildTable(r)) {
        delete r;
        return nullptr;
    }
    resetState(r);
    return r;
}

void n60_clock_resampler_destroy(n60_clock_resampler *r) { delete r; }

void n60_clock_resampler_reset(n60_clock_resampler *r) {
    if (r != nullptr) resetState(r);
}

N60_RT_NONBLOCKING_C uint32_t n60_clock_resampler_push(n60_clock_resampler *r, const float *input, uint32_t frames) {
    if (r == nullptr || input == nullptr || frames == 0) return 0;
    const uint32_t ch = r->channels;
    const uint32_t cap = r->mask + 1;
    uint64_t w = r->write.load(std::memory_order_relaxed);
    uint32_t acceptedTotal = 0, droppedTotal = 0;
    uint32_t done = 0;
    while (done < frames) {
        const uint32_t n = r->halvings ? std::min<uint32_t>(frames - done, kChunk) : frames - done;
        const float *src = input + static_cast<size_t>(done) * ch;
        uint32_t laneFrames = n;
        if (r->halvings) {
            const float *cur = src;
            float *bufs[2] = {r->scratchA.data(), r->scratchB.data()};
            for (uint32_t s = 0; s < r->halvings; ++s) {
                float *dst = bufs[s & 1u];
                laneFrames = decimate(r, r->dec[s], cur, laneFrames, dst);
                cur = dst;
            }
            src = cur;
        }
        const uint64_t rc = r->reclaim.load(std::memory_order_acquire);
        const uint64_t occupied = w >= rc ? w - rc : 0;
        const uint64_t room = occupied < cap ? cap - occupied : 0;
        const uint32_t accept = static_cast<uint32_t>(std::min<uint64_t>(laneFrames, room));
        for (uint32_t f = 0; f < accept; ++f) {
            std::memcpy(r->ring.data() + static_cast<size_t>((w + f) & r->mask) * ch, src + static_cast<size_t>(f) * ch,
                        ch * sizeof(float));
        }
        w += accept;
        r->write.store(w, std::memory_order_release);
        acceptedTotal += accept;
        droppedTotal += laneFrames - accept;
        done += n;
    }
    if (acceptedTotal) r->pushed.fetch_add(acceptedTotal, std::memory_order_relaxed);
    if (droppedTotal && r->pulledFlag.load(std::memory_order_relaxed) != 0u) {
        r->dropped.fetch_add(droppedTotal, std::memory_order_relaxed);
        r->overruns.fetch_add(1, std::memory_order_relaxed);
    }
    return acceptedTotal;
}

N60_RT_NONBLOCKING_C uint32_t n60_clock_resampler_pull(n60_clock_resampler *r, float *out, uint32_t frames, const n60_clock_control *ctl) {
    if (r == nullptr || out == nullptr || frames == 0) return 0;
    if (r->pulledFlag.load(std::memory_order_relaxed) == 0u) r->pulledFlag.store(1, std::memory_order_relaxed);
    const uint32_t ch = r->channels;
    double ppm = 0.0;
    bool wantBypass = false, wantMute = false;
    if (ctl != nullptr) {
        ppm = std::isfinite(ctl->ratioPpm) ? std::clamp(ctl->ratioPpm, -kMaxPpm, kMaxPpm) : 0.0;
        wantBypass = ctl->bypass != 0 && r->bypassAllowed;
        wantMute = ctl->mute != 0;
    }
    if (r->recentreRequest.exchange(false, std::memory_order_relaxed)) r->recentrePending = true;
    if (r->restartRequest.exchange(false, std::memory_order_relaxed)) {
        // The device restarted: its last output was silence, so drop to unprimed with zero gain (no fade-out).
        r->primed = false;
        r->primedFlag.store(0, std::memory_order_relaxed);
        r->recentrePending = false;
        r->gain = 0.0;
        r->mix = 0.0;
        r->pendCount = r->pendPos = 0;
    }
    constexpr double kGainStep = 1.0 / N60_CLOCK_FADE_FRAMES;
    uint32_t made = 0;
    uint32_t i = 0;
    float laneFrame[N60_CLOCK_MAX_CHANNELS];
    for (; i < frames; ++i) {
        float *frame = out + static_cast<size_t>(i) * ch;
        const double gainTarget = (wantMute || r->recentrePending) ? 0.0 : 1.0;
        if (r->recentrePending && r->gain <= 0.0) {
            r->primed = false;
            r->primedFlag.store(0, std::memory_order_relaxed);
            r->recentrePending = false;
            r->pendCount = r->pendPos = 0;
        }
        if (!r->primed) {
            const uint64_t w = r->write.load(std::memory_order_acquire);
            const uint64_t consumed = r->readIndex.load(std::memory_order_relaxed);
            bool prime = false;
            double start = 0.0;
            if (std::isfinite(r->anchor)) {
                // E37 S4a, anchored: the head goes where the host-time anchor puts it, once the ring holds the frames the
                // kernel needs there (older ones not yet reclaimed, newer ones already pushed); until then, silence.
                const double p = r->anchor + static_cast<double>(i) * r->nominalStep * (1.0 + ppm * 1e-6);
                const double held = static_cast<double>(r->reclaim.load(std::memory_order_relaxed)) + r->half + 1.0;
                const double ahead = static_cast<double>(w) - static_cast<double>(r->half) - 1.0;
                if (!r->recentrePending && p >= 0.0 && p >= held && p < ahead) {
                    prime = true;
                    start = p;
                }
            } else if (r->anchoredMode && !r->anchorFallback) {
                // Anchored mode with no anchor this pull (cold start, or a read that met the master mid-update): stay
                // silent rather than prime at a phase-dependent place.
            } else if (!r->recentrePending && w >= consumed + r->target) {
                prime = true;
                start = static_cast<double>(w - r->target);
            }
            if (prime) {
                const int64_t head = static_cast<int64_t>(std::floor(start));
                r->pos = start;
                r->posB = std::isfinite(r->anchor) ? static_cast<int64_t>(std::llround(start)) : head;
                r->mix = wantBypass ? 1.0 : 0.0;
                r->gain = 0.0;
                r->primed = true;
                r->primedFlag.store(1, std::memory_order_relaxed);
                r->readIndex.store(static_cast<uint64_t>(head), std::memory_order_relaxed);
                // Free the ring behind the new read position now (a stale reclaim made the producer count overruns while
                // unprimed), and clear the interpolator history so the old stream does not leak into the new one (E37 G3).
                {
                    const int64_t rc = head - static_cast<int64_t>(r->half) - 2;
                    r->reclaim.store(rc > 0 ? static_cast<uint64_t>(rc) : 0u, std::memory_order_release);
                }
                for (uint32_t s = 0; s < r->halvings; ++s) {
                    std::memset(r->itp[s].hist.data(), 0, r->itp[s].hist.size() * sizeof(float));
                    r->itp[s].widx = r->itp[s].parity = 0;
                }
            } else {
                std::memset(frame, 0, ch * sizeof(float));
                continue;
            }
        }
        if (r->halvings == 0) {
            if (!renderFrame(r, frame, wantBypass, ppm)) break;
        } else {
            if (r->pendPos >= r->pendCount) {
                if (!renderFrame(r, laneFrame, wantBypass, ppm)) break;
                // Cascade the lane frame up through the interpolators: 1, 2, 4 ... D frames.
                std::memcpy(r->ipA.data(), laneFrame, ch * sizeof(float));
                float *cur = r->ipA.data();
                uint32_t n = 1;
                for (uint32_t s = 0; s < r->halvings; ++s) {
                    float *nxt = (s + 1 == r->halvings) ? r->pend.data() : (cur == r->ipA.data() ? r->ipB.data() : r->ipA.data());
                    for (uint32_t k = 0; k < n; ++k)
                        interpolate(r, r->itp[s], cur + static_cast<size_t>(k) * ch, nxt + static_cast<size_t>(2 * k) * ch);
                    n *= 2;
                    cur = nxt;
                }
                r->pendCount = r->D;
                r->pendPos = 0;
            }
            std::memcpy(frame, r->pend.data() + static_cast<size_t>(r->pendPos) * ch, ch * sizeof(float));
            ++r->pendPos;
        }
        if (r->gain < gainTarget) r->gain = std::min(gainTarget, r->gain + kGainStep);
        else if (r->gain > gainTarget) r->gain = std::max(gainTarget, r->gain - kGainStep);
        if (r->gain != 1.0) {
            const float g = static_cast<float>(r->gain);
            for (uint32_t c = 0; c < ch; ++c) frame[c] *= g;
        }
        for (uint32_t c = 0; c < ch; ++c) {
            if (std::fabs(frame[c]) < 1e-30f) frame[c] = 0.0f;  // flush subnormal tails (E37 G3)
        }
        ++made;
    }
    if (i < frames) {
        // Ran dry after priming: silence for the rest, re-prime behind a fade-in.
        std::memset(out + static_cast<size_t>(i) * ch, 0, static_cast<size_t>(frames - i) * ch * sizeof(float));
        r->starved.fetch_add(frames - i, std::memory_order_relaxed);
        r->underruns.fetch_add(1, std::memory_order_relaxed);
        r->primed = false;
        r->primedFlag.store(0, std::memory_order_relaxed);
        r->gain = 0.0;
        r->pendCount = r->pendPos = 0;
    }
    publishProgress(r);
    if (made) r->produced.fetch_add(made, std::memory_order_relaxed);
    return made;
}

N60_RT_NONBLOCKING_C void n60_clock_resampler_recentre(n60_clock_resampler *r) {
    if (r != nullptr) r->recentreRequest.store(true, std::memory_order_relaxed);
}

N60_RT_NONBLOCKING_C void n60_clock_resampler_restart(n60_clock_resampler *r) {
    if (r != nullptr) r->restartRequest.store(true, std::memory_order_relaxed);
}

N60_RT_NONBLOCKING_C void n60_clock_resampler_status_get(const n60_clock_resampler *r, n60_clock_resampler_status *o) {
    if (o == nullptr) return;
    *o = n60_clock_resampler_status{};
    if (r == nullptr) return;
    const uint64_t w = r->write.load(std::memory_order_acquire);
    const uint64_t rd = r->readIndex.load(std::memory_order_relaxed);
    o->fillFrames = static_cast<uint32_t>(std::min<uint64_t>(w > rd ? w - rd : 0, UINT32_MAX));
    o->primed = r->primedFlag.load(std::memory_order_relaxed);
    o->bypassActive = r->bypassFlag.load(std::memory_order_relaxed);
    o->pushedFrames = r->pushed.load(std::memory_order_relaxed);
    o->producedFrames = r->produced.load(std::memory_order_relaxed);
    o->overruns = r->overruns.load(std::memory_order_relaxed);
    o->droppedFrames = r->dropped.load(std::memory_order_relaxed);
    o->underruns = r->underruns.load(std::memory_order_relaxed);
    o->starvedFrames = r->starved.load(std::memory_order_relaxed);
}

double n60_clock_resampler_latency_frames(const n60_clock_resampler *r) {
    if (r == nullptr) return 0.0;
    // Kernel half-width in input frames, plus the 36-sample half-band delays of both sides (36 (2^n - 1) each).
    double lat = static_cast<double>(r->half) * r->D;
    lat += 2.0 * 2.0 * n60::kHalfbandK * static_cast<double>(r->D - 1u);
    return lat;
}

}  // extern "C"

namespace n60::clockinternal {

uint64_t resamplerWriteIndex(const n60_clock_resampler *r) N60_RT_NONBLOCKING { return r ? r->write.load(std::memory_order_relaxed) : 0u; }

void resamplerSetAnchoredMode(n60_clock_resampler *r, bool anchored) {
    if (r != nullptr) r->anchoredMode = anchored;
}

void resamplerSetAnchor(n60_clock_resampler *r, double lanePosition, bool allowFallback) N60_RT_NONBLOCKING {
    if (r == nullptr) return;
    r->anchor = lanePosition;
    r->anchorFallback = allowFallback;
}

bool resamplerPrimed(const n60_clock_resampler *r) N60_RT_NONBLOCKING { return r != nullptr && r->primed; }

void resamplerRearmStartupGate(n60_clock_resampler *r) {
    if (r != nullptr) r->pulledFlag.store(0, std::memory_order_relaxed);
}

double resamplerReadPosition(const n60_clock_resampler *r) N60_RT_NONBLOCKING {
    if (r == nullptr) return 0.0;
    return r->mix >= 1.0 ? static_cast<double>(r->posB) : r->pos;
}

}  // namespace n60::clockinternal
