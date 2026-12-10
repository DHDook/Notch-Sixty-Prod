// E38 S17: the STFT extraction from upmix::Engine (core/src/stft/stft.hpp) leaves the upmixer's output bit-identical.
// The hashes below were taken from the engine before the extraction (7.1.4, strength 0.7, seeded partly correlated noise
// with a click and a 1 kHz tone, rendered in blocks of 509) at the eight standard rates.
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
const double kRates[8] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const uint64_t kGolden[8] = UPMIX_STFT_GOLDEN;
}  // namespace

int main() {
    int failures = 0;
    for (int r = 0; r < 8; ++r) {
        const double rate = kRates[r];
        n60_layout layout;
        std::memset(&layout, 0, sizeof layout);
        n60_layout_standard(N60_LAYOUT_7_1_4, &layout);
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
        for (uint32_t c = 0; c < layout.channelCount; ++c) h = fnv(h, out[c].data(), n);
        std::printf("%.0f 0x%016llxull\n", rate, static_cast<unsigned long long>(h));
        if (h != kGolden[r]) {
            std::fprintf(stderr, "FAIL upmix output changed at %.0f\n", rate);
            ++failures;
        }
    }
    if (failures == 0) std::puts("ok");
    return failures == 0 ? 0 : 1;
}
