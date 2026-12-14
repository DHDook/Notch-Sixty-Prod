// E20 S11: the block FxLMS tap loops on the SIMD layer (core/src/simd/simd.hpp: dotF64, axpyF64, leakStepF64).
//
//   test_fxlms_simd check   the primitives against plain maths for every length 0 to 40 and 512, then N60BlockFxlms against a
//                           sequential double-precision reference of the same update rules, at the eight standard rates
//                           (decimated rate = rate / N60AncDecimationFactor), with odd and even tap and path counts.
//                           Tolerance: the dot products sum in four f64x2 accumulators instead of one running sum, so the
//                           weights differ from the reference by rounding only (bound below, measured about 1e-13).
//   test_fxlms_simd dump    one FNV-1a hash of the weight bits per case. ci/harnesses/e6.sh builds fxlms.cpp twice
//                           (N60_SIMD=1 and N60_SIMD=0) and requires the two dumps to be identical.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/fxlms.h"
#include "simd/simd.hpp"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

namespace {

struct Rng {
    uint64_t s;
    double next() {  // uniform -1..1
        s = s * 6364136223846793005ull + 1442695040888963407ull;
        return static_cast<double>(static_cast<int32_t>(s >> 33)) / 1073741824.0 - 1.0;
    }
};

void checkPrimitives() {
    Rng rng{7};
    std::vector<double> a(520), b(520);
    for (auto &v : a) v = rng.next();
    for (auto &v : b) v = rng.next();
    for (uint32_t n : {0u, 1u, 2u, 3u, 4u, 5u, 6u, 7u, 8u, 9u, 10u, 11u, 12u, 13u, 14u, 15u, 16u, 17u, 18u, 19u, 20u, 21u, 22u, 23u, 24u, 25u,
                       26u, 27u, 28u, 29u, 30u, 31u, 32u, 33u, 34u, 35u, 36u, 37u, 38u, 39u, 40u, 512u}) {
        long double ref = 0, mag = 0;
        for (uint32_t k = 0; k < n; ++k) { ref += static_cast<long double>(a[k]) * b[k]; mag += std::fabs(static_cast<long double>(a[k]) * b[k]); }
        const double d = n60::simd::dotF64(a.data(), b.data(), n);
        CHECK(std::fabs(static_cast<long double>(d) - ref) <= 1e-15L * (mag + 1), "dotF64 n=%u: %.17g vs %.17Lg", n, d, ref);
        std::vector<double> x(a.begin(), a.begin() + n), y(b.begin(), b.begin() + n), z(n);
        const double g = 0.37;
        n60::simd::axpyF64(x.data(), y.data(), g, n);
        for (uint32_t k = 0; k < n; ++k) CHECK(x[k] == std::fma(g, y[k], a[k]), "axpyF64 n=%u k=%u", n, k);
        std::vector<double> w(a.begin(), a.begin() + n), gr(b.begin(), b.begin() + n);
        n60::simd::leakStepF64(w.data(), gr.data(), 0.999, 0.01, n);
        for (uint32_t k = 0; k < n; ++k) {
            const double e1 = 0.999 * a[k], e2 = 0.01 * b[k];
            CHECK(w[k] == e1 - e2 && gr[k] == 0.0, "leakStepF64 n=%u k=%u", n, k);
        }
    }
}

// The update rules of BlockFxlms::update written as plain sequential loops (the form before E20 S11).
struct Reference {
    uint32_t taps, block, pathTaps;
    double step, leakage, power = 0;
    std::vector<double> w, grad, path, rhist, fhist;
    uint32_t rpos = 0, fpos = 0, bpos = 0;
    Reference(uint32_t t, uint32_t blk, double st, double leakPerSec, double rate, const std::vector<float> &p)
        : taps(t), block(blk), pathTaps(static_cast<uint32_t>(p.size())), step(st), leakage(leakPerSec * blk / rate),
          w(t), grad(t), path(p.begin(), p.end()), rhist(2 * p.size()), fhist(2 * static_cast<size_t>(t)) {}
    void update(const float *x, const float *e, uint32_t frames) {
        for (uint32_t m = 0; m < frames; ++m) {
            rpos = rpos == 0 ? pathTaps - 1 : rpos - 1;
            rhist[rpos] = x[m];
            rhist[rpos + pathTaps] = x[m];
            double filtered = 0;
            for (uint32_t k = 0; k < pathTaps; ++k) filtered += path[k] * rhist[rpos + k];
            fpos = fpos == 0 ? taps - 1 : fpos - 1;
            fhist[fpos] = filtered;
            fhist[fpos + taps] = filtered;
            power += (filtered * filtered - power) / taps;
            for (uint32_t k = 0; k < taps; ++k) grad[k] += double(e[m]) * fhist[fpos + k];
            if (++bpos == block) {
                bpos = 0;
                const double norm = step / (block * taps * (power + 1e-8));
                const double keep = 1.0 - leakage;
                for (uint32_t k = 0; k < taps; ++k) { w[k] = keep * w[k] - norm * grad[k]; grad[k] = 0; }
            }
        }
    }
};

uint64_t fnv(uint64_t h, const void *p, size_t n) {
    const uint8_t *b = static_cast<const uint8_t *>(p);
    for (size_t i = 0; i < n; ++i) { h ^= b[i]; h *= 1099511628211ull; }
    return h;
}

const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

// Runs one case through the C interface and the reference; returns the weight hash. compare = also check the reference.
uint64_t runCase(double rate, uint32_t taps, uint32_t pathCount, uint32_t block, bool compare) {
    const uint32_t factor = N60AncDecimationFactor(rate);
    CHECK(factor != 0, "no decimation factor at %.0f", rate);
    N60BlockFxlmsConfig c = N60BlockFxlmsConfigDefault(rate / factor);
    c.taps = taps;
    c.blockFrames = block;
    c.step = 0.2f;
    N60BlockFxlms *core = N60BlockFxlmsCreate(&c);
    CHECK(core != nullptr, "create");
    if (core == nullptr) return 0;
    Rng rng{taps * 131u + pathCount * 7u + block};
    std::vector<float> path(pathCount);
    for (uint32_t i = 0; i < pathCount; ++i) path[i] = static_cast<float>((i == 0 ? 1.0 : 0.4 * rng.next()) * std::pow(0.9, i));
    CHECK(N60BlockFxlmsSetPath(core, path.data(), pathCount), "set path");
    Reference ref(taps, block, c.step, c.leakagePerSecond, c.sampleRate, path);
    // Reference signal: a noise reference; the error is a delayed, scaled copy plus noise so the weights adapt to something real.
    const uint32_t frames = 3000;
    std::vector<float> x(frames), e(frames);
    for (uint32_t i = 0; i < frames; ++i) x[i] = static_cast<float>(0.5 * rng.next());
    for (uint32_t i = 0; i < frames; ++i) e[i] = static_cast<float>(0.8 * (i >= 3 ? x[i - 3] : 0.0f) + 0.05 * rng.next());
    uint64_t h = 1469598103934665603ull;
    for (uint32_t at = 0; at < frames;) {
        const uint32_t n = std::min<uint32_t>(frames - at, 1 + (at * 37u) % 61u);  // odd chunk sizes
        N60BlockFxlmsUpdate(core, x.data() + at, e.data() + at, n);
        if (compare) ref.update(x.data() + at, e.data() + at, n);
        at += n;
    }
    std::vector<float> got(taps);
    N60BlockFxlmsCopyWeights(core, got.data(), taps);
    h = fnv(h, got.data(), got.size() * sizeof(float));
    if (compare) {
        double peak = 0, worst = 0;
        for (uint32_t k = 0; k < taps; ++k) peak = std::fmax(peak, std::fabs(ref.w[k]));
        for (uint32_t k = 0; k < taps; ++k) worst = std::fmax(worst, std::fabs(got[k] - ref.w[k]));
        CHECK(peak > 1e-3, "weights did not adapt (rate %.0f taps %u): peak %g", rate, taps, peak);
        // float output rounding is 6e-8 relative to peak; the accumulation-order difference is far below that.
        CHECK(worst <= 2e-7 * peak + 1e-12, "rate %.0f taps %u path %u block %u: worst %.3g vs peak %.3g", rate, taps, pathCount, block, worst, peak);
    }
    N60BlockFxlmsDestroy(core);
    return h;
}

const uint32_t kTaps[] = {1, 3, 7, 16, 64, 129, 512};
const uint32_t kPaths[] = {1, 2, 5, 33, 128};

}  // namespace

int main(int argc, char **argv) {
    const bool dump = argc > 1 && std::strcmp(argv[1], "dump") == 0;
    if (!dump) checkPrimitives();
    for (double rate : kRates)
        for (uint32_t taps : kTaps)
            for (uint32_t path : kPaths) {
                const uint32_t block = (taps + path) % 2 ? 32 : 5;
                const uint64_t h = runCase(rate, taps, path, block, !dump);
                if (dump) std::printf("%.0f %u %u %u %016llx\n", rate, taps, path, block, static_cast<unsigned long long>(h));
            }
    if (failures != 0) { std::fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    if (!dump) std::puts("fxlms simd ok");
    return 0;
}
