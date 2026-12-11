// ITU-R BS.1770-4 K-weighting shared by the analysis meters (analysis_meters.cpp) and the programme loudness meter
// (loudness_meter.cpp), E21 S15 parts 2 and 3b. Header-only, internal to the core (not a public header).
//
// The two-stage filter (high shelf, then the RLB high-pass) is designed for any rate by the bilinear transform of the
// analogue prototypes; the prototype parameters reproduce the coefficients the standard publishes for 48 kHz to better
// than 1e-9. The design rate is held at 8 kHz or more. Transposed direct form II with double state. No allocation,
// no exceptions; process is allocation-free and could run anywhere, but nothing calls it from the audio callback.
#pragma once

#include <cmath>

namespace n60 {
namespace measure_detail {

struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;
    double z1 = 0, z2 = 0;

    inline double process(double x) {
        const double y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
    void reset() { z1 = 0; z2 = 0; }
};

struct KWeighting {
    static constexpr double kPi = 3.14159265358979323846;
    static constexpr double kShelfHz = 1681.974450955533, kShelfDb = 3.999843853973347, kShelfQ = 0.7071752369554196;
    static constexpr double kHighPassHz = 38.13547087602444, kHighPassQ = 0.5003270373238773;
    Biquad shelf, hp;

    KWeighting() = default;  // pass-through until assigned a design (fixed arrays of filters)
    explicit KWeighting(double sampleRate) {
        const double rate = std::fmax(sampleRate, 8000.0);
        double k = std::tan(kPi * kShelfHz / rate);
        const double vh = std::pow(10.0, kShelfDb / 20);
        const double vb = std::pow(vh, 0.4996667741545416);
        double a0 = 1 + k / kShelfQ + k * k;
        shelf.b0 = (vh + vb * k / kShelfQ + k * k) / a0;
        shelf.b1 = 2 * (k * k - vh) / a0;
        shelf.b2 = (vh - vb * k / kShelfQ + k * k) / a0;
        shelf.a1 = 2 * (k * k - 1) / a0;
        shelf.a2 = (1 - k / kShelfQ + k * k) / a0;
        k = std::tan(kPi * kHighPassHz / rate);
        a0 = 1 + k / kHighPassQ + k * k;
        hp.b0 = 1; hp.b1 = -2; hp.b2 = 1;
        hp.a1 = 2 * (k * k - 1) / a0;
        hp.a2 = (1 - k / kHighPassQ + k * k) / a0;
    }
    inline double process(double x) { return hp.process(shelf.process(x)); }
    void reset() { shelf.reset(); hp.reset(); }
};

}  // namespace measure_detail
}  // namespace n60
