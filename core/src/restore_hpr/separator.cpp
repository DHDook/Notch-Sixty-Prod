// E38 S17: the HPR separator. See separator.hpp for the method and the realtime documentation.
#include "separator.hpp"

#include <cmath>

#include "../fft.hpp"
#include "../median.hpp"
#include "../stft/stft.hpp"

namespace n60::restore_hpr {

namespace {

uint32_t roundUp4(uint32_t v) { return (v + 3u) & ~3u; }

float sane(float x) { return (x > -1e6f && x < 1e6f) ? x : 0.0f; }

// Swaps n values through a ring: out[i] receives the oldest value (written n... `size` samples ago), the ring takes in[i].
// Returns the new position. `out` may be null (the delayed samples are dropped).
uint32_t delayBlock(float *ring, uint32_t size, uint32_t pos, const float *in, float *out, uint32_t n) N60_RT_NONBLOCKING {
    while (n > 0) {
        uint32_t seg = size - pos;
        if (seg > n) seg = n;
        float *r = ring + pos;
        if (out != nullptr) {
            for (uint32_t i = 0; i < seg; ++i) {
                const float t = in[i];
                out[i] = r[i];
                r[i] = t;
            }
            out += seg;
        } else {
            for (uint32_t i = 0; i < seg; ++i) r[i] = in[i];
        }
        in += seg;
        n -= seg;
        pos += seg;
        if (pos == size) pos = 0;
    }
    return pos;
}

// Soft mask a^2 / (a^2 + (beta b)^2); 0 when both are 0 (no evidence).
inline float softMask(float a, float b, float beta) N60_RT_NONBLOCKING {
    const float num = a * a;
    const float den = num + (beta * b) * (beta * b);
    return den > 0.0f ? num / den : 0.0f;
}

// Modelled cost of one real FFT of n points (floating-point operations).
uint64_t fftCost(uint32_t n) {
    uint32_t lg = 0;
    while ((1u << lg) < n) ++lg;
    return static_cast<uint64_t>(5) * n * lg / 2;
}

uint32_t widthFor(double sampleRate, uint32_t n, double spanHz) {
    const double binHz = sampleRate / n;
    uint32_t half = static_cast<uint32_t>(std::floor(0.5 * spanHz / binHz + 0.5));
    if (half < 1) half = 1;
    return 2 * half + 1;
}

}  // namespace

uint32_t Separator::frameLengthA(double sampleRate) N60_RT_NONBLOCKING {
    if (!(sampleRate >= 8000.0 && sampleRate <= 768000.0)) return 0;
    // 4096 * 2^round(log2(rate / 48 kHz)), clamped to 512..32768: the octave whose geometric centre band holds the rate.
    // Plain arithmetic (no libm) so the latency query is realtime-safe.
    const double ratio = sampleRate / 48000.0;
    uint32_t n = 512;
    double edge = 0.125 * 1.4142135623730951;
    while (n < 32768 && ratio >= edge) {
        n <<= 1;
        edge *= 2.0;
    }
    return n;
}

uint32_t Separator::latencyFor(double sampleRate) N60_RT_NONBLOCKING {
    const uint32_t n1 = frameLengthA(sampleRate);
    if (n1 == 0) return 0;
    const uint32_t n2 = n1 / kSlotsPerHop;
    return n1 + n1 / 4 + n2 + 2 * (n2 / 4);
}

uint32_t Separator::verticalWidthA(double sampleRate) N60_RT_NONBLOCKING {
    const uint32_t n1 = frameLengthA(sampleRate);
    return n1 == 0 ? 0 : widthFor(sampleRate, n1, kSpanAHz);
}

uint32_t Separator::verticalWidthB(double sampleRate) N60_RT_NONBLOCKING {
    const uint32_t n1 = frameLengthA(sampleRate);
    return n1 == 0 ? 0 : widthFor(sampleRate, n1 / kSlotsPerHop, kSpanBHz);
}

namespace {
struct Sizes {
    uint32_t n1, n2, hop1, hop2, binsA, binsB, ringA, delayD, latency, active, excluded;
    size_t total;
};

bool sizesFor(const Config &cfg, Sizes &z) {
    if (cfg.lanes < 1 || cfg.lanes > kMaxLanes || cfg.excludedLane > cfg.lanes) return false;
    z.n1 = Separator::frameLengthA(cfg.sampleRate);
    if (z.n1 == 0) return false;
    z.n2 = z.n1 / kSlotsPerHop;
    z.hop1 = z.n1 / 4;
    z.hop2 = z.n2 / 4;
    z.binsA = z.n1 / 2 + 1;
    z.binsB = z.n2 / 2 + 1;
    z.ringA = z.n1 + z.hop1;
    z.delayD = z.n2 + 2 * z.hop2;
    z.latency = z.ringA + z.delayD;
    z.excluded = cfg.excludedLane;
    z.active = cfg.lanes - (cfg.excludedLane != 0 ? 1u : 0u);
    if (z.active == 0) return false;  // nothing to separate: every lane would be the delayed LFE lane
    const uint32_t halfA = (Separator::verticalWidthA(cfg.sampleRate) - 1) / 2;
    const uint32_t halfB = (Separator::verticalWidthB(cfg.sampleRate) - 1) / 2;
    size_t f = 0;
    f += roundUp4(static_cast<uint32_t>((fft::realPlanBytes(z.n1) + 3) / 4));
    f += roundUp4(static_cast<uint32_t>((fft::realPlanBytes(z.n2) + 3) / 4));
    f += 2 * roundUp4(z.n1) + 2 * roundUp4(z.n2);                     // windows
    f += 2 * roundUp4(z.binsA) + 2 * roundUp4(z.binsB);               // group max and vertical median scratch
    f += roundUp4(2 * halfA + 1) + roundUp4(2 * halfB + 1);           // sorted windows
    f += 4 * roundUp4(z.hop2);                                        // chunk scratch
    f += 2 * roundUp4(z.binsB);                                       // remix gain and percussive power
    size_t perActive = 0;
    perActive += roundUp4(z.ringA) + roundUp4(z.n1 + 2) + 2 * roundUp4(z.n1);
    perActive += roundUp4(kHistoryA * z.binsA) + roundUp4(z.binsA);
    perActive += 3 * roundUp4(z.delayD);
    perActive += 3 * roundUp4(z.n2 + 2) + roundUp4(z.n2 + 2) + 2 * roundUp4(z.n2);
    perActive += roundUp4(kHistoryB * z.binsB) + roundUp4(z.binsB);
    perActive += roundUp4(z.n2 + 2) + 2 * roundUp4(z.n2);             // remix spectrum, accumulator and queue
    f += perActive * z.active;
    if (z.excluded != 0) f += roundUp4(z.latency);
    z.total = f + 64;
    return true;
}
}  // namespace

size_t Separator::arenaFloats(const Config &cfg) {
    Sizes z;
    return sizesFor(cfg, z) ? z.total : 0;
}

bool Separator::init(const Config &cfg, float *arena, size_t floats) {
    n1_ = 0;
    Sizes z;
    if (arena == nullptr || (reinterpret_cast<uintptr_t>(arena) & 15u) != 0 || !sizesFor(cfg, z) || floats < z.total) return false;
    size_t off = 0;
    auto take = [&](size_t count) {
        float *p = arena + off;
        off += roundUp4(static_cast<uint32_t>(count));
        return p;
    };
    planA_ = take((fft::realPlanBytes(z.n1) + 3) / 4);
    planB_ = take((fft::realPlanBytes(z.n2) + 3) / 4);
    if (!fft::realPlanInit(planA_, z.n1) || !fft::realPlanInit(planB_, z.n2)) return false;
    wnd1_ = take(z.n1);
    syn1_ = take(z.n1);
    wnd2_ = take(z.n2);
    syn2_ = take(z.n2);
    gmaxA_ = take(z.binsA);
    pA_ = take(z.binsA);
    gmaxB_ = take(z.binsB);
    pB_ = take(z.binsB);
    halfA_ = (verticalWidthA(cfg.sampleRate) - 1) / 2;
    halfB_ = (verticalWidthB(cfg.sampleRate) - 1) / 2;
    winA_ = take(2 * halfA_ + 1);
    winB_ = take(2 * halfB_ + 1);
    s1_ = take(z.hop2);
    s2_ = take(z.hop2);
    s3_ = take(z.hop2);
    s4_ = take(z.hop2);
    const size_t stateStart = off;
    stateBase_ = arena + off;
    gm1_ = take(z.binsB);
    percPow_ = take(z.binsB);
    activeCount_ = 0;
    for (uint32_t c = 0; c < cfg.lanes; ++c) {
        Lane &l = lane_[c];
        l = Lane();
        if (cfg.excludedLane == c + 1) {
            l.exRing = take(z.latency);
            continue;
        }
        l.active = true;
        active_[activeCount_++] = c;
        l.inRing = take(z.ringA);
        l.spec = take(z.n1 + 2);
        l.ola = take(z.n1);
        l.fifo = take(z.n1);
        l.hist = take(kHistoryA * z.binsA);
        l.hmed = take(z.binsA);
        l.xAd = take(z.delayD);
        l.hAd = take(z.delayD);
        l.rest = take(z.delayD);
        l.specB = take(3 * (z.n2 + 2));
        l.outB = take(z.n2 + 2);
        l.olaB = take(z.n2);
        l.fifoB = take(z.n2);
        l.histB = take(kHistoryB * z.binsB);
        l.hmedB = take(z.binsB);
        l.outE = take(z.n2 + 2);
        l.olaE = take(z.n2);
        l.fifoE = take(z.n2);
    }
    stateFloats_ = off - stateStart;
    n1_ = z.n1;
    n2_ = z.n2;
    hop1_ = z.hop1;
    hop2_ = z.hop2;
    binsA_ = z.binsA;
    binsB_ = z.binsB;
    ringA_ = z.ringA;
    delayD_ = z.delayD;
    latency_ = z.latency;
    lanes_ = cfg.lanes;
    jobs_ = 2 * activeCount_ + kMagSlices + kMaskSlices;
    stft::windows(n1_, wnd1_, syn1_);
    stft::windows(n2_, wnd2_, syn2_);
    link_.store(1.0f, std::memory_order_relaxed);
    reset();
    return true;
}

void Separator::reset() N60_RT_NONBLOCKING {
    link_.store(1.0f, std::memory_order_relaxed);
    if (n1_ == 0) return;
    auto zero = [](float *p, size_t n) {
        for (size_t i = 0; i < n; ++i) p[i] = 0.0f;
    };
    zero(gm1_, binsB_);
    zero(percPow_, binsB_);
    holdE_ = 0;
    workLast_ = workCall_ = 0;
    energy_[0] = energy_[1] = energy_[2] = 0.0;
    for (uint32_t c = 0; c < lanes_; ++c) {
        Lane &l = lane_[c];
        if (!l.active) {
            zero(l.exRing, latency_);
            continue;
        }
        zero(l.inRing, ringA_);
        zero(l.spec, n1_ + 2);
        zero(l.ola, n1_);
        zero(l.fifo, n1_);
        zero(l.hist, static_cast<size_t>(kHistoryA) * binsA_);
        zero(l.hmed, binsA_);
        zero(l.xAd, delayD_);
        zero(l.hAd, delayD_);
        zero(l.rest, delayD_);
        zero(l.specB, 3 * (n2_ + 2));
        zero(l.outB, n2_ + 2);
        zero(l.olaB, n2_);
        zero(l.fifoB, n2_);
        zero(l.histB, static_cast<size_t>(kHistoryB) * binsB_);
        zero(l.hmedB, binsB_);
        zero(l.outE, n2_ + 2);
        zero(l.olaE, n2_);
        zero(l.fifoE, n2_);
    }
    slotPos_ = slot_ = posR_ = posD_ = posEx_ = 0;
    readA_ = 0;
    writeA_ = hop1_;  // one hop primed with zeros: the first frame (at t = hop) queues its first hop at t + hop
    readB_ = 0;
    writeB_ = hop2_;
    frameStartA_ = nextJob_ = jobsLast_ = 0;
    curA_ = curB5_ = curB3_ = 0;
    frameActive_ = false;
    linkA_ = link_.load(std::memory_order_relaxed);
    sharedA_ = linkA_ >= 1.0f;
}

void Separator::setLink(float link) N60_RT_NONBLOCKING {
    link_.store((link >= 0.0f && link <= 1.0f) ? link : (link > 1.0f ? 1.0f : 0.0f), std::memory_order_relaxed);
}

// ---------------------------------------------------------------------------------------------------------------------
// Stage A: one frame per hop, a job list spread over the next hop.

void Separator::startFrameA() N60_RT_NONBLOCKING {
    frameStartA_ = (posR_ + hop1_) % ringA_;  // the latest N1 samples of a ring of N1 + hop
    linkA_ = link_.load(std::memory_order_relaxed);
    sharedA_ = linkA_ >= 1.0f;
    curA_ = curA_ + 1 == kHistoryA ? 0 : curA_ + 1;
    nextJob_ = 0;
    frameActive_ = true;
}

void Separator::finishFrameA() N60_RT_NONBLOCKING {
    const uint32_t mask = n1_ - 1;
    for (uint32_t a = 0; a < activeCount_; ++a) {
        Lane &l = lane_[active_[a]];
        stft::popHop(l.ola, n1_, hop1_, l.fifo, mask, writeA_);
    }
    writeA_ += hop1_;
    frameActive_ = false;
}

void Separator::runJob(uint32_t job) N60_RT_NONBLOCKING {
    const uint32_t g = activeCount_;
    if (job < g) {
        Lane &l = lane_[active_[job]];
        stft::analyse(l.inRing, ringA_, frameStartA_, wnd1_, n1_, l.spec);
        fft::forwardReal(planA_, l.spec);
        workCall_ += fftCost(n1_) + 2ull * n1_;
    } else if (job < g + kMagSlices) {
        magSlice(job - g);
    } else if (job < g + kMagSlices + kMaskSlices) {
        maskSlice(job - g - kMagSlices);
    } else {
        Lane &l = lane_[active_[job - g - kMagSlices - kMaskSlices]];
        l.spec[1] = 0.0f;  // DC and Nyquist are real
        l.spec[2 * (binsA_ - 1) + 1] = 0.0f;
        fft::inverseReal(planA_, l.spec);
        stft::overlapAdd(l.ola, l.spec, syn1_, n1_);
        workCall_ += fftCost(n1_) + 2ull * n1_;
    }
}

// Magnitude of every lane, blended with the group maximum, into the history slot of this frame; then the horizontal median.
void Separator::magSlice(uint32_t slice) N60_RT_NONBLOCKING {
    const uint32_t k0 = static_cast<uint32_t>(static_cast<uint64_t>(binsA_) * slice / kMagSlices);
    const uint32_t k1 = static_cast<uint32_t>(static_cast<uint64_t>(binsA_) * (slice + 1) / kMagSlices);
    for (uint32_t k = k0; k < k1; ++k) gmaxA_[k] = 0.0f;
    for (uint32_t a = 0; a < activeCount_; ++a) {
        Lane &l = lane_[active_[a]];
        float *m = l.hist + static_cast<size_t>(curA_) * binsA_;
        for (uint32_t k = k0; k < k1; ++k) {
            const float re = l.spec[2 * k], im = l.spec[2 * k + 1];
            const float mag = std::sqrt(re * re + im * im);
            m[k] = mag;
            gmaxA_[k] = mag > gmaxA_[k] ? mag : gmaxA_[k];
        }
    }
    const float keep = 1.0f - linkA_;
    for (uint32_t a = 0; a < activeCount_; ++a) {
        Lane &l = lane_[active_[a]];
        float *m = l.hist + static_cast<size_t>(curA_) * binsA_;
        for (uint32_t k = k0; k < k1; ++k) m[k] = linkA_ * gmaxA_[k] + keep * m[k];
    }
    const uint32_t lanesToDo = sharedA_ ? 1u : activeCount_;
    workCall_ += static_cast<uint64_t>(k1 - k0) * (10ull * activeCount_ + 30ull * lanesToDo);
    for (uint32_t a = 0; a < lanesToDo; ++a) {
        Lane &l = lane_[active_[a]];
        for (uint32_t k = k0; k < k1; ++k) {
            float v[kHistoryA];
            for (uint32_t i = 0; i < kHistoryA; ++i) v[i] = l.hist[static_cast<size_t>(i) * binsA_ + k];
            l.hmed[k] = medianFixed<kHistoryA>(v);
        }
    }
}

// Vertical median of this frame's magnitude, the soft mask and its application to the spectrum.
void Separator::maskSlice(uint32_t slice) N60_RT_NONBLOCKING {
    const uint32_t k0 = static_cast<uint32_t>(static_cast<uint64_t>(binsA_) * slice / kMaskSlices);
    const uint32_t k1 = static_cast<uint32_t>(static_cast<uint64_t>(binsA_) * (slice + 1) / kMaskSlices);
    const uint32_t lanesToDo = sharedA_ ? 1u : activeCount_;
    workCall_ += static_cast<uint64_t>(k1 - k0) * (60ull * lanesToDo + 6ull * activeCount_);
    for (uint32_t a = 0; a < lanesToDo; ++a) {
        Lane &src = lane_[active_[a]];
        slidingMedian(src.hist + static_cast<size_t>(curA_) * binsA_, binsA_, halfA_, k0, k1, pA_, winA_);
        for (uint32_t k = k0; k < k1; ++k) {
            const float mask = softMask(src.hmed[k], pA_[k], kBetaA);
            if (sharedA_) {
                for (uint32_t b = 0; b < activeCount_; ++b) {
                    float *x = lane_[active_[b]].spec;
                    x[2 * k] *= mask;
                    x[2 * k + 1] *= mask;
                }
            } else {
                src.spec[2 * k] *= mask;
                src.spec[2 * k + 1] *= mask;
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Stage B: one frame per hop of N2 / 4, on the rest; the mask applies to the frame two hops back (the median's future).

void Separator::stepB() N60_RT_NONBLOCKING {
    const uint32_t mask = n2_ - 1;
    const uint32_t start = (posD_ + 2 * hop2_) % delayD_;  // the latest N2 samples of a ring of N2 + 2 hops
    curB5_ = curB5_ + 1 == kHistoryB ? 0 : curB5_ + 1;
    curB3_ = curB3_ + 1 == 3 ? 0 : curB3_ + 1;
    const uint32_t centre5 = (curB5_ + kHistoryB - 2) % kHistoryB;
    const uint32_t centre3 = (curB3_ + 1) % 3;
    const uint32_t stride = n2_ + 2;
    for (uint32_t k = 0; k < binsB_; ++k) gmaxB_[k] = 0.0f;
    workCall_ += activeCount_ * (fftCost(n2_) + 8ull * binsB_);
    for (uint32_t a = 0; a < activeCount_; ++a) {
        Lane &l = lane_[active_[a]];
        float *spec = l.specB + static_cast<size_t>(curB3_) * stride;
        stft::analyse(l.rest, delayD_, start, wnd2_, n2_, spec);
        fft::forwardReal(planB_, spec);
        float *m = l.histB + static_cast<size_t>(curB5_) * binsB_;
        for (uint32_t k = 0; k < binsB_; ++k) {
            const float mag = std::sqrt(spec[2 * k] * spec[2 * k] + spec[2 * k + 1] * spec[2 * k + 1]);
            m[k] = mag;
            gmaxB_[k] = mag > gmaxB_[k] ? mag : gmaxB_[k];
        }
    }
    const float link = link_.load(std::memory_order_relaxed), keep = 1.0f - link;
    const bool shared = link >= 1.0f;
    for (uint32_t a = 0; a < activeCount_; ++a) {
        Lane &l = lane_[active_[a]];
        float *m = l.histB + static_cast<size_t>(curB5_) * binsB_;
        for (uint32_t k = 0; k < binsB_; ++k) m[k] = link * gmaxB_[k] + keep * m[k];
    }
    const uint32_t lanesToDo = shared ? 1u : activeCount_;
    workCall_ += static_cast<uint64_t>(lanesToDo) * binsB_ * 90ull + static_cast<uint64_t>(activeCount_) * binsB_ * 6ull;
    for (uint32_t a = 0; a < lanesToDo; ++a) {
        Lane &src = lane_[active_[a]];
        for (uint32_t k = 0; k < binsB_; ++k) {
            float v[kHistoryB];
            for (uint32_t i = 0; i < kHistoryB; ++i) v[i] = src.histB[static_cast<size_t>(i) * binsB_ + k];
            src.hmedB[k] = medianFixed<kHistoryB>(v);
        }
        slidingMedian(src.histB + static_cast<size_t>(centre5) * binsB_, binsB_, halfB_, 0, binsB_, pB_, winB_);
        for (uint32_t b = shared ? 0u : a; b < (shared ? activeCount_ : a + 1); ++b) {
            Lane &l = lane_[active_[b]];
            const float *x = l.specB + static_cast<size_t>(centre3) * stride;
            for (uint32_t k = 0; k < binsB_; ++k) {
                const float mk = softMask(pB_[k], src.hmedB[k], kBetaB);
                l.outB[2 * k] = mk * x[2 * k];
                l.outB[2 * k + 1] = mk * x[2 * k + 1];
            }
        }
    }
    // Remix (E38 S18): e = ISTFT(gm1 . M_P R), skipped while gm1 is all zero (and its accumulator has flushed).
    bool anyRemix = false;
    for (uint32_t k = 0; k < binsB_; ++k) anyRemix = anyRemix || gm1_[k] != 0.0f;
    if (anyRemix) holdE_ = 4;
    const bool runE = anyRemix || holdE_ > 0;
    if (!anyRemix && holdE_ > 0) --holdE_;
    for (uint32_t k = 0; k < binsB_; ++k) percPow_[k] = 0.0f;
    const float invLanes = 1.0f / static_cast<float>(activeCount_);
    workCall_ += activeCount_ * ((runE ? 2 : 1) * fftCost(n2_) + 8ull * binsB_);
    for (uint32_t a = 0; a < activeCount_; ++a) {
        Lane &l = lane_[active_[a]];
        l.outB[1] = 0.0f;
        l.outB[2 * (binsB_ - 1) + 1] = 0.0f;
        for (uint32_t k = 0; k < binsB_; ++k) percPow_[k] += (l.outB[2 * k] * l.outB[2 * k] + l.outB[2 * k + 1] * l.outB[2 * k + 1]) * invLanes;
        if (runE) {
            for (uint32_t k = 0; k < binsB_; ++k) {
                l.outE[2 * k] = gm1_[k] * l.outB[2 * k];
                l.outE[2 * k + 1] = gm1_[k] * l.outB[2 * k + 1];
            }
            l.outE[1] = 0.0f;
            l.outE[2 * (binsB_ - 1) + 1] = 0.0f;
            fft::inverseReal(planB_, l.outE);
            stft::overlapAdd(l.olaE, l.outE, syn2_, n2_);
            stft::popHop(l.olaE, n2_, hop2_, l.fifoE, mask, writeB_);
        } else {
            for (uint32_t i = 0; i < hop2_; ++i) l.fifoE[(writeB_ + i) & mask] = 0.0f;
        }
        fft::inverseReal(planB_, l.outB);
        stft::overlapAdd(l.olaB, l.outB, syn2_, n2_);
        stft::popHop(l.olaB, n2_, hop2_, l.fifoB, mask, writeB_);
    }
    writeB_ += hop2_;
}

// ---------------------------------------------------------------------------------------------------------------------

void Separator::process(const float *const *in, float *const *xd, float *const *h, float *const *p, float *const *r,
                        uint32_t frames, float *const *e) N60_RT_NONBLOCKING {
    if (n1_ == 0) return;
    const uint32_t maskA = n1_ - 1, maskB = n2_ - 1;
    uint32_t done = 0;
    jobsLast_ = 0;
    workCall_ = 0;
    while (done < frames) {
        uint32_t chunk = frames - done;
        if (chunk > hop2_ - slotPos_) chunk = hop2_ - slotPos_;
        const uint32_t posR = posR_, posD = posD_, posEx = posEx_;
        uint32_t nextR = posR, nextD = posD, nextEx = posEx;
        for (uint32_t c = 0; c < lanes_; ++c) {
            Lane &l = lane_[c];
            float *xdOut = xd != nullptr && xd[c] != nullptr ? xd[c] + done : nullptr;
            float *hOut = h != nullptr && h[c] != nullptr ? h[c] + done : nullptr;
            float *pOut = p != nullptr && p[c] != nullptr ? p[c] + done : nullptr;
            float *rOut = r != nullptr && r[c] != nullptr ? r[c] + done : nullptr;
            float *eOut = e != nullptr && e[c] != nullptr ? e[c] + done : nullptr;
            for (uint32_t i = 0; i < chunk; ++i) s1_[i] = sane(in[c][done + i]);
            if (!l.active) {
                // Excluded lane: the input delayed by the full latency; no split.
                nextEx = delayBlock(l.exRing, latency_, posEx, s1_, xdOut, chunk);
                for (uint32_t i = 0; i < chunk; ++i) {
                    if (hOut) hOut[i] = 0.0f;
                    if (pOut) pOut[i] = 0.0f;
                    if (rOut) rOut[i] = 0.0f;
                    if (eOut) eOut[i] = 0.0f;
                }
                continue;
            }
            nextR = delayBlock(l.inRing, ringA_, posR, s1_, s2_, chunk);  // s2 = x_A
            for (uint32_t i = 0; i < chunk; ++i) s3_[i] = l.fifo[(readA_ + i) & maskA];  // h_A
            nextD = delayBlock(l.xAd, delayD_, posD, s2_, xdOut != nullptr ? xdOut : s4_, chunk);
            delayBlock(l.hAd, delayD_, posD, s3_, hOut != nullptr ? hOut : s4_, chunk);
            for (uint32_t i = 0; i < chunk; ++i) s1_[i] = s2_[i] - s3_[i];  // rest = x_A - h_A
            delayBlock(l.rest, delayD_, posD, s1_, s4_, chunk);              // s4 = rest_B
            for (uint32_t i = 0; i < chunk; ++i) s1_[i] = l.fifoB[(readB_ + i) & maskB];  // p
            if (pOut != nullptr)
                for (uint32_t i = 0; i < chunk; ++i) pOut[i] = s1_[i];
            if (rOut != nullptr)
                for (uint32_t i = 0; i < chunk; ++i) rOut[i] = s4_[i] - s1_[i];
            if (eOut != nullptr)
                for (uint32_t i = 0; i < chunk; ++i) eOut[i] = l.fifoE[(readB_ + i) & maskB];
            {
                double eh = 0.0, ep = 0.0, er = 0.0;
                for (uint32_t i = 0; i < chunk; ++i) {
                    const double hv = s3_[i], pv = s1_[i], rv = s4_[i] - s1_[i];
                    eh += hv * hv;
                    ep += pv * pv;
                    er += rv * rv;
                }
                energy_[0] += eh;
                energy_[1] += ep;
                energy_[2] += er;
            }
        }
        posR_ = nextR;
        posD_ = nextD;
        posEx_ = nextEx;
        readA_ += chunk;
        readB_ += chunk;
        slotPos_ += chunk;
        done += chunk;
        if (slotPos_ == hop2_) {
            slotPos_ = 0;
            stepB();
            if (++slot_ == kSlotsPerHop) {
                slot_ = 0;
                finishFrameA();
                startFrameA();
            }
            while (frameActive_ && nextJob_ < jobs_ && jobSlot(nextJob_, jobs_) <= slot_) {
                runJob(nextJob_++);
                ++jobsLast_;
            }
        }
    }
    workLast_ = workCall_ + static_cast<uint64_t>(frames) * lanes_ * 8ull;
}

bool Separator::copyStateFrom(const Separator &o) N60_RT_NONBLOCKING {
    if (n1_ == 0 || o.n1_ != n1_ || o.lanes_ != lanes_ || o.activeCount_ != activeCount_ || o.stateFloats_ != stateFloats_ ||
        o.latency_ != latency_)
        return false;
    for (size_t i = 0; i < stateFloats_; ++i) stateBase_[i] = o.stateBase_[i];
    slotPos_ = o.slotPos_;
    slot_ = o.slot_;
    posR_ = o.posR_;
    posD_ = o.posD_;
    posEx_ = o.posEx_;
    readA_ = o.readA_;
    writeA_ = o.writeA_;
    readB_ = o.readB_;
    writeB_ = o.writeB_;
    frameStartA_ = o.frameStartA_;
    nextJob_ = o.nextJob_;
    jobsLast_ = o.jobsLast_;
    curA_ = o.curA_;
    curB5_ = o.curB5_;
    curB3_ = o.curB3_;
    holdE_ = o.holdE_;
    frameActive_ = o.frameActive_;
    linkA_ = o.linkA_;
    sharedA_ = o.sharedA_;
    for (int i = 0; i < 3; ++i) energy_[i] = o.energy_[i];
    link_.store(o.link_.load(std::memory_order_relaxed), std::memory_order_relaxed);
    return true;
}

}  // namespace n60::restore_hpr
