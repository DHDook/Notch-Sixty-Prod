// E35 S2 (graph ABI v58): the CROSSTALK stage. See stage.hpp for the contract and the realtime documentation.
//
// Derivation: uniformly partitioned overlap-save convolution (Stockham 1966; the same scheme as the graph's FIR stage). The
// input of each lane is cut into partitions of B = 256 frames; each step transforms the last two partitions (512 points,
// real FFT) and keeps the spectrum in a ring of P = ceil(T / B) slots. Filter f is cut into P partitions, each zero-padded to
// 512 points and transformed once at build. Output lane o of a step is the inverse transform of
//   sum over q < P of H(o, A)[q] X_A[now - q] + H(o, B)[q] X_B[now - q],
// whose last B samples are the linear convolution for the newest partition; they are played during the next partition, so
// the stage adds B frames to the filters' own modelling delay m.
#include "stage.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <new>

#include "../fft.hpp"
#include "../simd/simd.hpp"
#include "../platform/rt_libc.hpp"

namespace n60::xtc {
namespace {

constexpr uint32_t kPart = N60_FIR_PARTITION_FRAMES;  // 256
constexpr uint32_t kFft = 2 * kPart;                  // 512
constexpr uint32_t kBins = kPart + 1;                 // 257 complex bins of a real 512-point transform
constexpr uint32_t kStride = 2 * kBins + 2;           // floats per spectrum slot (514 used, padded to a multiple of 4)
constexpr uint32_t kMaxTaps = N60_FIR_MAX_TAPS;       // 32768
constexpr float kMaxHeadroomDb = 60.0f;

size_t up(size_t v) { return (v + 63) & ~size_t(63); }
bool isInt(float v) { return std::isfinite(v) && v == std::floor(v); }

struct Shared {
    uint32_t taps, parts, delay, dryLen;  // dryLen = kPart + delay (the stage latency)
    uint32_t fill;                        // frames of the current partition already taken (0..kPart-1)
    uint32_t head;                        // ring slot the next input spectrum goes to
    uint32_t valid;                       // spectra written since the last reset (capped at parts)
    uint32_t epoch;                       // SnapHeader::historyEpoch the history belongs to
    uint32_t dryPos;                      // next dry ring slot (both lanes)
    uint32_t dryFilled;                   // dry samples written since the last reset (capped at dryLen)
    uint32_t rampLeft;
    float seen;                           // last strength target seen
    float cur, target, step;              // strength ramp
};

struct Layout {
    size_t plan, spectra, ring, in, out, acc, work, dry, total;
};

Layout layoutOf(uint32_t parts, uint32_t dryLen) {
    Layout L;
    size_t off = up(sizeof(Shared));
    L.plan = off;
    off += up(fft::realPlanBytes(kFft));
    L.spectra = off;  // 4 filters x parts slots
    off += up(sizeof(float) * kStride * 4 * size_t(parts));
    L.ring = off;  // 2 inputs x parts slots
    off += up(sizeof(float) * kStride * 2 * size_t(parts));
    L.in = off;  // 2 x kFft: the previous and the current partition of each input
    off += up(sizeof(float) * 2 * kFft);
    L.out = off;  // 2 x kPart: the output partition being played
    off += up(sizeof(float) * 2 * kPart);
    L.acc = off;  // 2 x kStride: one accumulator per output
    off += up(sizeof(float) * 2 * kStride);
    L.work = off;
    off += up(sizeof(float) * kStride);
    L.dry = off;  // 2 x dryLen
    off += up(sizeof(float) * 2 * size_t(dryLen));
    L.total = off;
    return L;
}

uint32_t partsOf(uint32_t taps) { return (taps + kPart - 1) / kPart; }

void resetHistory(Shared &S, float *in, float *out) N60_RT_NONBLOCKING {
    S.fill = 0;
    S.head = 0;
    S.valid = 0;
    S.dryPos = 0;
    S.dryFilled = 0;
    std::memset(in, 0, sizeof(float) * 2 * kFft);
    std::memset(out, 0, sizeof(float) * 2 * kPart);
}

// One partition is complete: transform both inputs, accumulate the four products, transform back into the output buffers.
void step(Shared &S, uint8_t *base, const Layout &L) N60_RT_NONBLOCKING {
    const void *plan = base + L.plan;
    const float *H = reinterpret_cast<const float *>(base + L.spectra);
    float *ring = reinterpret_cast<float *>(base + L.ring);
    float *in = reinterpret_cast<float *>(base + L.in);
    float *out = reinterpret_cast<float *>(base + L.out);
    float *acc = reinterpret_cast<float *>(base + L.acc);
    float *work = reinterpret_cast<float *>(base + L.work);
    const size_t P = S.parts;
    for (uint32_t j = 0; j < 2; ++j) {
        float *x = in + size_t(j) * kFft;
        std::memcpy(work, x, sizeof(float) * kFft);
        fft::forwardReal(plan, work);
        std::memcpy(ring + (size_t(j) * P + S.head) * kStride, work, sizeof(float) * 2 * kBins);
        std::memcpy(x, x + kPart, sizeof(float) * kPart);
    }
    if (S.valid < S.parts) ++S.valid;
    std::memset(acc, 0, sizeof(float) * 2 * kStride);
    float *accA = acc, *accB = acc + kStride;
    const float *xA = ring, *xB = ring + P * kStride;
    const float *hAA = H, *hAB = H + P * kStride, *hBA = H + 2 * P * kStride, *hBB = H + 3 * P * kStride;
    uint32_t slot = S.head;
    for (uint32_t q = 0; q < S.valid; ++q) {
        const size_t hq = size_t(q) * kStride, xs = size_t(slot) * kStride;
        simd::cmacSpan(accA, accA, hAA + hq, xA + xs, kBins);
        simd::cmacSpan(accA, accA, hAB + hq, xB + xs, kBins);
        simd::cmacSpan(accB, accB, hBA + hq, xA + xs, kBins);
        simd::cmacSpan(accB, accB, hBB + hq, xB + xs, kBins);
        slot = slot == 0 ? S.parts - 1 : slot - 1;
    }
    fft::inverseReal(plan, accA);
    fft::inverseReal(plan, accB);
    std::memcpy(out, accA + kPart, sizeof(float) * kPart);
    std::memcpy(out + kPart, accB + kPart, sizeof(float) * kPart);
    S.head = S.head + 1 == S.parts ? 0 : S.head + 1;
}

inline float mixOf(float d, float c, float s) {
    if (s == 0.0f) return d;
    if (s == 1.0f) return c;
    return d + s * (c - d);
}

}  // namespace

uint32_t paramCount(const float *p, uint32_t have) {
    if (p == nullptr || have < kFixedParams || !isInt(p[0]) || p[0] < 1.0f || p[0] > static_cast<float>(kMaxTaps)) return 0;
    return kFixedParams + 4u * static_cast<uint32_t>(p[0]);
}

bool paramOk(uint32_t i, float v, const float *p) N60_RT_NONBLOCKING {
    switch (i) {
        case 0: return isInt(v) && v >= 1.0f && v <= static_cast<float>(kMaxTaps);
        case 1: return isInt(v) && v >= 0.0f && v < p[0];
        case 2: return std::isfinite(v) && v >= 0.0f && v <= 1.0f;
        case 3: return std::isfinite(v) && v >= 0.0f && v <= kMaxHeadroomDb;
        default: return std::isfinite(v);
    }
}

size_t sharedBytes(const float *p) {
    const uint32_t taps = static_cast<uint32_t>(p[0]);
    return layoutOf(partsOf(taps), kPart + static_cast<uint32_t>(p[1])).total;
}

void init(SnapHeader *h, const StageRec &r) {
    uint8_t *base = sharedState(h, r);
    const float *p = paramsOf(h, r);
    Shared &S = *new (base) Shared{};
    S.taps = static_cast<uint32_t>(p[0]);
    S.parts = partsOf(S.taps);
    S.delay = static_cast<uint32_t>(p[1]);
    S.dryLen = kPart + S.delay;
    S.epoch = h->historyEpoch;
    S.seen = S.cur = S.target = p[2];
    const Layout L = layoutOf(S.parts, S.dryLen);
    fft::realPlanInit(base + L.plan, kFft);
    float *H = reinterpret_cast<float *>(base + L.spectra);
    float *work = reinterpret_cast<float *>(base + L.work);
    const float *taps = p + kFixedParams;
    for (uint32_t f = 0; f < 4; ++f) {
        const float *t = taps + size_t(f) * S.taps;
        for (uint32_t q = 0; q < S.parts; ++q) {
            std::memset(work, 0, sizeof(float) * kStride);
            const uint32_t first = q * kPart;
            const uint32_t n = std::min(kPart, S.taps - first);
            std::memcpy(work, t + first, sizeof(float) * n);
            fft::forwardReal(base + L.plan, work);
            std::memcpy(H + (size_t(f) * S.parts + q) * kStride, work, sizeof(float) * 2 * kBins);
        }
    }
    std::memset(work, 0, sizeof(float) * kStride);
}

void run(SnapHeader *h, StageRec &r, float *a, float *b, uint32_t frames) N60_RT_NONBLOCKING {
    uint8_t *base = sharedState(h, r);
    Shared &S = *reinterpret_cast<Shared *>(base);
    const float *p = paramsOf(h, r);
    const Layout L = layoutOf(S.parts, S.dryLen);
    float *in = reinterpret_cast<float *>(base + L.in);
    float *out = reinterpret_cast<float *>(base + L.out);
    float *dry = reinterpret_cast<float *>(base + L.dry);
    if (S.epoch != h->historyEpoch) {
        S.epoch = h->historyEpoch;
        resetHistory(S, in, out);
    }
    if (p[2] != S.seen) {
        S.seen = p[2];
        S.target = p[2];
        if (h->rampFrames == 0) {
            S.cur = S.target;
            S.rampLeft = 0;
        } else {
            S.rampLeft = h->rampFrames;
            S.step = (S.target - S.cur) / static_cast<float>(h->rampFrames);
        }
    }
    float *inA = in, *inB = in + kFft;
    const float *outA = out, *outB = out + kPart;
    float *dryA = dry, *dryB = dry + S.dryLen;
    uint32_t done = 0;
    while (done < frames) {
        const uint32_t n = std::min(frames - done, kPart - S.fill);
        float *pa = a + done, *pb = b + done;
        std::memcpy(inA + kPart + S.fill, pa, sizeof(float) * n);
        std::memcpy(inB + kPart + S.fill, pb, sizeof(float) * n);
        const float *ca = outA + S.fill, *cb = outB + S.fill;
        for (uint32_t i = 0; i < n; ++i) {
            const float xa = pa[i], xb = pb[i];
            float da = 0.0f, db = 0.0f;
            if (S.dryFilled == S.dryLen) {
                da = dryA[S.dryPos];
                db = dryB[S.dryPos];
            } else {
                ++S.dryFilled;
            }
            dryA[S.dryPos] = xa;
            dryB[S.dryPos] = xb;
            S.dryPos = S.dryPos + 1 == S.dryLen ? 0 : S.dryPos + 1;
            float s = S.cur;
            if (S.rampLeft != 0) {
                // Measured back from the target, so no error builds up over a long ramp and the end has no jump.
                --S.rampLeft;
                s = S.target - S.step * static_cast<float>(S.rampLeft);
                S.cur = s;
            }
            pa[i] = mixOf(da, ca[i], s);
            pb[i] = mixOf(db, cb[i], s);
        }
        S.fill += n;
        done += n;
        if (S.fill == kPart) {
            S.fill = 0;
            step(S, base, L);
        }
    }
}

uint32_t latency(const float *p) N60_RT_NONBLOCKING { return kPart + static_cast<uint32_t>(p[1]); }

uint32_t historyFrames(const float *p) N60_RT_NONBLOCKING { return static_cast<uint32_t>(p[0]) + kPart; }

uint32_t tailFrames(const float *p) N60_RT_NONBLOCKING {
    return static_cast<uint32_t>(p[0]) + latency(p) + 2 * kPart;
}

}  // namespace n60::xtc
