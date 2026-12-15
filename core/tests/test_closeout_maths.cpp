// E21 S16: behaviour of the closeout maths at the eight standard rates (n60/measure.h v26, n60/export.h v4).
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/export.h"
#include "n60/fold.h"
#include "n60/head_tracking.h"
#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, msg) do { if (!(cond)) { std::printf("FAIL %s (line %d)\n", msg, __LINE__); ++failures; } } while (0)

static const double kRates[8] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

static void testSum() {
    const uint32_t stride = 5;
    const uint64_t frames = 7;
    std::vector<float> in(stride * frames);
    for (size_t i = 0; i < in.size(); ++i) in[i] = static_cast<float>(i) * 0.37f - 3.0f;
    const uint32_t list[3] = {1, 3, 4};
    std::vector<float> out(frames, 99.0f);
    n60_measure_sum_channel_list(in.data(), stride, list, 3, frames, out.data());
    for (uint64_t n = 0; n < frames; ++n) {
        float e = 0.0f;
        e += in[n * stride + 1]; e += in[n * stride + 3]; e += in[n * stride + 4];
        CHECK(out[n] == e, "sum order");
    }
    const uint32_t bad[2] = {2, 9};
    n60_measure_sum_channel_list(in.data(), stride, bad, 2, frames, out.data());
    CHECK(out[0] == in[2], "index at or above stride skipped");
}

static void testMasking() {
    double out[3];
    n60_measure_regional_masking(nullptr, nullptr, 0, out);
    CHECK(out[0] == 0.5 && out[1] == 0.5 && out[2] == 0.5, "empty");
    // Bands 20..20000 Hz in thirds; low region 6 dB above the overall median, presence flat, high 20 dB below.
    std::vector<double> c, l;
    for (int i = 0; i < 31; ++i) {
        const double hz = 20.0 * std::pow(2.0, i / 3.0);
        if (hz > 20000.0) break;
        c.push_back(hz);
        double db = -40.0;
        if (hz >= 30 && hz <= 250) db = -34.0;
        if (hz > 4000 && hz <= 16000) db = -60.0;
        l.push_back(db);
    }
    n60_measure_regional_masking(c.data(), l.data(), c.size(), out);
    CHECK(out[0] > 0.9 && out[0] <= 1.0, "low prominent");
    CHECK(std::fabs(out[1] - 0.5) < 0.2, "presence about neutral");
    CHECK(out[2] == 0.0, "high clamps to 0");
    // Non-finite and non-positive bands are ignored.
    double c2[3] = {NAN, -5.0, 100.0};
    double l2[3] = {-30.0, -30.0, -20.0};
    n60_measure_regional_masking(c2, l2, 3, out);
    CHECK(std::fabs(out[0] - 0.5) < 1e-12, "single band equals overall: 0.5");
    CHECK(out[1] == 0.5 && out[2] == 0.5, "no band in region: 0.5");
}

static void testResampler() {
    for (double rate : kRates) {
        // A band-limited ramp-free sine at rate/16: Lagrange reproduces it closely.
        const uint64_t count = 256;
        const double f = rate / 16.0;
        std::vector<float> x(count);
        for (uint64_t i = 0; i < count; ++i) x[i] = static_cast<float>(std::sin(2.0 * M_PI * f * static_cast<double>(i + 40) / rate));
        // base = 40: x[0] is absolute index 40.
        float v = 0;
        const double pos = 100.37;
        CHECK(n60_measure_reference_value(x.data(), count, 40, pos, 1, &v) == 1, "covered");
        const double exact = std::sin(2.0 * M_PI * f * pos / rate);
        CHECK(std::fabs(v - exact) < 2e-3, "lagrange accuracy");
        // At a grid point the value is the sample.
        CHECK(n60_measure_reference_value(x.data(), count, 40, 100.0, 1, &v) == 1 && v == x[60], "grid point");
        // Not covered at the edges.
        CHECK(n60_measure_reference_value(x.data(), count, 40, 41.0, 1, &v) == 0, "before start");
        CHECK(n60_measure_reference_value(x.data(), count, 40, 40.0 + 255.0, 1, &v) == 0, "past end");
        CHECK(n60_measure_reference_value(x.data(), count, 40, NAN, 1, &v) == 0, "nan");
        // Averaging of 4: equals the mean of four single reads at offsets -1.5 .. +1.5.
        float avg = 0;
        CHECK(n60_measure_reference_value(x.data(), count, 40, pos, 4, &avg) == 1, "avg covered");
        float ref = 0;
        for (int m = 0; m < 4; ++m) {
            float one = 0;
            const double p = pos + m - 1.5;
            n60_measure_reference_value(x.data(), count, 40, p, 1, &one);
            ref += one;
        }
        CHECK(std::fabs(avg - ref / 4.0f) < 1e-6, "boxcar");
        CHECK(n60_measure_reference_half_width(4) == ((3 + 1) / 2) + 2, "half width");
    }
    CHECK(n60_measure_reference_averaging(96000, 48000) == 2, "ratio 2");
    CHECK(n60_measure_reference_averaging(48000, 48000) == 1, "ratio 1");
    CHECK(n60_measure_reference_averaging(44100, 384000) == 1, "ratio below 1 held to 1");
    CHECK(n60_measure_reference_averaging(384000, 44100) == 9, "ratio 8.7 rounds up");
    CHECK(n60_measure_reference_averaging(384000, 8000) == 16, "ratio capped");
    CHECK(n60_measure_reference_averaging(NAN, 48000) == 1, "nan");
    float u = 0;
    float x4[4] = {1, 2, 3, 4};
    CHECK(n60_measure_lagrange4(x4, 4, 0, 1, 0.0f) == 2.0f, "lagrange at node");
    CHECK(n60_measure_lagrange4(x4, 4, 0, 0, 0.0f) == 0.0f, "lagrange out of range");
    (void)u;
}

static void testScalars() {
    CHECK(std::fabs(n60_measure_clock_ppm(1.0001, 1.0) - 100.0) < 1e-6, "ppm");
    CHECK(n60_measure_smooth_step(10.0, 20.0, 0.1) == 10.0 + 0.1 * 10.0, "ema");
}

static void testPcm24() {
    const uint64_t frames = 4096;
    std::vector<float> a(frames), b(frames);
    for (uint64_t i = 0; i < frames; ++i) {
        a[i] = static_cast<float>(0.5 * std::sin(0.01 * static_cast<double>(i)));
        b[i] = static_cast<float>(i % 2 ? 1.5 : -1.5);  // over full scale: clamps
    }
    const float *planar[2] = {a.data(), b.data()};
    std::vector<uint8_t> out(frames * 2 * 3), out2(frames * 2 * 3);
    CHECK(n60_export_pcm24_tpdf(planar, 2, frames, 0x4E363031u, out.data()) == 1, "ok");
    CHECK(n60_export_pcm24_tpdf(planar, 2, frames, 0x4E363031u, out2.data()) == 1 && out == out2, "deterministic");
    auto read = [&](uint64_t frame, uint32_t c) {
        const uint8_t *p = &out[(frame * 2 + c) * 3];
        int32_t v = static_cast<int32_t>(p[0]) | (static_cast<int32_t>(p[1]) << 8) | (static_cast<int32_t>(p[2]) << 16);
        if (v & 0x800000) v -= 0x1000000;
        return v;
    };
    double worst = 0;
    for (uint64_t i = 0; i < frames; ++i) {
        const double ideal = static_cast<double>(a[i]) * 8388608.0;
        worst = std::fmax(worst, std::fabs(static_cast<double>(read(i, 0)) - ideal));
        const int32_t clipped = read(i, 1);
        CHECK(clipped == (i % 2 ? 8388607 : -8388608), "clamp");
    }
    CHECK(worst <= 2.0 + 1e-9, "dither stays within 2 LSB of the ideal value (TPDF span 1 plus rounding)");
    // A different seed changes the dither; seed 0 behaves as seed 1.
    std::vector<uint8_t> o3(out.size()), o4(out.size());
    n60_export_pcm24_tpdf(planar, 2, frames, 0, o3.data());
    n60_export_pcm24_tpdf(planar, 2, frames, 1, o4.data());
    CHECK(o3 == o4, "seed 0 is seed 1");
    CHECK(o3 != out, "seed matters");
    CHECK(n60_export_pcm24_tpdf(nullptr, 2, frames, 1, o3.data()) == 0, "null");
    CHECK(n60_export_pcm24_tpdf(planar, 0, frames, 1, o3.data()) == 0, "zero channels");
    // Silence dithers to at most one LSB.
    std::vector<float> z(1024, 0.0f);
    const float *pz[1] = {z.data()};
    std::vector<uint8_t> oz(1024 * 3);
    n60_export_pcm24_tpdf(pz, 1, 1024, 7, oz.data());
    for (uint64_t i = 0; i < 1024; ++i) {
        int32_t v = oz[i * 3] | (oz[i * 3 + 1] << 8) | (oz[i * 3 + 2] << 16);
        if (v & 0x800000) v -= 0x1000000;
        CHECK(v >= -1 && v <= 1, "silence within 1 LSB");
    }
}

// E21 S16 part 2 (G126): head pose smoothing and prediction, the floored meter dB and the fold surround gain.
// The maths is rate-free (a pose step and a gain), so the standard rates only set the pose update interval here.
static void testHeadPose() {
    const N60HeadPose a{170.0, 80.0, -175.0};
    const N60HeadPose b{-170.0, 100.0, 175.0};
    const N60HeadPose s = N60HeadPoseSmooth(a, b, 0.5);
    CHECK(std::fabs(s.yawDegrees - 180.0) < 1e-12 || std::fabs(s.yawDegrees + 180.0) < 1e-12, "yaw takes the short arc");
    CHECK(std::fabs(s.pitchDegrees - 90.0) < 1e-12, "pitch clamps at 90");
    CHECK(std::fabs(std::fabs(s.rollDegrees) - 180.0) < 1e-12, "roll takes the short arc");
    const N60HeadPose same = N60HeadPoseSmooth(a, a, 0.35);
    CHECK(same.yawDegrees == a.yawDegrees && same.pitchDegrees == a.pitchDegrees, "fixed point");
    const N60HeadPose u{10.0, 0.0, 0.0};
    const N60HeadPose t{20.0, 10.0, -4.0};
    const N60HeadPose e = N60HeadPoseSmooth(u, t, 0.35);
    CHECK(std::fabs(e.yawDegrees - 13.5) < 1e-12 && std::fabs(e.pitchDegrees - 3.5) < 1e-12
              && std::fabs(e.rollDegrees + 1.4) < 1e-12, "plain step");
    for (double rate : kRates) {
        const double dt = 256.0 / rate * 10.0;  // a 10-block update interval at this rate
        const N60HeadPose prev{0.0, 0.0, 0.0};
        const N60HeadPose cur{1.0, -0.5, 2.0};
        const N60HeadPose p = N60HeadPosePredict(cur, prev, dt, 0.05);
        CHECK(std::fabs(p.yawDegrees - (1.0 + 1.0 / dt * 0.05)) < 1e-9, "yaw lead");
        CHECK(std::fabs(p.pitchDegrees - (-0.5 - 0.5 / dt * 0.05)) < 1e-9, "pitch lead");
        CHECK(std::fabs(p.rollDegrees - (2.0 + 2.0 / dt * 0.05)) < 1e-9, "roll lead");
    }
    const N60HeadPose fast = N60HeadPosePredict(N60HeadPose{100.0, 0.0, 0.0}, N60HeadPose{0.0, 0.0, 0.0}, 0.01, 0.1);
    CHECK(std::fabs(fast.yawDegrees - (100.0 + 72.0)) < 1e-9, "velocity bounded to 720 deg/s");
    const N60HeadPose wrap = N60HeadPosePredict(N60HeadPose{-179.0, 0.0, 0.0}, N60HeadPose{179.0, 0.0, 0.0}, 0.02, 0.1);
    CHECK(std::fabs(wrap.yawDegrees - (-169.0)) < 1e-9, "wrap forward across 180");
    const N60HeadPose top = N60HeadPosePredict(N60HeadPose{0.0, 89.0, 0.0}, N60HeadPose{0.0, 80.0, 0.0}, 0.05, 0.5);
    CHECK(top.pitchDegrees == 90.0, "pitch clamped after lead");
    const N60HeadPose cur{5.0, 5.0, 5.0};
    CHECK(N60HeadPosePredict(cur, N60HeadPose{}, 0.05, 0.0).yawDegrees == 5.0, "no lead");
    CHECK(N60HeadPosePredict(cur, N60HeadPose{}, 0.0005, 0.1).yawDegrees == 5.0, "dt too small");
    CHECK(N60HeadPosePredict(cur, N60HeadPose{}, 0.5, 0.1).yawDegrees == 5.0, "dt too large");
    CHECK(N60HeadPosePredict(cur, N60HeadPose{}, 0.05, -1.0).yawDegrees == 5.0, "negative lead");
}

static void testFlooredDbAndFold() {
    CHECK(n60_measure_floored_db(1.0, 1e-6, -120.0) == 0.0, "unity");
    CHECK(std::fabs(n60_measure_floored_db(0.5, 1e-6, -120.0) - 20.0 * std::log10(0.5)) < 1e-12, "half");
    CHECK(n60_measure_floored_db(1e-6, 1e-6, -120.0) == -120.0, "at threshold");
    CHECK(n60_measure_floored_db(0.0, 0.0, -60.0) == -60.0, "zero");
    CHECK(n60_measure_floored_db(-1.0, 0.0, -60.0) == -60.0, "negative");
    CHECK(n60_measure_floored_db(NAN, 0.0, -60.0) == -60.0, "nan");
    CHECK(n60_measure_floored_db(INFINITY, 0.0, -60.0) == -60.0, "inf");
    CHECK(n60_measure_floored_db(1e-5, 1e-6, -60.0) == -60.0, "floored above threshold");
    CHECK(n60_fold_surround_gain() == std::sqrt(0.5), "surround gain");
    CHECK(std::fabs(20.0 * std::log10(n60_fold_surround_gain()) + 3.0103) < 1e-4, "minus 3 dB");
}

int main() {
    CHECK(N60_FOLD_ABI_VERSION >= 2, "fold abi");
    CHECK(N60_HEAD_TRACKING_ABI_VERSION >= 2, "head tracking abi");
    CHECK(n60_measure_abi_version() == N60_MEASURE_ABI_VERSION, "measure abi");
    CHECK(n60_export_abi_version() == N60_EXPORT_ABI_VERSION, "export abi");
    testSum();
    testMasking();
    testResampler();
    testScalars();
    testPcm24();
    testHeadPose();
    testFlooredDbAndFold();
    if (failures == 0) std::printf("closeout maths: OK\n");
    return failures == 0 ? 0 : 1;
}
