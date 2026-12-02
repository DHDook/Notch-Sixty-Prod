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

}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double r : rates) runRate(r);
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("convolution tests passed");
    return 0;
}
