// E37 S1: CPU cost of one satellite clock follower (n60/clock.h): resampler pull at the worst case (8 channels, 384 kHz, full
// band) and with the low-frequency lane at 1/8 rate. Prints "benchmark" rows: cost as a percentage of one core.
#include <chrono>
#include <cstdio>
#include <vector>

#include "n60/clock.h"

static double run(uint32_t channels, double rate, uint32_t halvings) {
    n60_clock_resampler_config cfg;
    n60_clock_resampler_config_default(&cfg, rate, rate, channels);
    cfg.lowFrequencyHalvings = halvings;
    n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
    if (r == nullptr) return -1.0;
    const uint32_t block = 512;
    std::vector<float> in(static_cast<size_t>(block) * channels, 0.25f), out(in.size());
    n60_clock_control ctl{};
    ctl.ratioPpm = 100.0;
    for (int i = 0; i < 16; ++i) n60_clock_resampler_push(r, in.data(), block);
    const int blocks = static_cast<int>(rate * 10.0 / block);  // ten seconds of audio
    const auto t0 = std::chrono::steady_clock::now();
    for (int i = 0; i < blocks; ++i) {
        n60_clock_resampler_pull(r, out.data(), block, &ctl);
        n60_clock_resampler_push(r, in.data(), block);
    }
    const double s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
    n60_clock_resampler_destroy(r);
    return 100.0 * s / 10.0;
}

int main() {
    std::printf("benchmark clock_resampler_8ch_384k_full_band_percent_of_core %.2f\n", run(8, 384000, 0));
    std::printf("benchmark clock_resampler_2ch_384k_full_band_percent_of_core %.2f\n", run(2, 384000, 0));
    std::printf("benchmark clock_resampler_8ch_384k_lf_lane_x8_percent_of_core %.2f\n", run(8, 384000, 3));
    return 0;
}
