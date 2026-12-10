// E38 S17: the STFT extraction from upmix::Engine (core/src/stft/stft.hpp) leaves the upmixer's output unchanged.
// The references in upmix_stft_golden.inc were taken from the engine before the extraction (7.1.4, strength 0.7, seeded
// partly correlated noise with a click and a 1 kHz tone, rendered in blocks of 509) at the eight standard rates.
//
// Two checks, so the test means the same thing on every platform and FFT backend:
//  - fingerprint (every build): per output channel, the energy and a projection on a fixed pseudo-random +-1 sequence, compared
//    with the pre-extraction values within a tight relative tolerance. The two FFT backends (vDSP, in-house radix-2) and the
//    compilers differ only in rounding, which this tolerance absorbs; any real change to the analysis, masks or overlap-add
//    moves the projection far outside it.
//  - bit-exact hash (Apple Release builds only, NDEBUG): one FNV-1a hash over every output sample, per FFT backend (n60core
//    links vDSP and defines N60_FFT_VDSP; n60core_portable is the in-house radix-2 copy). The references were recorded in
//    Release; a Debug build (no optimisation, different floating-point contraction) rounds differently, so Debug runs only
//    the fingerprint check (E38 S18, G71).
// Run with "print" to emit the reference block (used once, on the pre-extraction engine).
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/n60.h"
#include "n60/upmix.h"
#include "upmix_stft_golden.inc"

namespace {
uint64_t fnv(uint64_t h, const float *p, size_t n) {
    for (size_t i = 0; i < n; ++i) {
        uint32_t u;
        std::memcpy(&u, p + i, 4);
        for (int b = 0; b < 4; ++b) {
            h ^= (u >> (8 * b)) & 0xffu;
            h *= 1099511628211ull;
        }
    }
    return h;
}
constexpr int kRateCount = 8;
constexpr int kChannels = 12;  // 7.1.4
const double kRates[kRateCount] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const double kEnergy[kRateCount][kChannels] = UPMIX_STFT_ENERGY;
const double kProjection[kRateCount][kChannels] = UPMIX_STFT_PROJECTION;
#if defined(__APPLE__) && defined(NDEBUG)
#if defined(N60_FFT_VDSP)
const uint64_t kHash[kRateCount] = UPMIX_STFT_HASH_VDSP;
#else
const uint64_t kHash[kRateCount] = UPMIX_STFT_HASH_PORTABLE;
#endif
#endif
// Energy: relative tolerance. Projection: tolerance as a fraction of sqrt(energy), the typical size of a random +-1
// projection, so a change of relative size d in the output moves it by about d. Measured vDSP against radix-2: energy 1.7e-7,
// projection 6e-6. A changed STFT frame, window, hop or mask moves both by order 1e-2 or more.
constexpr double kEnergyTolerance = 1e-5;
constexpr double kProjectionTolerance = 1e-4;
}  // namespace

int main(int argc, char **argv) {
    const bool print = argc > 1 && std::strcmp(argv[1], "print") == 0;
    int failures = 0;
    uint64_t hashes[kRateCount] = {};
    double energy[kRateCount][kChannels] = {};
    double projection[kRateCount][kChannels] = {};
    for (int r = 0; r < kRateCount; ++r) {
        const double rate = kRates[r];
        n60_layout layout;
        std::memset(&layout, 0, sizeof layout);
        n60_layout_standard(N60_LAYOUT_7_1_4, &layout);
        if (layout.channelCount != kChannels) {
            std::fprintf(stderr, "FAIL 7.1.4 has %u channels\n", layout.channelCount);
            return 1;
        }
        n60_upmix_config cfg;
        std::memset(&cfg, 0, sizeof cfg);
        cfg.structSize = sizeof cfg;
        cfg.channelCount = layout.channelCount;
        for (uint32_t c = 0; c < layout.channelCount; ++c) cfg.roles[c] = layout.roles[c];
        cfg.sampleRate = rate;
        cfg.strength = 0.7f;
        cfg.seed = 4242;
        const size_t n = static_cast<size_t>(rate * 1.2);
        std::vector<float> l(n), rr(n);
        uint32_t s = 0x12345678u;
        auto rnd = [&]() {
            s = s * 1664525u + 1013904223u;
            return (static_cast<int32_t>(s >> 8) / 8388608.0f) - 1.0f;
        };
        for (size_t i = 0; i < n; ++i) {
            const float common = 0.2f * rnd() + 0.2f * std::sin(6.2831853f * 1000.0f * static_cast<float>(i) / static_cast<float>(rate));
            l[i] = common + 0.05f * rnd();
            rr[i] = 0.8f * common + 0.1f * rnd();
        }
        l[n / 2] += 0.5f;
        std::vector<std::vector<float>> out(layout.channelCount, std::vector<float>(n));
        std::vector<float *> ptr(layout.channelCount);
        for (uint32_t c = 0; c < layout.channelCount; ++c) ptr[c] = out[c].data();
        if (n60_upmix_process_offline(&cfg, l.data(), rr.data(), static_cast<uint32_t>(n), ptr.data(), 509) != N60_UPMIX_OK) {
            std::fprintf(stderr, "FAIL process at %.0f\n", rate);
            ++failures;
            continue;
        }
        uint64_t h = 14695981039346656037ull;
        for (int c = 0; c < kChannels; ++c) {
            h = fnv(h, out[c].data(), n);
            uint32_t w = 0x9e3779b9u + static_cast<uint32_t>(c);
            double e = 0.0, p = 0.0;
            for (size_t i = 0; i < n; ++i) {
                w = w * 1664525u + 1013904223u;
                const double x = out[c][i];
                e += x * x;
                p += (w & 0x80000000u) ? -x : x;
            }
            energy[r][c] = e;
            projection[r][c] = p;
            if (print) continue;
            const double eRef = kEnergy[r][c];
            // A silent reference channel (the LFE here) must stay exactly silent.
            if (std::fabs(e - eRef) > kEnergyTolerance * eRef || std::fabs(p - kProjection[r][c]) > kProjectionTolerance * std::sqrt(eRef)) {
                std::fprintf(stderr, "FAIL upmix output changed at %.0f channel %d: energy %.17g (ref %.17g), projection %.17g (ref %.17g)\n",
                             rate, c, e, eRef, p, kProjection[r][c]);
                ++failures;
            }
        }
        hashes[r] = h;
#if defined(__APPLE__) && defined(NDEBUG)
        if (!print && h != kHash[r]) {
            std::fprintf(stderr, "FAIL upmix output not bit-identical at %.0f: 0x%016llxull\n", rate, static_cast<unsigned long long>(h));
            ++failures;
        }
#endif
    }
    if (print) {
        std::printf("hash {");
        for (int r = 0; r < kRateCount; ++r) std::printf("%s0x%016llxull", r ? ", " : "", static_cast<unsigned long long>(hashes[r]));
        std::printf("}\n");
        for (int k = 0; k < 2; ++k) {
            std::printf("%s {", k == 0 ? "energy" : "projection");
            for (int r = 0; r < kRateCount; ++r) {
                std::printf("%s{", r ? ", \\\n  " : "");
                for (int c = 0; c < kChannels; ++c) std::printf("%s%.17g", c ? ", " : "", k == 0 ? energy[r][c] : projection[r][c]);
                std::printf("}");
            }
            std::printf("}\n");
        }
        return 0;
    }
    if (failures == 0) std::puts("ok");
    return failures == 0 ? 0 : 1;
}
