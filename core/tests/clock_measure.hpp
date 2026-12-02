// E37 S1: shared measurement helpers for the clock tests and the reference-lab probe. Header only, test code (may allocate).
#pragma once

#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

#include "n60/clock.h"

namespace clockmeasure {

constexpr double kPi = 3.14159265358979323846;
constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

struct ToneRun {
    std::vector<double> out;  // output samples after the start-up fade
    std::vector<double> ref;  // the continuous sine sampled at the exact read positions (full band only)
    double cpuSeconds = 0.0;
    bool ok = false;
};

// Runs a unit-amplitude sine of f Hz through one resampler at `rate` in and out, with the given ratio correction
// (ppm). The read positions are replayed from the written recurrence, so `ref` is exact. skipFrames covers the fade-in.
inline ToneRun toneRun(double rate, double f, double ppm, uint32_t outFrames, uint32_t halvings = 0, uint32_t skipFrames = 1024,
                       uint32_t taps = 0, uint32_t phases = 0) {
    ToneRun res;
    n60_clock_resampler_config cfg;
    n60_clock_resampler_config_default(&cfg, rate, rate, 1);
    cfg.lowFrequencyHalvings = halvings;
    cfg.taps = taps;
    cfg.phases = phases;
    n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
    if (r == nullptr) return res;
    const uint32_t lead = cfg.targetFillFrames + 2048;
    uint64_t next = 0;
    auto push = [&](uint32_t n) {
        std::vector<float> in(n);
        for (uint32_t i = 0; i < n; ++i) in[i] = static_cast<float>(std::sin(2.0 * kPi * f * static_cast<double>(next + i) / rate));
        next += n;
        n60_clock_resampler_push(r, in.data(), n);
    };
    push(lead * (1u << halvings));
    n60_clock_control ctl{};
    ctl.ratioPpm = ppm;
    const uint32_t block = 256;
    std::vector<float> o(block);
    double pos = static_cast<double>(lead - cfg.targetFillFrames);  // lane position of the first output (full band)
    const double step = 1.0 + ppm * 1e-6;
    uint32_t done = 0;
    while (done < outFrames) {
        const uint32_t n = std::min(block, outFrames - done);
        n60_clock_resampler_pull(r, o.data(), n, &ctl);
        push(n * (1u << halvings));
        for (uint32_t i = 0; i < n; ++i) {
            if (done + i >= skipFrames) {
                res.out.push_back(o[i]);
                res.ref.push_back(std::sin(2.0 * kPi * f * pos / rate));
            }
            pos += step;
        }
        done += n;
    }
    n60_clock_resampler_destroy(r);
    res.ok = true;
    return res;
}

inline double db(double ratio) { return 10.0 * std::log10(ratio > 1e-300 ? ratio : 1e-300); }

// 20 log10 of the error energy relative to the reference energy.
inline double errorDb(const std::vector<double> &out, const std::vector<double> &ref) {
    double e = 0.0, s = 0.0;
    for (size_t i = 0; i < out.size(); ++i) {
        e += (out[i] - ref[i]) * (out[i] - ref[i]);
        s += ref[i] * ref[i];
    }
    return db(e / s);
}

struct Fit {
    double amplitude = 0.0, phase = 0.0, residualDb = 0.0;
};

// Least-squares sine fit at cyclesPerSample; residualDb is the residual energy relative to the fitted tone (THD+N).
inline Fit fitTone(const std::vector<double> &x, double cyclesPerSample) {
    double cc = 0, ss = 0, cs = 0, xc = 0, xs = 0;
    for (size_t i = 0; i < x.size(); ++i) {
        const double a = 2.0 * kPi * cyclesPerSample * static_cast<double>(i);
        const double c = std::cos(a), s = std::sin(a);
        cc += c * c; ss += s * s; cs += c * s; xc += x[i] * c; xs += x[i] * s;
    }
    const double det = cc * ss - cs * cs;
    const double a = (xc * ss - xs * cs) / det, b = (xs * cc - xc * cs) / det;
    double res = 0.0, sig = 0.0;
    for (size_t i = 0; i < x.size(); ++i) {
        const double ang = 2.0 * kPi * cyclesPerSample * static_cast<double>(i);
        const double m = a * std::cos(ang) + b * std::sin(ang);
        res += (x[i] - m) * (x[i] - m);
        sig += m * m;
    }
    Fit f;
    f.amplitude = std::sqrt(a * a + b * b);
    f.phase = std::atan2(-b, a);
    f.residualDb = db(res / sig);
    return f;
}

}  // namespace clockmeasure
