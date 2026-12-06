// libn60core non-uniform partitioned FIR engine (E9 S1). See nufir.hpp for the design and realtime notes.
#include "nufir.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "../fft.hpp"
#include "../simd/simd.hpp"

namespace n60::conv {
namespace {

using fft::Complex;

constexpr uint32_t kSegs = 3;
constexpr uint32_t kL[kSegs] = {256, 1024, 4096};          // partition (block) length
constexpr uint32_t kOff[kSegs] = {0, 1024, 5120};          // first tap of the segment
constexpr uint32_t kMaxParts[kSegs] = {4, 4, 63};
constexpr uint32_t kRing = 16384;                           // input ring when segment 2 is present

constexpr size_t up(size_t v) { return (v + 15) & ~size_t(15); }
constexpr uint32_t fftN(uint32_t s) { return 2 * kL[s]; }
// kSettleFrames is three 16-tick cycles of the largest partition.
static_assert(kSettleFrames == 3 * (kL[2] / kBlock) * kBlock, "settle time follows the partition schedule");
constexpr uint32_t binsOf(uint32_t s) { return kL[s] + 1; }

uint32_t log2u(uint32_t n) {
    uint32_t r = 0;
    while ((1u << r) < n) ++r;
    return r;
}

void partsFor(uint32_t taps, uint32_t out[kSegs]) {
    for (uint32_t s = 0; s < kSegs; ++s) {
        const uint32_t cover = s + 1 < kSegs ? kOff[s + 1] - kOff[s] : 0xFFFFFFFFu;
        const uint32_t have = taps > kOff[s] ? taps - kOff[s] : 0;
        const uint32_t n = std::min(have, cover);
        out[s] = std::min((n + kL[s] - 1) / kL[s], kMaxParts[s]);
    }
}

// Index of a single 1.0 with every other tap exactly zero, or -1.
int64_t impulseIndex(const float *taps, uint32_t n) {
    int64_t at = -1;
    for (uint32_t i = 0; i < n; ++i) {
        if (taps[i] == 0.0f) continue;
        if (taps[i] != 1.0f || at >= 0) return -1;
        at = i;
    }
    return at;
}

// ---- layouts ------------------------------------------------------------------------

struct SLayout {
    size_t plan[kSegs], scratch, h[kSegs], total;
};
SLayout sLayout(const uint32_t parts[kSegs]) {
    SLayout L{};
    size_t off = up(sizeof(Shared));
    uint32_t maxN = 0;
    for (uint32_t s = 0; s < kSegs; ++s) {
        if (parts[s] == 0) continue;
        L.plan[s] = off;
        off += up(fft::realPlanBytes(fftN(s)));
        maxN = fftN(s);
    }
    L.scratch = off;
    off += up(sizeof(Complex) * maxN);
    for (uint32_t s = 0; s < kSegs; ++s) {
        if (parts[s] == 0) continue;
        L.h[s] = off;
        off += up(sizeof(Complex) * binsOf(s) * parts[s]);
    }
    L.total = off;
    return L;
}

struct LaneHdr {
    uint32_t epoch, fill, tick, wp;
    uint32_t cnt[kSegs], head[kSegs];
    uint32_t outCur, rPos;
    uint32_t rEpoch, pad;  // reset in progress: target epoch and bytes of the clear range done
};
// filled: ring slots written since the reset (below the delay the stale ring reads as zero).
struct DelayHdr {
    uint32_t epoch, pos, filled, pad;
};

struct LLayout {
    size_t outBuf, ring, ringLen, acc1, acc2, out1, out2, clearEnd, fdl[kSegs], total;
};
LLayout lLayout(const uint32_t parts[kSegs]) {
    LLayout L{};
    size_t off = up(sizeof(LaneHdr));
    L.outBuf = off;
    off += up(sizeof(float) * kBlock);
    L.ringLen = parts[2] > 0 ? kRing : (parts[1] > 0 ? 2048 : 512);
    L.ring = off;
    off += up(sizeof(float) * L.ringLen);
    if (parts[1] > 0) {
        L.acc1 = off;
        off += up(sizeof(Complex) * binsOf(1));
        L.out1 = off;
        off += up(sizeof(float) * kL[1]);
    }
    if (parts[2] > 0) {
        L.acc2 = off;
        off += up(sizeof(Complex) * binsOf(2));
        L.out2 = off;
        off += up(sizeof(float) * 2 * kL[2]);
    }
    L.clearEnd = off;
    for (uint32_t s = 0; s < kSegs; ++s) {
        if (parts[s] == 0) continue;
        L.fdl[s] = off;
        off += up(sizeof(Complex) * binsOf(s) * parts[s]);
    }
    L.total = off;
    return L;
}

// ---- kernels -------------------------------------------------------------------------

// dst = acc + h * x over `bins` complex bins, two bins per SIMD step (E20 S4); an odd last bin runs through a zero-padded
// pair. dst may equal acc or x.
inline void macTo(Complex *dst, const Complex *acc, const Complex *h, const Complex *x, uint32_t bins) {
    simd::cmacSpan(reinterpret_cast<float *>(dst), reinterpret_cast<const float *>(acc), reinterpret_cast<const float *>(h),
                   reinterpret_cast<const float *>(x), bins);
}
inline void macAdd(Complex *acc, const Complex *h, const Complex *x, uint32_t bins) { macTo(acc, acc, h, x, bins); }

// Forward FFT of the 2L-sample window of the ring ending (exclusive) at `end`, into `sc`.
void fwdWindow(const void *plan, uint32_t s, const float *ring, uint32_t mask, uint32_t end, Complex *sc) {
    const uint32_t N = fftN(s);
    const uint32_t start = end - N;
    float *f = reinterpret_cast<float *>(sc);
    for (uint32_t k = 0; k < N; ++k) f[k] = ring[(start + k) & mask];
    fft::forwardReal(plan, f);  // sc[0..L] now holds bins 0..L
}

// Real inverse transform of bins 0..L in sc; the valid half is left at samples L..N of the float view (see `tail`).
void invertHalf(const void *plan, Complex *sc) { fft::inverseReal(plan, reinterpret_cast<float *>(sc)); }
inline const float *tail(const Complex *sc, uint32_t s) { return reinterpret_cast<const float *>(sc) + kL[s]; }

uint64_t fftOps(uint32_t s) { return 5ull * fftN(s) * log2u(fftN(s)); }

struct Ctx {
    Shared *S;
    uint8_t *sh;
    SLayout SL;
    uint8_t *lane;
    LLayout LL;
    LaneHdr *hdr;
    float *outBuf, *ring;
    uint32_t mask;
    Complex *scratch;
    const void *plan(uint32_t s) const { return sh + SL.plan[s]; }
    const Complex *H(uint32_t s, uint32_t q) const {
        return reinterpret_cast<const Complex *>(sh + SL.h[s]) + size_t(q) * binsOf(s);
    }
    Complex *fdl(uint32_t s, uint32_t slot) const {
        return reinterpret_cast<Complex *>(lane + LL.fdl[s]) + size_t(slot) * binsOf(s);
    }
    Complex *acc(uint32_t s) const { return reinterpret_cast<Complex *>(lane + (s == 1 ? LL.acc1 : LL.acc2)); }
    float *out1() const { return reinterpret_cast<float *>(lane + LL.out1); }
    float *out2(uint32_t which) const { return reinterpret_cast<float *>(lane + LL.out2) + size_t(which) * kL[2]; }
};

// Slot of the spectrum `back` steps older than the newest of segment s.
inline uint32_t slotBack(const Ctx &c, uint32_t s, uint32_t back) {
    const uint32_t P = c.S->parts[s];
    const uint32_t h = c.hdr->head[s];
    return h >= back ? h - back : h + P - back;
}

// Inserts the spectrum in scratch (bins 0..L) as the newest of segment s.
void pushSpectrum(Ctx &c, uint32_t s) {
    const uint32_t P = c.S->parts[s];
    c.hdr->head[s] = c.hdr->head[s] + 1 == P ? 0 : c.hdr->head[s] + 1;
    if (c.hdr->cnt[s] < P) ++c.hdr->cnt[s];
    std::memcpy(c.fdl(s, c.hdr->head[s]), c.scratch, sizeof(Complex) * binsOf(s));
}

// acc += H[q] * (spectrum q-1 steps back from the newest), for q >= 1 while enough history exists.
void macOlder(Ctx &c, uint32_t s, Complex *acc, uint32_t qLo, uint32_t qHi, uint64_t &ops) {
    for (uint32_t q = qLo; q < qHi; ++q) {
        if (q - 1 >= c.hdr->cnt[s]) break;
        macAdd(acc, c.H(s, q), c.fdl(s, slotBack(c, s, q - 1)), binsOf(s));
        ops += 8ull * binsOf(s);
    }
}

// Segment 2 work of tick T (E20 S6b). It reads the input ring only up to the end of block T-1 (the window ends at wp - kBlock),
// writes only the segment's own spectrum delay line, accumulator and the output half NOT being read (outCur ^ 1), and
// touches no field the segment 0 and 1 work of the same tick touches, so it may run on another thread at the same time as
// tickHead, provided the caller joins before the lane's next tick (outCur is flipped only by tick() before the split).
// It runs on `c.scratch`, which must not be the scratch tickHead uses.
void tickTail(Ctx &c, uint64_t &ops) {
    LaneHdr &h = *c.hdr;
    const uint32_t T = h.tick;
    const uint32_t wp = h.wp;
    const Shared &S = *c.S;
    const uint32_t ph16 = T & 15;
    if (S.parts[2] > 0) {
        Complex *acc = c.acc(2);
        const uint32_t bins = binsOf(2);
        if (ph16 == 0) {
            fwdWindow(c.plan(2), 2, c.ring, c.mask, wp - kBlock, c.scratch);
            pushSpectrum(c, 2);
            ops += fftOps(2) + fftN(2);
        } else if (ph16 == 1) {
            if (h.cnt[2] > 0) {
                macAdd(acc, c.H(2, 0), c.fdl(2, h.head[2]), bins);
                ops += 8ull * bins;
            }
        } else if (ph16 == 2) {
            std::memcpy(c.scratch, acc, sizeof(Complex) * bins);
            std::memset(acc, 0, sizeof(Complex) * bins);
            invertHalf(c.plan(2), c.scratch);
            float *o = c.out2(h.outCur ^ 1);
            for (uint32_t j = 0; j < kL[2]; ++j) o[j] = tail(c.scratch, 2)[j];
            ops += fftOps(2) + 3 * fftN(2);
        } else if (S.parts[2] > 1) {
            const uint32_t nq = S.parts[2] - 1, j = ph16 - 3;
            macOlder(c, 2, acc, 1 + j * nq / 13, 1 + (j + 1) * nq / 13, ops);
        }
    }
}

// Segment 0 and 1 work and the output sum of tick T. Everything segment 2 contributes was computed in earlier ticks.
void tickHead(Ctx &c, uint64_t &ops) {
    LaneHdr &h = *c.hdr;
    const uint32_t T = h.tick;
    const uint32_t wp = h.wp;  // = 256 (T + 1) (mod 2^32)
    const Shared &S = *c.S;
    const uint32_t ph4 = T & 3, ph16 = T & 15;

    // Segment 0: a whole overlap-save step. The product is built in the scratch after the spectrum is saved.
    {
        fwdWindow(c.plan(0), 0, c.ring, c.mask, wp, c.scratch);
        pushSpectrum(c, 0);
        const uint32_t n = std::min(h.cnt[0], S.parts[0]);
        const uint32_t bins = binsOf(0);
        for (uint32_t k = 0; k < bins; ++k) c.scratch[k] = {0.0f, 0.0f};
        for (uint32_t q = 0; q < n; ++q) macAdd(c.scratch, c.H(0, q), c.fdl(0, slotBack(c, 0, q)), bins);
        invertHalf(c.plan(0), c.scratch);
        for (uint32_t j = 0; j < kBlock; ++j) c.outBuf[j] = tail(c.scratch, 0)[j];
        ops += fftOps(0) * 2 + 8ull * bins * n + 2 * fftN(0);
    }
    // Slices of the longer segments that are due this tick.
    if (S.parts[1] > 0) {
        const float *o = c.out1() + size_t(ph4) * kBlock;
        for (uint32_t j = 0; j < kBlock; ++j) c.outBuf[j] += o[j];
    }
    if (S.parts[2] > 0) {
        const float *o = c.out2(h.outCur) + size_t((ph16 + 12) & 15) * kBlock;
        for (uint32_t j = 0; j < kBlock; ++j) c.outBuf[j] += o[j];
    }
    // Segment 1 work.
    if (S.parts[1] > 0) {
        Complex *acc = c.acc(1);
        if (ph4 < 3) {
            if (ph4 + 1 < S.parts[1]) macOlder(c, 1, acc, ph4 + 1, ph4 + 2, ops);
        } else {
            fwdWindow(c.plan(1), 1, c.ring, c.mask, wp, c.scratch);
            pushSpectrum(c, 1);
            const uint32_t bins = binsOf(1);
            const Complex *h0 = c.H(1, 0);
            macTo(c.scratch, acc, h0, c.scratch, bins);
            std::memset(acc, 0, sizeof(Complex) * bins);
            invertHalf(c.plan(1), c.scratch);
            float *o = c.out1();
            for (uint32_t j = 0; j < kL[1]; ++j) o[j] = tail(c.scratch, 1)[j];
            ops += fftOps(1) * 2 + 8ull * bins + 3 * fftN(1);
        }
    }
}

struct TailArg {
    Ctx c;
    uint64_t ops;
};
void runTail(void *arg, void *scratch) N60_RT_NONBLOCKING {
    TailArg &a = *static_cast<TailArg *>(arg);
    a.c.scratch = static_cast<Complex *>(scratch);
    tickTail(a.c, a.ops);
}

// One tick. With a tail host the segment 2 work is posted before the head work and joined after it.
void tick(Ctx &c, uint64_t &ops, const TailHost *host) N60_RT_NONBLOCKING {
    LaneHdr &h = *c.hdr;
    if (c.S->parts[2] > 0 && (h.tick & 15) == 4) h.outCur ^= 1;  // before the split: the tail reads outCur
    // With a single tail partition, ticks 3..15 of the cycle have no tail work: nothing to post.
    if (host != nullptr && c.S->parts[2] > 0 && !(c.S->parts[2] == 1 && (h.tick & 15) >= 3)) {
        TailArg a{c, 0};
        N60_RT_TRUST_BEGIN  // the host's post and join only use atomics (jobs.hpp)
        host->post(host->ctx, &runTail, &a);
        N60_RT_TRUST_END
        tickHead(c, ops);
        N60_RT_TRUST_BEGIN
        host->join(host->ctx);
        N60_RT_TRUST_END
        ops += a.ops;
        return;
    }
    tickHead(c, ops);
    tickTail(c, ops);
}

Ctx make(Shared *S, uint8_t *sh, uint8_t *lane) {
    Ctx c{};
    c.S = S;
    c.sh = sh;
    c.SL = sLayout(S->parts);
    c.lane = lane;
    c.LL = lLayout(S->parts);
    c.hdr = reinterpret_cast<LaneHdr *>(lane);
    c.outBuf = reinterpret_cast<float *>(lane + c.LL.outBuf);
    c.ring = reinterpret_cast<float *>(lane + c.LL.ring);
    c.mask = static_cast<uint32_t>(c.LL.ringLen - 1);
    c.scratch = reinterpret_cast<Complex *>(sh + c.SL.scratch);
    return c;
}

}  // namespace

size_t sharedBytes(const float *taps, uint32_t n) {
    if (impulseIndex(taps, n) >= 0) return up(sizeof(Shared));
    uint32_t parts[kSegs];
    partsFor(n, parts);
    return sLayout(parts).total;
}

size_t laneBytes(const float *taps, uint32_t n) {
    const int64_t d = impulseIndex(taps, n);
    if (d >= 0) return up(sizeof(DelayHdr) + sizeof(float) * (size_t(d) + kBlock));
    uint32_t parts[kSegs];
    partsFor(n, parts);
    return lLayout(parts).total;
}

void init(void *shared, const float *taps, uint32_t n) {
    uint8_t *sh = static_cast<uint8_t *>(shared);
    Shared &S = *reinterpret_cast<Shared *>(sh);
    S.taps = n;
    const int64_t d = impulseIndex(taps, n);
    if (d >= 0) {
        S.mode = 1;
        S.delay = static_cast<uint32_t>(d);
        return;
    }
    S.mode = 0;
    partsFor(n, S.parts);
    const SLayout L = sLayout(S.parts);
    Complex *sc = reinterpret_cast<Complex *>(sh + L.scratch);
    for (uint32_t s = 0; s < kSegs; ++s) {
        if (S.parts[s] == 0) continue;
        fft::realPlanInit(sh + L.plan[s], fftN(s));
        Complex *H = reinterpret_cast<Complex *>(sh + L.h[s]);
        for (uint32_t q = 0; q < S.parts[s]; ++q) {
            const size_t t0 = size_t(kOff[s]) + size_t(q) * kL[s];
            float *f = reinterpret_cast<float *>(sc);
            for (uint32_t k = 0; k < fftN(s); ++k) {
                const size_t t = t0 + k;
                f[k] = k < kL[s] && t < n ? taps[t] : 0.0f;
            }
            fft::forwardReal(sh + L.plan[s], f);
            std::memcpy(H + size_t(q) * binsOf(s), sc, sizeof(Complex) * binsOf(s));
        }
    }
    // The scratch is dead after init; the realtime thread overwrites it before every use.
}

uint32_t laneEpoch(const void *lane) N60_RT_NONBLOCKING { return *static_cast<const uint32_t *>(lane); }

bool resetStep(const void *shared, void *lane, uint32_t epoch, uint64_t *budget) N60_RT_NONBLOCKING {
    const Shared &S = *static_cast<const Shared *>(shared);
    uint8_t *lb = static_cast<uint8_t *>(lane);
    if (S.mode == 1) {
        DelayHdr &h = *reinterpret_cast<DelayHdr *>(lb);
        h.epoch = epoch;
        h.pos = 0;
        h.filled = 0;
        return true;
    }
    const LLayout LL = lLayout(S.parts);
    LaneHdr &h = *reinterpret_cast<LaneHdr *>(lb);
    const size_t begin = up(sizeof(LaneHdr)), total = LL.clearEnd - begin;
    if (h.rEpoch != epoch) {
        h.rEpoch = epoch;
        h.rPos = 0;
    }
    if (h.rPos < total) {
        size_t n = total - h.rPos;
        if (budget != nullptr) n = std::min<uint64_t>(n, *budget);
        std::memset(lb + begin + h.rPos, 0, n);
        h.rPos += static_cast<uint32_t>(n);
        if (budget != nullptr) *budget -= n;
        if (h.rPos < total) return false;
    }
    h.fill = h.tick = h.wp = h.outCur = 0;
    for (uint32_t s = 0; s < kSegs; ++s) {
        h.cnt[s] = 0;
        h.head[s] = S.parts[s] > 0 ? S.parts[s] - 1 : 0;
    }
    h.epoch = epoch;
    return true;
}

void resetLane(const void *shared, void *lane, uint32_t epoch) { resetStep(shared, lane, epoch, nullptr); }

void phase(const void *shared, void *lane, uint32_t ticks, uint32_t frames) N60_RT_NONBLOCKING {
    const Shared &S = *static_cast<const Shared *>(shared);
    if (S.mode == 1) return;
    LaneHdr &h = *static_cast<LaneHdr *>(lane);
    // A cleared lane at tick t and fill f is the lane that ran 256 t + f frames of silence: every spectrum, accumulator,
    // output block and ring slot is zero either way (cnt stays 0, so no empty history spectrum is multiplied), and the
    // input and output share one position, so the latency is unchanged.
    h.tick = ticks & 15u;
    h.fill = frames % kBlock;
    h.wp = h.fill;
}

// ---- lazy carry ----------------------------------------------------------------------

void carryHeader(const void *shared, const void *src, void *dst, uint32_t epoch) N60_RT_NONBLOCKING {
    const Shared &S = *static_cast<const Shared *>(shared);
    if (S.mode == 1) {
        std::memcpy(dst, src, sizeof(DelayHdr));
        static_cast<DelayHdr *>(dst)->epoch = epoch;
        return;
    }
    std::memcpy(dst, src, sizeof(LaneHdr));
    LaneHdr &h = *static_cast<LaneHdr *>(dst);
    h.epoch = epoch;
    h.rEpoch = epoch;  // nothing in progress
    h.rPos = 0;
}

size_t carryBytes(const void *shared) N60_RT_NONBLOCKING {
    const Shared &S = *static_cast<const Shared *>(shared);
    if (S.mode == 1) return sizeof(float) * (size_t(S.delay) + kBlock);
    const LLayout LL = lLayout(S.parts);
    return sizeof(float) * LL.ringLen + (LL.total - LL.fdl[0]);
}

size_t carryCopy(const void *shared, const void *src, void *dst, size_t offset, size_t maxBytes) N60_RT_NONBLOCKING {
    const Shared &S = *static_cast<const Shared *>(shared);
    const uint8_t *sb = static_cast<const uint8_t *>(src);
    uint8_t *db = static_cast<uint8_t *>(dst);
    const size_t all = carryBytes(shared);
    if (offset >= all) return 0;
    const size_t n = std::min(maxBytes, all - offset);
    if (S.mode == 1) {
        std::memcpy(db + sizeof(DelayHdr) + offset, sb + sizeof(DelayHdr) + offset, n);
        return n;
    }
    // Two ranges in one linear space: the input ring, then the spectrum delay lines (contiguous to the end).
    const LLayout LL = lLayout(S.parts);
    const size_t ringBytes = sizeof(float) * LL.ringLen;
    size_t done = 0;
    while (done < n) {
        const size_t at = offset + done;
        const size_t base = at < ringBytes ? LL.ring + at : LL.fdl[0] + (at - ringBytes);
        const size_t room = at < ringBytes ? ringBytes - at : all - at;
        const size_t k = std::min(room, n - done);
        std::memcpy(db + base, sb + base, k);
        done += k;
    }
    return n;
}

uint32_t carrySettleFrames(const void *shared) N60_RT_NONBLOCKING {
    return static_cast<const Shared *>(shared)->mode == 1 ? 0u : kSettleFrames;
}

size_t scratchBytes() { return sizeof(Complex) * fftN(kSegs - 1); }

void process(void *shared, void *lane, float *buf, uint32_t frames, Counter *counter, void *scratch, const TailHost *tailHost) N60_RT_NONBLOCKING {
    uint8_t *sh = static_cast<uint8_t *>(shared);
    Shared &S = *reinterpret_cast<Shared *>(sh);
    uint8_t *lb = static_cast<uint8_t *>(lane);
    if (S.mode == 1) {
        DelayHdr &h = *reinterpret_cast<DelayHdr *>(lb);
        float *ring = reinterpret_cast<float *>(lb + sizeof(DelayHdr));
        const uint32_t D = S.delay + kBlock;
        uint32_t pos = h.pos;
        uint32_t i = 0;
        // Right after a reset the ring holds stale samples: read zero until the delay has been written once.
        for (; i < frames && h.filled < D; ++i, ++h.filled) {
            ring[pos] = buf[i];
            buf[i] = 0.0f;
            pos = pos + 1 == D ? 0 : pos + 1;
        }
        for (; i < frames; ++i) {
            const float y = ring[pos];
            ring[pos] = buf[i];
            buf[i] = y;
            pos = pos + 1 == D ? 0 : pos + 1;
        }
        h.pos = pos;
        return;
    }
    Ctx c = make(&S, sh, lb);
    if (scratch != nullptr) c.scratch = static_cast<Complex *>(scratch);  // E20 S5: a parallel job's own FFT scratch
    LaneHdr &h = *c.hdr;
    while (frames > 0) {
        const uint32_t n = std::min(frames, kBlock - h.fill);
        const float *out = c.outBuf + h.fill;
        for (uint32_t i = 0; i < n; ++i) {
            const float y = out[i];
            c.ring[(h.wp + i) & c.mask] = buf[i];
            buf[i] = y;
        }
        h.fill += n;
        h.wp += n;
        buf += n;
        frames -= n;
        if (h.fill == kBlock) {
            h.fill = 0;
            uint64_t ops = 0;
            tick(c, ops, tailHost);
            ++h.tick;
            if (counter != nullptr) {
                counter->lastTick = ops;
                counter->worstTick = std::max(counter->worstTick, ops);
                counter->totalOps += ops;
                ++counter->ticks;
            }
        }
    }
}

}  // namespace n60::conv
