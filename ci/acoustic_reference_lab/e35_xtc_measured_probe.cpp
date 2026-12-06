// E35 S3 part 4 (G5) reference-lab probe: designs the measured-mode crosstalk canceller through the production header at
// the eight standard rates, from four time-domain responses shaped like the app's in-ear measurement: free-field speakers
// at +-30 degrees and 2 m, point ears 0.175 m apart, every path a windowed-sinc fractional delay on one common time base,
// 2 ms of pre-roll before the earliest arrival and 50 ms after it, at a quiet capture level. Prints the filters and the
// design figures for the independent oracle in e35_xtc_measured_reference.py.
#include "n60/xtc.h"

#include <cmath>
#include <cstdio>
#include <vector>

namespace {
constexpr double kPi = 3.14159265358979323846;
constexpr double kC = 343.0;
constexpr double kEar = 0.175;
constexpr double kLevel = 0.01;
constexpr int kHalf = 64;

// A band-limited impulse of `gain` at fractional frame `at` (Hann-windowed sinc, half-width kHalf).
void addImpulse(std::vector<float> &x, double at, double gain) {
    const long centre = static_cast<long>(std::floor(at));
    for (long n = centre - kHalf + 1; n <= centre + kHalf; ++n) {
        if (n < 0 || n >= static_cast<long>(x.size())) continue;
        const double t = static_cast<double>(n) - at;
        const double sinc = t == 0.0 ? 1.0 : std::sin(kPi * t) / (kPi * t);
        const double window = 0.5 + 0.5 * std::cos(kPi * t / kHalf);
        x[static_cast<size_t>(n)] += static_cast<float>(gain * sinc * window);
    }
}
}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    const double ang = 30.0 * kPi / 180.0;
    const double sx[2] = {-2.0 * std::sin(ang), 2.0 * std::sin(ang)};
    const double sy = 2.0 * std::cos(ang);
    const double ex[2] = {-kEar / 2, kEar / 2};
    double r[2][2];
    double rmin = 1e9;
    for (int e = 0; e < 2; ++e) {
        for (int s = 0; s < 2; ++s) {
            r[e][s] = std::hypot(sx[s] - ex[e], sy);
            rmin = std::fmin(rmin, r[e][s]);
        }
    }
    for (double fs : rates) {
        n60_xtc_options o;
        if (n60_xtc_defaults(fs, &o) != N60_XTC_OK) return 2;
        const size_t length = static_cast<size_t>(std::lround(0.052 * fs));
        const double preroll = std::round(0.002 * fs);
        std::vector<float> h[2][2];
        for (int e = 0; e < 2; ++e) {
            for (int s = 0; s < 2; ++s) {
                h[e][s].assign(length, 0.0f);
                addImpulse(h[e][s], preroll + (r[e][s] - rmin) / kC * fs, kLevel * rmin / r[e][s]);
            }
        }
        n60_xtc_responses resp;
        resp.struct_size = sizeof resp;
        resp.length = static_cast<uint32_t>(length);
        resp.left_speaker_left_ear = h[0][0].data();
        resp.left_speaker_right_ear = h[1][0].data();
        resp.right_speaker_left_ear = h[0][1].data();
        resp.right_speaker_right_ear = h[1][1].data();
        std::vector<float> f(4u * o.tap_count);
        n60_xtc_info info;
        info.struct_size = sizeof info;
        if (n60_xtc_design_measured(&o, &resp, f.data(), f.size(), &info) != N60_XTC_OK) return 4;
        std::printf("RATE %.0f %u %u %u %.17g %.17g %.17g %.17g %.17g\n", fs, o.tap_count, info.latency_frames,
                    info.onset_frames, preroll, info.regularisation, info.plant_scale, info.predicted_separation_db,
                    info.headroom_db);
        for (uint32_t i = 0; i < o.tap_count; ++i) {
            std::printf("%.9g %.9g %.9g %.9g\n", f[i], f[o.tap_count + i], f[2u * o.tap_count + i], f[3u * o.tap_count + i]);
        }
    }
    return 0;
}
