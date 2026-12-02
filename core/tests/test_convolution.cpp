// E21 S12 part 7: the partitioned convolver now runs on the core FFT abstraction. Compare its output with direct
// double-precision convolution (delayed by the reported engine latency) for kernels that span all three segments,
// at each standard rate (the convolver is rate-agnostic; the kernel length scales with the rate like a room response).
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/convolution.h"

namespace {

int failures = 0;
#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
            ++failures;                                                          \
        }                                                                        \
    } while (0)

uint32_t seed = 777u;
float rnd() {
    seed = seed * 1664525u + 1013904223u;
    return (float)((seed >> 8) / 16777216.0) * 2.0f - 1.0f;
}

void runRate(double rate) {
    const uint32_t taps = (uint32_t)(rate * 0.12);  // 120 ms: 5292 taps at 44.1 k up to 46080 at 384 k
    std::vector<float> hl(taps), hr(taps);
    for (uint32_t i = 0; i < taps; ++i) {
        const float env = std::exp(-(float)i / (float)(taps / 5));
        hl[i] = env * rnd() * 0.2f;
        hr[i] = env * rnd() * 0.2f;
    }
    N60PartitionedConvolver *c = N60PartitionedConvolverCreate();
    CHECK(c != nullptr);
    if (!c) return;
    uint64_t gen = 0;
    CHECK(N60PartitionedConvolverPrepareProgram(c, 0u, hl.data(), hr.data(), taps, 0u, &gen));
    const N60ConvolutionProgramInfo info = N60PartitionedConvolverProgramInfo(c, 0u);
    CHECK(info.prepared && info.tapCount == taps);
    CHECK(info.partitionCount == N60ConvolutionPartitionCountForTapCount(taps));
    const uint32_t latency = info.engineLatencyFrames;

    const uint32_t frames = taps + 4096u;
    std::vector<float> xl(frames), xr(frames);
    for (uint32_t i = 0; i < frames; ++i) {
        xl[i] = (i < taps + 1000u) ? rnd() : 0.0f;
        xr[i] = (i < taps + 1000u) ? rnd() : 0.0f;
    }
    std::vector<float> yl(frames), yr(frames);
    for (uint32_t i = 0; i < frames; ++i) {
        float ol = 0.0f, orr = 0.0f;
        CHECK(N60PartitionedConvolverProcessSample(c, 0u, gen, xl[i], xr[i], &ol, &orr));
        yl[i] = ol;
        yr[i] = orr;
    }
    // Direct reference at a sparse set of output positions (full direct is O(n^2) at 384 kHz).
    double maxErr = 0.0;
    for (uint32_t i = latency; i < frames; i += 97u) {
        const uint32_t n = i - latency;
        double sl = 0.0, sr = 0.0;
        const uint32_t kmax = n < taps - 1u ? n : taps - 1u;
        for (uint32_t k = 0; k <= kmax; ++k) {
            sl += (double)hl[k] * xl[n - k];
            sr += (double)hr[k] * xr[n - k];
        }
        maxErr = std::fmax(maxErr, std::fabs(sl - yl[i]));
        maxErr = std::fmax(maxErr, std::fabs(sr - yr[i]));
    }
    CHECK(maxErr < 2e-4);
    if (maxErr >= 2e-4) std::fprintf(stderr, "rate %.0f maxErr %g\n", rate, maxErr);
    N60PartitionedConvolverDestroy(c);
}

// E21 G68: the cases the rate sweep above does not reach. Shared kernel (rightTaps NULL), MarkIdle and Reset restart from
// silence, slot re-prepare invalidates the old generation, and a N60_CONVOLUTION_MAX_TAPS kernel stays accurate.
std::vector<float> decayingKernel(uint32_t taps, float scale) {
    std::vector<float> h(taps);
    for (uint32_t i = 0; i < taps; ++i) h[i] = std::exp(-(float)i / (float)(taps / 6u + 1u)) * rnd() * scale;
    return h;
}

// Output of `frames` samples of left/right input through a prepared slot.
void run(N60PartitionedConvolver *c, uint32_t slot, uint64_t gen, const std::vector<float> &xl, const std::vector<float> &xr,
         std::vector<float> &yl, std::vector<float> &yr) {
    yl.assign(xl.size(), 0.0f);
    yr.assign(xl.size(), 0.0f);
    for (size_t i = 0; i < xl.size(); ++i) {
        CHECK(N60PartitionedConvolverProcessSample(c, slot, gen, xl[i], xr[i], &yl[i], &yr[i]));
    }
}

double directError(const std::vector<float> &h, const std::vector<float> &x, const std::vector<float> &y, uint32_t latency,
                   uint32_t stride) {
    double maxErr = 0.0;
    const uint32_t taps = (uint32_t)h.size();
    for (uint32_t i = latency; i < y.size(); i += stride) {
        const uint32_t n = i - latency;
        const uint32_t kmax = n < taps - 1u ? n : taps - 1u;
        double s = 0.0;
        for (uint32_t k = 0; k <= kmax; ++k) s += (double)h[k] * x[n - k];
        maxErr = std::fmax(maxErr, std::fabs(s - y[i]));
    }
    return maxErr;
}

std::vector<float> noise(uint32_t n) {
    std::vector<float> v(n);
    for (auto &f : v) f = rnd();
    return v;
}

void sharedKernel() {
    const uint32_t taps = 6000u;  // spans segment 0 and 1
    const std::vector<float> h = decayingKernel(taps, 0.2f);
    N60PartitionedConvolver *c = N60PartitionedConvolverCreate();
    CHECK(c != nullptr);
    if (!c) return;
    uint64_t gen = 0;
    CHECK(N60PartitionedConvolverPrepareProgram(c, 0u, h.data(), nullptr, taps, 0u, &gen));
    const uint32_t latency = N60PartitionedConvolverProgramInfo(c, 0u).engineLatencyFrames;
    const std::vector<float> xl = noise(taps + 2048u), xr = noise(taps + 2048u);
    std::vector<float> yl, yr;
    run(c, 0u, gen, xl, xr, yl, yr);
    const double el = directError(h, xl, yl, latency, 89u), er = directError(h, xr, yr, latency, 89u);
    CHECK(el < 2e-4);
    CHECK(er < 2e-4);
    if (el >= 2e-4 || er >= 2e-4) std::fprintf(stderr, "shared kernel errors %g %g\n", el, er);
    N60PartitionedConvolverDestroy(c);
}

// A reference run on a fresh convolver, to compare a restarted one with bit for bit.
void idleAndReset(bool useReset) {
    const uint32_t taps = 9000u;
    const std::vector<float> hl = decayingKernel(taps, 0.2f), hr = decayingKernel(taps, 0.2f);
    std::vector<float> probeL(6000u, 0.0f), probeR(6000u, 0.0f);
    probeL[10] = 1.0f;
    probeR[20] = -0.5f;

    N60PartitionedConvolver *fresh = N60PartitionedConvolverCreate();
    N60PartitionedConvolver *used = N60PartitionedConvolverCreate();
    CHECK(fresh != nullptr && used != nullptr);
    if (!fresh || !used) return;
    uint64_t gf = 0, gu = 0;
    CHECK(N60PartitionedConvolverPrepareProgram(fresh, 0u, hl.data(), hr.data(), taps, 0u, &gf));
    CHECK(N60PartitionedConvolverPrepareProgram(used, 0u, hl.data(), hr.data(), taps, 0u, &gu));
    std::vector<float> a, b, yl, yr;
    run(fresh, 0u, gf, probeL, probeR, a, b);

    // Dirty the history with loud audio that is still inside the filter when we stop.
    const std::vector<float> dl = noise(3000u + 128u), dr = noise(3000u + 128u);
    run(used, 0u, gu, dl, dr, yl, yr);
    if (useReset) N60PartitionedConvolverReset(used);
    else N60PartitionedConvolverMarkIdle(used);
    std::vector<float> ul, ur;
    run(used, 0u, gu, probeL, probeR, ul, ur);
    CHECK(ul == a);
    CHECK(ur == b);
    if (ul != a || ur != b) std::fprintf(stderr, "%s restart is not silent\n", useReset ? "Reset" : "MarkIdle");
    N60PartitionedConvolverDestroy(fresh);
    N60PartitionedConvolverDestroy(used);
}

void reprepare() {
    const std::vector<float> ha = decayingKernel(3000u, 0.2f), hb = decayingKernel(7000u, 0.2f), hc = decayingKernel(5000u, 0.2f);
    N60PartitionedConvolver *c = N60PartitionedConvolverCreate();
    CHECK(c != nullptr);
    if (!c) return;
    uint64_t ga = 0, gb = 0, gc = 0;
    CHECK(N60PartitionedConvolverPrepareProgram(c, 0u, ha.data(), nullptr, 3000u, 0u, &ga));
    CHECK(N60PartitionedConvolverPrepareProgram(c, 1u, hb.data(), nullptr, 7000u, 0u, &gb));
    CHECK(ga != gb);
    CHECK(N60PartitionedConvolverProgramMatches(c, 0u, ga));
    CHECK(N60PartitionedConvolverProgramMatches(c, 1u, gb));
    CHECK(!N60PartitionedConvolverProgramMatches(c, 1u, ga));
    // Re-prepare slot 0 with a different kernel: the old generation is dead, the new one convolves the new kernel.
    CHECK(N60PartitionedConvolverPrepareProgram(c, 0u, hc.data(), nullptr, 5000u, 0u, &gc));
    CHECK(gc != ga);
    CHECK(!N60PartitionedConvolverProgramMatches(c, 0u, ga));
    float ol = 0.0f, orr = 0.0f;
    CHECK(!N60PartitionedConvolverProcessSample(c, 0u, ga, 1.0f, 1.0f, &ol, &orr));
    const N60ConvolutionProgramInfo info = N60PartitionedConvolverProgramInfo(c, 0u);
    CHECK(info.prepared && info.tapCount == 5000u && info.generation == gc);
    const std::vector<float> x = noise(5000u + 2048u), xr = noise(5000u + 2048u);
    std::vector<float> yl, yr;
    run(c, 0u, gc, x, xr, yl, yr);
    const double e = directError(hc, x, yl, info.engineLatencyFrames, 83u);
    CHECK(e < 2e-4);
    // The untouched slot still convolves its own kernel.
    std::vector<float> zl, zr;
    run(c, 1u, gb, x, xr, zl, zr);
    CHECK(directError(hb, x, zl, N60PartitionedConvolverProgramInfo(c, 1u).engineLatencyFrames, 83u) < 2e-4);
    // Rejections leave the slot as it was.
    std::vector<float> bad(100u, 0.0f);
    bad[3] = NAN;
    uint64_t gx = 0;
    CHECK(!N60PartitionedConvolverPrepareProgram(c, 0u, bad.data(), nullptr, 100u, 0u, &gx));
    CHECK(!N60PartitionedConvolverPrepareProgram(c, 0u, ha.data(), nullptr, 0u, 0u, &gx));
    CHECK(N60PartitionedConvolverProgramMatches(c, 0u, gc));
    N60PartitionedConvolverDestroy(c);
}

void maxTaps() {
    const uint32_t taps = N60_CONVOLUTION_MAX_TAPS;
    const std::vector<float> h = decayingKernel(taps, 0.05f);
    N60PartitionedConvolver *c = N60PartitionedConvolverCreate();
    CHECK(c != nullptr);
    if (!c) return;
    uint64_t gen = 0;
    CHECK(N60PartitionedConvolverPrepareProgram(c, 0u, h.data(), nullptr, taps, 0u, &gen));
    const N60ConvolutionProgramInfo info = N60PartitionedConvolverProgramInfo(c, 0u);
    CHECK(info.partitionCount == N60_CONVOLUTION_MAX_PARTITIONS);
    const std::vector<float> xl = noise(taps + 4096u), xr = noise(taps + 4096u);
    std::vector<float> yl, yr;
    run(c, 0u, gen, xl, xr, yl, yr);
    const double e = directError(h, xl, yl, info.engineLatencyFrames, 4099u);
    CHECK(e < 5e-4);
    if (e >= 5e-4) std::fprintf(stderr, "MAX_TAPS maxErr %g\n", e);
    // One tap over the budget is refused.
    std::vector<float> over(taps + 1u, 0.0f);
    uint64_t g2 = 0;
    CHECK(!N60PartitionedConvolverPrepareProgram(c, 1u, over.data(), nullptr, taps + 1u, 0u, &g2));
    N60PartitionedConvolverDestroy(c);
}

}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double r : rates) runRate(r);
    sharedKernel();
    idleAndReset(false);
    idleAndReset(true);
    reprepare();
    maxTaps();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("convolution tests passed");
    return 0;
}
